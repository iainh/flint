"""Run focused Flint programs and audit tour lessons against Gleam."""

import argparse
from collections import Counter
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

from arm64 import RUNNER, TARGET

TOUR = Path(__file__).with_name('tour')
EXE = '.exe' if os.name == 'nt' else ''


def build_flags(args):
    flags = []
    if args.release:
        flags.append('--release')
    if args.arm64:
        flags.extend(['--target', TARGET])
    return flags


def binary_command(args, root):
    if args.arm64:
        return [*RUNNER, root / 'build' / TARGET / 'release' / 'probe']
    return [root / ('build/probe' + EXE)]


# Keep each example independent. A parser error must not hide later cases.
# Reference: https://tour.gleam.run/flow-control/case-expressions/
SHARED = {
    'nested_constructor': ('case [Box(3)] { [Box(x)] -> x _ -> 0 }', 3),
    'named_tail': ('case [1, 2] { [1, ..rest] -> case rest { [x] -> x _ -> 0 } _ -> 0 }', 2),
    'unnamed_tail': ('case [1, 2] { [1, ..] -> 3 _ -> 0 }', 3),
    'pipeline': ('2 |> add(3)', 5),
    'closure': ('let inc = fn(x) { add(1, x) }\n  inc(2)', 3),
    'list_fold': ('list.fold([1, 2], 0, add)', 3),
    'multiple_subjects': ('case 1, 2 { 1, 2 -> 3 _, _ -> 0 }', 3),
    'guard': ('case 3 { n if n > 1 -> n _ -> 0 }', 3),
    'alternatives': ('case 2 { 1 | 2 -> 3 _ -> 0 }', 3),
    'pattern_alias': ('case Box(3) { Box(_) as b -> case b { Box(x) -> x } }', 3),
    'let_pattern': ('let Box(x) = Box(3)\n  x', 3),
    'string_prefix': ('case "GET /" { "GET " <> path -> case path { "/" -> 3 _ -> 0 } _ -> 0 }', 3),
    'and': ('case True && False { True -> 0 False -> 3 }', 3),
    'or': ('case True || False { True -> 3 False -> 0 }', 3),
    'not': ('case !False { True -> 3 False -> 0 }', 3),
    'capture': ('let inc = add(1, _)\n  inc(2)', 3),
    'tuple': ('case #(1, 2) { #(a, b) -> a + b }', 3),
    'list_filter': ('case list.filter([1, 2], fn(n) { n > 1 }) { [x] -> x _ -> 0 }', 2),
    'result_map': ('case result.map(Ok(2), fn(n) { n + 1 }) { Ok(x) -> x Error(_) -> 0 }', 3),
}


def type_name(t):
    # Return types in the pinned tour are built-ins, local or imported names,
    # tuples and type variables. Don't substitute Nil for an unknown type.
    if t['kind'] == 'variable':
        return f'a{t["id"]}'
    if t['kind'] == 'tuple':
        return '#(' + ', '.join(map(type_name, t['elements'])) + ')'
    if t['kind'] != 'named':
        raise ValueError(f'Unsupported return type: {t}')
    params = ', '.join(map(type_name, t['parameters']))
    return t['name'] + (f'({params})' if params else '')


def adapt(source, returns=None):
    # Tour declarations start on their own line and already type their parameters.
    # Skip strings (including multiline literals) and comments verbatim.
    def replace(match):
        if match['module']:
            return 'import flint/'
        if returns and match['function']:
            return f'{match[0]} -> {returns[match["function"]]}'
        return match[0]

    return re.sub(r'//[^\n]*|"(?:\\.|[^"\\])*"|^(?P<module>import gleam/)|'
                  r'^pub fn (?P<function>\w+)\([^()\n]*\)(?= \{)', replace, source, flags=re.M)


def examples(args):
    if args.tour:
        for path in sorted(args.tour.glob('src/content/chapter*/lesson*/code.gleam')):
            yield path.parent.name.split('_', 1)[1], path.read_text(), None
        return
    for name, (body, value) in SHARED.items():
        imports = ''.join(f'import gleam/{m}\n' for m in ('list', 'result') if f'{m}.' in body)
        yield name, (imports + 'type Box { Box(Int) }\n'
                     'fn add(a: Int, b: Int) -> Int { a + b }\n'
                     'pub fn main() {\n  ' + body + '\n}\n'), value


def check(args, name, source, value):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        src = root / 'src'
        src.mkdir()
        manifest = 'name = "probe"\nversion = "0.1.0"\n'
        returns = None
        if args.gleam:
            (root / 'gleam.toml').write_text(manifest + 'target = "javascript"\n'
                                             '[dependencies]\ngleam_stdlib = "1.3.2"\n')
            (src / 'lesson.gleam').write_text(source)
            if args.tour:
                ffi = args.tour / 'static/precompiled/my_package_ffi.mjs'
                (src / ffi.name).write_bytes(ffi.read_bytes())
            ref = subprocess.run([args.gleam, 'export', 'package-interface', '--out', 'api.json'],
                                 cwd=root, text=True, capture_output=True, timeout=30)
            if ref.returncode:
                return 'ERROR', f'Gleam exited with {ref.returncode}: {ref.stderr.strip()}'
            if args.annotate:
                api = json.loads((root / 'api.json').read_text())['modules']['lesson']
                returns = {key: type_name(fn['return']) for key, fn in api['functions'].items()}

        (root / 'flint.toml').write_text(manifest)
        entry = ('import lesson\npub fn main() -> Int { 0 }\n' if args.tour else
                 'import lesson\nimport flint/io\npub fn main() -> Nil { io.println_int(lesson.main()) }\n')
        (src / 'main.fl').write_text(entry)
        (src / 'lesson.fl').write_text(adapt(source, returns))
        command = 'check' if args.tour else 'build'
        extra = [] if command == 'check' else build_flags(args)
        result = subprocess.run([args.flint, '--' + command if args.front else command, *extra, '--format', 'compact'], cwd=root, text=True,
                                capture_output=True, timeout=90 if args.arm64 else 30)
        if result.returncode == 0:
            if not args.tour:
                run = subprocess.run(binary_command(args, root), cwd=root, text=True,
                                     capture_output=True, timeout=20 if args.arm64 else 10)
                expected = f'{value}\n'
                if run.returncode or run.stdout != expected or run.stderr:
                    return 'FAIL', f'expected {expected!r}, got {run.stdout!r}, exit {run.returncode}: {run.stderr}'
            return 'PASS', ''
        diagnostic = re.search(r'src/lesson\.fl:(\d+:\d+:.*)', result.stderr)
        if result.returncode != 1 or not diagnostic:
            return 'ERROR', f'Flint exited with {result.returncode}: {result.stderr.strip()}'
        if not args.strict and args.tour:
            return 'GAP', diagnostic[1]
        return 'FAIL', diagnostic[1]


def dictionary_order(text):
    # Only this lesson prints lists of simple (name, score) pairs. Sort each
    # list independently, retaining duplicates, delimiters and source lines.
    pair = r'#\("\w+", \d+\)'
    return re.sub(rf'\[{pair}(?:, {pair})*\]',
                  lambda m: '[' + ', '.join(sorted(re.findall(pair, m[0]))) + ']', text)


def run_lesson(args, name, expected):
    source = (TOUR / f'{name}.fl').read_text()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        src = root / 'src'
        src.mkdir()
        (root / 'flint.toml').write_text('name = "probe"\n')
        (src / 'lesson.fl').write_text(source)

        def compile_lesson(command, entry):
            (src / 'main.fl').write_text('import lesson\n' + entry)
            extra = [] if command == 'check' else build_flags(args)
            return subprocess.run([args.flint, '--' + command if args.front else command, *extra, '--format', 'compact'],
                                  cwd=root, text=True, capture_output=True, timeout=90 if args.arm64 else 30)

        if 'reject' in expected:
            result = compile_lesson('check', 'pub fn main() { Nil }\n')
            if result.returncode != 1 or 'src/lesson.fl:' + expected['reject'] not in result.stderr:
                return 'FAIL', f'expected foreign declaration rejection, exit {result.returncode}: {result.stderr}'
            if name != '63_external_gleam_fallbacks':
                return 'FOREIGN', 'rejected as expected'
            # Keep line numbers intact when exercising the portable body.
            (src / 'lesson.fl').write_text('\n' + source.split('\n', 1)[1])

        # Annotate the caller, never the lesson. The compiler must infer the
        # public type across a module boundary. Echo the actual returned value.
        expr = {
            '27_documentation_comments': '#(lesson.twice(3, fn(x) { x + 2 }), lesson.thrice(3, fn(x) { x * 2 }))',
            '46_generic_custom_types': '#(lesson.name, lesson.level)',
        }.get(name, 'lesson.main()')
        entry = f'pub fn main() -> {expected["result"]} {{\n  echo {expr}\n}}\n'
        if name == '14_type_imports':
            # Compare the opaque tree by its text, not its native representation.
            entry = 'import flint/string_tree\npub fn main() -> String { echo string_tree.to_string(lesson.main()) }\n'
        if 'proof' in expected:
            result = compile_lesson('check', entry)
            diagnostic = 'src/lesson.fl:' + expected['proof']
            if result.returncode == 1 and any(line.endswith(diagnostic) for line in result.stderr.splitlines()):
                return 'PROVEN', diagnostic
            return 'FAIL', f'expected {diagnostic}, exit {result.returncode}: {result.stderr}'
        result = compile_lesson('build', entry)
        if result.returncode:
            return 'FAIL', f'build exited with {result.returncode}: {result.stderr}'
        outputs = expected['stderr']
        normalize = dictionary_order if name == '53_dict_module' else str
        allowed = {normalize(text) for text in outputs}
        for _ in range(10 if len(outputs) > 1 else 1):
            run = subprocess.run(binary_command(args, root), cwd=root, capture_output=True, text=True, timeout=20 if args.arm64 else 10)
            if (run.returncode != expected.get('status', 0) or run.stdout != expected['stdout']
                    or normalize(run.stderr) not in allowed):
                return 'FAIL', f'exit {run.returncode}, stdout {run.stdout!r}, stderr {run.stderr!r}'
        return 'PASS', ''


def pinned_tour(args):
    expected = json.loads((TOUR / 'expected.json').read_text())
    names = sorted(path.stem for path in TOUR.glob('*.fl'))
    if names != sorted(expected) or [name[:3] for name in names] != [f'{i:02}_' for i in range(1, 64)]:
        raise ValueError('Expected exactly 63 numbered tour fixtures and matching outcomes')
    counts = Counter()
    for name in names:
        status, detail = run_lesson(args, name, expected[name])
        counts[status] += 1
        if status != 'PASS':
            print(f'{status:8}{name}: {detail}')
    print(f'Tour: {counts["PASS"]} executed, {counts["PROVEN"]} proven, '
          f'{counts["FOREIGN"]} foreign-only, {counts["FAIL"]} failed')
    return counts['PASS'] != 60 or counts['PROVEN'] != 1 or counts['FOREIGN'] != 2


def report(args):
    mode = 'strict' if args.strict else 'baseline'
    if args.tour:
        mode = 'tour, strict' if args.strict else 'tour audit'
    if args.annotate:
        mode += ', supplied return types'
    print(f'Gleam compatibility ({mode}, {args.flint.name})')
    width = 30 if args.tour else 22
    print(f'{"Result":8}{"Feature":{width}}Diagnostic (line:column)')
    counts = Counter()
    for name, source, value in examples(args):
        status, detail = check(args, name, source, value)
        counts[status] += 1
        label = name.upper() if name in ('and', 'or', 'not') else name.replace('_', ' ').capitalize()
        print(f'{status:8}{label:{width}}{detail}'.rstrip())
    if not counts:
        raise ValueError('No tour lessons found under src/content')

    gaps = '' if args.strict else f'{counts["GAP"]} known gaps, '
    print(f'\n{sum(counts.values())} examples: {counts["PASS"]} passed, '
          f'{gaps}{counts["FAIL"]} failed, {counts["ERROR"]} errors')
    failed = counts['FAIL'] or counts['ERROR']
    if not args.tour:
        failed |= pinned_tour(args)
    return int(bool(failed))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('flint', type=Path)
    parser.add_argument('--front', action='store_true', help='the supplied compiler is self-hosted front')
    parser.add_argument('--release', action='store_true', help='build native programs in release mode')
    parser.add_argument('--arm64', action='store_true', help='cross-compile and run for aarch64-linux-musl')
    parser.add_argument('--gleam', type=Path, help='also check every fixture with this Gleam binary')
    parser.add_argument('--annotate', action='store_true', help='supply Gleam return types to compare older compilers')
    parser.add_argument('--tour', type=Path, help='audit a language-tour checkout instead of the small fixtures')
    parser.add_argument('--strict', action='store_true', help='report known gaps as failures')
    args = parser.parse_args()
    if args.arm64:
        args.release = True
    if args.annotate and not args.gleam:
        parser.error('--annotate requires --gleam')
    args.flint = args.flint.resolve()
    if args.gleam:
        args.gleam = args.gleam.resolve()
    try:
        raise SystemExit(report(args))
    except (OSError, ValueError, KeyError, subprocess.TimeoutExpired) as error:
        parser.exit(1, f'Compatibility check stopped: {error}\n')
