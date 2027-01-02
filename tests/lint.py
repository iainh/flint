"""ROADMAP 0.21.0: python3 tests/lint.py /path/to/flint [/path/to/front]

Each rule has a triggering program and a similar valid one. With a second
argument, every fixture also runs through `front lint` and the two
compilers must agree on IDs, levels, ranges, exit status and fixed sources.
"""

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
RULES = {'discarded_result', 'discarded_update', 'unused_import', 'wildcard_variant', 'missing_annotation', 'unqualified_value_import'}

SHAPES = '''pub type Shape { Circle(Int) Square(Int) }
pub fn insert(into: List(Int), value: Int) -> List(Int) { [value, ..into] }
pub opaque type Token { Token(Int) Other }
pub fn token() -> Token { Token(1) }
'''


def compilers():
    out = [('flint', FLINT)]
    if FRONT:
        out.append(('front', FRONT))
    return out


class Lint(unittest.TestCase):
    def project(self, main, files=None, manifest='name = "probe"\n'):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        (root / 'src').mkdir()
        (root / 'flint.toml').write_text(manifest)
        (root / 'src' / 'main.fl').write_text(main)
        for name, text in (files or {}).items():
            (root / 'src' / name).write_text(text)
        return root

    def run_cli(self, compiler, root, *args, status=None):
        p = subprocess.run([compiler, *args], cwd=root, capture_output=True, text=True, timeout=120)
        if status is not None:
            self.assertEqual(p.returncode, status, (compiler, args, p.stdout, p.stderr))
        return p

    def lint(self, root, *args, status=0):
        """Lint with every compiler; require identical findings."""
        results = []
        for name, compiler in compilers():
            p = self.run_cli(compiler, root, 'lint', '--format', 'json', *args)
            self.assertEqual(p.returncode, status, (name, args, p.stdout, p.stderr))
            found = [json.loads(line) for line in p.stderr.splitlines() if line.startswith('{')]
            found = [f for f in found if f['code'] in RULES]
            results.append((name, found))
        base = [(f['code'], f['severity'], f['path'], f['line'], f['column'], f['length']) for f in results[0][1]]
        for name, found in results[1:]:
            other = [(f['code'], f['severity'], f['path'], f['line'], f['column'], f['length']) for f in found]
            self.assertEqual(other, base, name)
        return results[0][1]

    def codes(self, root, *args, status=0):
        return [(f['code'], f['line'], f['column']) for f in self.lint(root, *args, status=status)]

    def text_of(self, root, finding):
        line = (root / finding['path']).read_text().split('\n')[finding['line'] - 1]
        start = finding['column'] - 1
        return line[start:start + finding['length']]

    def test_tiles_discarded_result(self):
        for name, compiler in compilers():
            with self.subTest(compiler=name):
                tmp = tempfile.TemporaryDirectory()
                self.addCleanup(tmp.cleanup)
                root = Path(tmp.name) / 'tiles'
                shutil.copytree(ROOT / 'examples/tiles', root, ignore=shutil.ignore_patterns('build'))
                main = root / 'src/main.fl'
                original = main.read_text()
                case = ('      case array.set(pixels, index, colour) {\n'
                        '        Ok(frame) -> Board(next, selection, frame)\n'
                        '        Error(_) -> board\n'
                        '      }\n')
                self.assertIn(case, original)
                main.write_text(original.replace(case, '      array.set(pixels, index, colour)\n      Board(next, selection, pixels)\n'))
                self.run_cli(compiler, root, 'check', status=0)
                p = self.run_cli(compiler, root, 'lint', '--format', 'json', status=0)
                found = [json.loads(line) for line in p.stderr.splitlines()]
                self.assertEqual(len(found), 1, p.stderr)
                self.assertEqual(found[0]['code'], 'discarded_result')
                self.assertEqual((found[0]['line'], found[0]['column']), (26, 7))
                self.assertEqual(self.text_of(root, found[0]), 'array.set(pixels, index, colour)')
                self.assertIn('Ok(value)', found[0]['hint'])
                self.assertIn('Error(reason)', found[0]['hint'])
                human = self.run_cli(compiler, root, 'lint', '--color', 'never', status=0).stderr
                self.assertIn('-- DISCARDED RESULT [discarded_result]', human)
                main.write_text(original)
                p = self.run_cli(compiler, root, 'lint', status=0)
                self.assertEqual(p.stderr, '')

    def test_discarded_result(self):
        root = self.project('''import flint/int
import flint/list

fn parse(text: String) -> Result(Int, Nil) { int.parse(text) }

fn twice(r: Result(Int, Nil)) -> Result(Int, Nil) { r }

fn loose() -> Int {
  parse("1")
  "2" |> parse
  "3"
  |> parse
  {
    parse("4")
    0
  }
  list.each(["5"], fn(x) {
    parse(x)
    Nil
  })
  let parse = fn(x) { Ok(x) }
  parse(6)
  7
}

fn handled() -> Result(Int, Nil) {
  let _ = parse("1")
  let kept = parse("2")
  case parse("3") { Ok(_) -> Nil Error(_) -> Nil }
  let _ = twice(parse("4"))
  let _ = list.map(["5"], fn(x) { parse(x) })
  use n <- result_try(kept)
  parse(int.to_string(n))
}

fn after_use() -> Result(Int, Nil) {
  use n <- result_try(parse("1"))
  parse("2")
  Ok(n)
}

fn result_try(r: Result(a, e), next: fn(a) -> Result(b, e)) -> Result(b, e) {
  case r { Ok(x) -> next(x) Error(e) -> Error(e) }
}

pub fn main() -> Nil {
  let _ = loose()
  let _ = handled()
  let _ = after_use()
  Nil
}
''')
        found = self.lint(root)
        self.assertEqual([(f['code'], f['line']) for f in found],
                         [('discarded_result', n) for n in (9, 10, 11, 14, 18, 22, 38)])
        self.assertEqual([self.text_of(root, f) for f in found],
                         ['parse("1")', '"2" |> parse', '"3"', 'parse("4")', 'parse(x)', 'parse(6)', 'parse("2")'])
        self.assertEqual(found[2]['length'], 3)

    def test_discarded_update(self):
        root = self.project('''import flint/array
import flint/dict.{insert as put}
import shapes

fn lost(items: Array(Int), d: Dict(Int, Int)) -> Int {
  array.set_or_keep(items, 0, 1)
  dict.insert(d, 1, 2)
  d |> dict.insert(3, 4)
  put(d, 5, 6)
  shapes.insert([], 1)
  let _ = array.set(items, 0, 1)
  0
}

fn kept(items: Array(Int), d: Dict(Int, Int)) -> Int {
  let items = array.set_or_keep(items, 0, 1)
  let d = dict.insert(d, 1, 2)
  let _ = dict.insert(d, 3, 4)
  array.length(items) + dict.size(d)
}

pub fn main() -> Int { lost(array.new(1, 0), dict.new()) + kept(array.new(1, 0), dict.new()) }
''', {'shapes.fl': SHAPES})
        found = self.lint(root)
        self.assertEqual([(f['code'], f['line']) for f in found],
                         [('discarded_update', n) for n in (6, 7, 8, 9)])
        self.assertIn("'array.set_or_keep'", found[0]['message'])
        self.assertIn("'dict.insert'", found[1]['message'])

    def test_unused_import(self):
        root = self.project('''import flint/int as integer
import flint/list.{map}
import flint/option.{type Option, Some}
import flint/string
import flint/bool
import shapes
import flint/result // kept for later

fn area(s: shapes.Shape) -> Int {
  case s {
    shapes.Circle(r) -> r
    shapes.Square(side) -> side
  }
}

fn first(xs: List(Int)) -> Option(Int) {
  let map = 1
  case xs { [x, ..] -> Some(x + map) [] -> option.None }
}

pub fn main() -> Int {
  let _ = first([1])
  area(shapes.Circle(integer.absolute_value(-2)))
}
''', {'shapes.fl': SHAPES})
        found = self.lint(root)
        self.assertEqual([(f['code'], f['line'], f['column']) for f in found], [
            ('unused_import', 2, 1),
            ('unused_import', 4, 1),
            ('unused_import', 5, 1),
            ('unused_import', 7, 1),
        ])
        self.assertEqual(self.text_of(root, found[1]), 'import flint/string')
        self.assertEqual(self.text_of(root, found[3]), 'import flint/result')
        # Removal skips the import whose line has a comment.
        before = (root / 'src/main.fl').read_text()
        expected = before.replace('import flint/list.{map}\n', '').replace('import flint/string\nimport flint/bool\n', '')
        self.fixes(root, expected, [('unused_import', 4, 1)])

    def fixes(self, root, expected, remaining, *args):
        # Each compiler fixes its own copy; both must write the same source.
        for name, compiler in compilers():
            with self.subTest(compiler=name):
                copy = Path(tempfile.mkdtemp())
                self.addCleanup(shutil.rmtree, copy)
                shutil.copytree(root, copy, dirs_exist_ok=True)
                p = self.run_cli(compiler, copy, 'lint', *args, '--fix', '--format', 'json', status=0)
                self.assertEqual(p.stdout, 'src/main.fl\n')
                self.assertEqual((copy / 'src/main.fl').read_text(), expected)
                self.assertEqual(self.codes(copy, *args), remaining)
                p = self.run_cli(compiler, copy, 'lint', *args, '--fix', status=0)
                self.assertEqual(p.stdout, '')
                self.assertEqual((copy / 'src/main.fl').read_text(), expected)
                self.run_cli(compiler, copy, 'check', status=0)

    def test_wildcard_variant(self):
        main = '''import shapes

type Colour { Red Green Blue }

fn name(c: Colour) -> Int {
  case c {
    Red -> 1
    Green -> 2
    _ -> 3
  }
}

fn guarded(c: Colour, flag: Bool) -> Int {
  case c {
    Red -> 1
    Green if flag -> 2
    _ -> 3
  }
}

fn two_left(c: Colour) -> Int {
  case c { Red -> 1 _ -> 2 }
}

fn partial(s: shapes.Shape) -> Int {
  case s {
    shapes.Circle(1) -> 1
    _ -> 2
  }
}

fn payload(s: shapes.Shape) -> Int {
  case s {
    shapes.Circle(r) -> r
    _ -> 0
  }
}

fn opaque_token(t: shapes.Token) -> Int {
  case t == shapes.token() { True -> 1 _ -> 0 }
}

fn number(n: Int) -> Int {
  case n { 1 -> 1 _ -> 0 }
}

pub opaque type Tree { Leaf(Int) Branch(Tree, Tree) }

fn opaque_local(tree: Tree) -> Int {
  case tree { Leaf(n) -> n _ -> 0 }
}

fn guarded_complete(c: Colour, flag: Bool) -> Int {
  case c { Red if flag -> 0 Red -> 1 Green -> 2 _ -> 3 }
}

fn partial_complete(s: shapes.Shape) -> Int {
  case s { shapes.Circle(0) -> 1 shapes.Circle(r) -> r _ -> 2 }
}

pub fn main() -> Int {
  name(Blue) + guarded(Red, True) + two_left(Green) + partial(shapes.Square(1)) + payload(shapes.Circle(1)) + opaque_token(shapes.token()) + number(1)
}
'''
        root = self.project(main, {'shapes.fl': SHAPES})
        self.assertEqual(self.codes(root), [])
        found = self.lint(root, '--warn', 'pedantic')
        wild = [f for f in found if f['code'] == 'wildcard_variant']
        self.assertEqual([(f['line'], f['column']) for f in wild], [(9, 5), (35, 5)])
        self.assertIn("'Blue'", wild[0]['message'])
        self.assertIn("'Square(_)'", wild[1]['hint'])
        # An explicit arm turns a new constructor into a checker error.
        explicit = main.replace('    _ -> 3\n  }\n}\n\nfn guarded', '    Blue -> 3\n  }\n}\n\nfn guarded')
        explicit = explicit.replace('type Colour { Red Green Blue }', 'type Colour { Red Green Blue Purple }')
        (root / 'src/main.fl').write_text(explicit)
        for name, compiler in compilers():
            p = self.run_cli(compiler, root, 'check', '--format', 'compact', status=1)
            self.assertIn('Purple', p.stderr, name)

    def test_missing_annotation(self):
        root = self.project('''import shapes

fn add(x, y) { x + y }

fn same(x) { x }

fn wrap(s) { [s, shapes.Circle(1)] }

fn typed(x: Int) -> Int { x }

pub fn main() -> Int {
  let f = fn(z) { z }
  let _ = same(f(1))
  let _ = wrap(shapes.Square(2))
  add(1, typed(2))
}
''', {'shapes.fl': SHAPES})
        self.assertEqual(self.codes(root), [])
        found = self.lint(root, '--warn', 'missing_annotation')
        self.assertEqual([(f['line'], f['column']) for f in found],
                         [(3, 4), (3, 8), (3, 11), (5, 4), (5, 9), (7, 4), (7, 9)])
        before = (root / 'src/main.fl').read_text()
        expected = (before.replace('fn add(x, y) {', 'fn add(x: Int, y: Int) -> Int {')
                    .replace('fn same(x) {', 'fn same(x: a) -> a {')
                    .replace('fn wrap(s) {', 'fn wrap(s: shapes.Shape) -> List(shapes.Shape) {'))
        self.fixes(root, expected, [], '--warn', 'missing_annotation')

    def test_unqualified_value_import(self):
        root = self.project('''import flint/list.{map}
import flint/option.{type Option as Maybe, Some}

pub fn main() -> Int {
  let xs = map([1], fn(x) { x })
  let o: Maybe(Int) = Some(1)
  case #(xs, o) { _ -> 0 }
}
''')
        self.assertEqual(self.codes(root), [])
        found = self.lint(root, '--warn', 'unqualified_value_import')
        self.assertEqual([(f['code'], f['line'], f['column']) for f in found], [('unqualified_value_import', 1, 20)])
        self.assertIn("'list.map'", found[0]['hint'])

    def test_policy_and_ci(self):
        manifest = ('name = "probe"\n\n[lint]\n'
                    'missing_annotation = "deny"\n'
                    'pedantic = "warn"\n'
                    'unused_import = "allow"\n')
        root = self.project('''import flint/string

type Colour { Red Green }

fn name(c: Colour) -> Int { case c { Red -> 1 _ -> 2 } }

fn noisy() -> Result(Int, Nil) { Ok(1) }

fn same(x) -> Int { x }

pub fn main() -> Int {
  noisy()
  name(Green) + same(1)
}
''', manifest=manifest)
        sources = {p: hashlib.sha256(p.read_bytes()).hexdigest() for p in root.rglob('*.fl')}
        for name, compiler in compilers():
            p = self.run_cli(compiler, root, 'check', status=0)
            self.assertEqual(p.stderr, '', name)
        # The rule setting wins over its group, whatever their order in the file.
        found = self.lint(root, status=1)
        self.assertEqual([(f['code'], f['severity']) for f in found],
                         [('wildcard_variant', 'warning'), ('missing_annotation', 'error'), ('discarded_result', 'warning')])
        # Then the command line in argument order.
        found = self.lint(root, '--deny', 'pedantic', '--allow', 'wildcard_variant', '--allow', 'missing_annotation', status=0)
        self.assertEqual([f['code'] for f in found], ['discarded_result'])
        (root / 'flint.toml').write_text('name = "probe"\n')
        pedantic = self.lint(root, '--warn', 'pedantic')
        self.assertEqual(sorted({f['code'] for f in pedantic}), ['discarded_result', 'missing_annotation', 'unused_import', 'wildcard_variant'])
        denied = self.lint(root, '--deny', 'warnings', status=1)
        self.assertEqual([(f['code'], f['severity']) for f in denied], [('unused_import', 'error'), ('discarded_result', 'error')])
        both = self.lint(root, '--warn', 'pedantic', '--deny', 'warnings', status=1)
        self.assertEqual({f['severity'] for f in both}, {'error'})
        self.assertEqual(len(both), len(pedantic))
        self.assertEqual(self.lint(root, '--allow', 'warnings'), [])
        self.assertEqual(sources, {p: hashlib.sha256(p.read_bytes()).hexdigest() for p in root.rglob('*.fl')})

    def test_invalid_configuration(self):
        root = self.project('pub fn main() -> Int { 0 }\n', manifest='name = "probe"\n[lint]\nloud = "warn"\n')
        for name, compiler in compilers():
            self.run_cli(compiler, root, 'check', status=0)
            p = self.run_cli(compiler, root, 'lint', '--format', 'compact', status=1)
            self.assertIn("flint.toml:3:1: unknown lint rule or group 'loud'", p.stderr, name)
        (root / 'flint.toml').write_text('name = "probe"\n[lint]\npedantic = "loud"\n')
        for name, compiler in compilers():
            p = self.run_cli(compiler, root, 'lint', '--format', 'compact', status=1)
            self.assertIn("flint.toml:3:1: invalid lint level 'loud' for 'pedantic'", p.stderr, name)
        (root / 'flint.toml').write_text('name = "probe"\n')
        for name, compiler in compilers():
            p = self.run_cli(compiler, root, 'lint', '--deny', 'nope', status=2)
            self.assertIn("unknown lint rule or group 'nope'", p.stderr, name)

    def test_errors_and_sorting(self):
        root = self.project('''import b
import flint/string

pub fn main() -> Int { b.x() }
''', {'b.fl': 'import flint/int\n\nfn lost() -> Int {\n  int.parse("1")\n  0\n}\n\npub fn x() -> Int { lost() }\n'})
        found = self.lint(root)
        self.assertEqual([(f['path'], f['line'], f['code']) for f in found],
                         [('src/b.fl', 4, 'discarded_result'), ('src/main.fl', 2, 'unused_import')])
        # After a type error only syntax rules report, and lint fails.
        (root / 'src/b.fl').write_text('import flint/int\n\nfn lost() -> Int {\n  int.parse("1")\n  "0"\n}\n\npub fn x() -> Int { lost() }\n')
        found = self.lint(root, status=1)
        self.assertEqual([(f['path'], f['code']) for f in found], [('src/main.fl', 'unused_import')])
        for name, compiler in compilers():
            p = self.run_cli(compiler, root, 'lint', '--fix', status=1)
            self.assertIn('no files were changed', p.stderr, name)
            self.assertIn('import flint/string', (root / 'src/main.fl').read_text())

    def test_once_and_cached(self):
        root = self.project('''import flint/int

fn parse(text: String) -> Result(Int, Nil) { int.parse(text) }

fn keep(x) {
  parse("1")
  x
}

pub fn main() -> Int {
  let _ = keep("a")
  let _ = keep([True])
  keep(1)
}
''')
        # Three specializations of keep, one source occurrence.
        fresh = self.codes(root)
        self.assertEqual(fresh, [('discarded_result', 6, 3)])
        self.assertFalse((root / 'build').exists())
        # A build cache from either compiler changes neither findings nor the cache.
        for name, compiler in compilers():
            self.run_cli(compiler, root, 'build', status=0)
            before = {p: p.stat().st_mtime_ns for p in (root / 'build').rglob('*')}
            self.assertEqual(self.codes(root), fresh, name)
            self.assertEqual(before, {p: p.stat().st_mtime_ns for p in (root / 'build').rglob('*')}, name)

    def test_library(self):
        for name, compiler in compilers():
            with self.subTest(compiler=name):
                tmp = tempfile.TemporaryDirectory()
                self.addCleanup(tmp.cleanup)
                root = Path(tmp.name) / 'clock'
                shutil.copytree(ROOT / 'examples/clock', root, ignore=shutil.ignore_patterns('build'))
                p = self.run_cli(compiler, root, 'lint', '--lib', '--format', 'json', status=0)
                self.assertEqual(p.stderr, '')
                self.assertFalse((root / 'build' / 'libclock.a').exists())
                api = root / 'src/api.fl'
                api.write_text('import flint/string\n' + api.read_text())
                p = self.run_cli(compiler, root, 'lint', '--lib', '--format', 'json', status=0)
                self.assertEqual([json.loads(l)['code'] for l in p.stderr.splitlines()], ['unused_import'])


if __name__ == '__main__':
    FLINT = str(Path(sys.argv[1]).resolve())
    FRONT = str(Path(sys.argv[2]).resolve()) if len(sys.argv) > 2 else None
    unittest.main(argv=sys.argv[:1])
