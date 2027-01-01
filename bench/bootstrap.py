"""Compare release builds from flint and a self-built front on Linux. See bootstrap.md."""

import argparse
import csv
import math
import os
from pathlib import Path
import random
import shutil
from statistics import median
import subprocess
import tempfile
from time import perf_counter_ns


ROOT = Path(__file__).resolve().parents[1]
PROJECTS = {
    'compiler': (b'', b''),
    'examples/receipt': (b'200\n', b'tax=26 total=226\n'),
    'examples/batch': (b'200 100 -199 0\n', b'taxes=26,13,-25,0\n'),
    'bench/programs/arithmetic': (b'', b'18425000\n'),
    'bench/programs/lists': (b'', b'105893287500\n'),
    'bench/programs/stream': (b'', b'33554432\n'),
}
LLVM_PROJECTS = {
    'bench/programs/stream': PROJECTS['bench/programs/stream'],
    'bench/programs/floats': (b'', b'111302522057\n'),
    'bench/programs/bitwise': (b'', b'983173478\n'),
    'bench/programs/immutable': (b'', b'916518000\n'),
}
COMMON = ['parse_ns', 'sema_ns', 'contracts_ns', 'specialize_ns', 'codegen_ns', 'publish_ns', 'total_ns']
EXTRA = {'zig': ['import_ns', 'check_ns', 'ownership_ns', 'link_ns'], 'front': ['library_ns']}


def measure(project, command, stdin, stdout):
    # GNU time %M records peak RSS even when Clang is the largest child.
    # As in frontend.py, include wrapper startup rather than rounding to 10 ms.
    # https://www.gnu.org/software/time/manual/time.html
    rss = project / 'rss'
    argv = ['/usr/bin/time', '-f', '%M', '-o', rss, *command]
    start = perf_counter_ns()
    result = subprocess.run(argv, cwd=project, input=stdin, capture_output=True, timeout=180)
    elapsed = perf_counter_ns() - start
    if result.returncode or result.stdout != stdout or (command[-1] != '--timings' and result.stderr):
        raise RuntimeError((command, result.returncode, result.stdout, result.stderr))
    peak = int(rss.read_text())
    if peak <= 0:
        raise ValueError(f'invalid peak RSS: {peak}')
    return elapsed, peak, result.stderr.decode()


def sample(root, path, variant, command, fixture):
    project = root / path
    name = 'front' if path == 'compiler' else project.name
    binary = project / 'build' / name
    if binary.parent.exists():
        shutil.rmtree(binary.parent)
    build, peak, report = measure(project, command, b'', b'')
    # Zig also reports check.<symbol> and generate.<symbol> for functions
    # whose names can end in _ns, including process.monotonic_ns itself.
    expected = set(COMMON + EXTRA[variant])
    phases = {}
    for line in report.splitlines():
        key, _, value = line.partition('=')
        if key in expected:
            phases[key] = int(value)
    if phases.keys() != expected or not 0 < phases['total_ns'] <= build or min(phases.values()) < 0:
        raise ValueError(f'invalid {variant} timings: {report}')
    # The generated compiler checks its own sources. For the other programs,
    # compare stdout against a known result, not just the other compiler.
    run = [binary, '--check'] if path == 'compiler' else [binary]
    elapsed, run_peak, _ = measure(project, run, *fixture)
    return dict(project=project.name, compiler=variant, build_ns=build, build_KiB=peak,
                run_ns=elapsed, run_KiB=run_peak, exe_bytes=binary.stat().st_size, **phases)


def summarize(path):
    groups = {}
    with path.open() as stream:
        for row in csv.DictReader(stream):
            for metric, value in row.items():
                if value and metric not in ('round', 'project', 'compiler'):
                    groups.setdefault((row['project'], row['compiler'], metric), []).append(int(value))
    print('project,compiler,metric,samples,median,p95')
    for key, values in sorted(groups.items()):
        values.sort()
        print(*key, len(values), median(values), values[math.ceil(.95 * len(values)) - 1], sep=',')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('flint', nargs='?', type=Path)
    parser.add_argument('--samples', type=int, default=20)
    parser.add_argument('--llvm', action='store_true', help='run just the LLVM workloads and stream control')
    parser.add_argument('--compiler-input', type=Path, help='also benchmark a fixed compiler src directory after bootstrapping')
    parser.add_argument('--output', type=Path, default=Path('bootstrap.csv'))
    parser.add_argument('--summary', type=Path, help='summarize an existing raw CSV instead')
    args = parser.parse_args()
    if args.summary:
        return summarize(args.summary)
    if not args.flint or not args.flint.is_file() or args.samples < 1:
        parser.error('provide a flint executable and a positive sample count')
    cpus = sorted(os.sched_getaffinity(0))
    if len(cpus) < 2:
        parser.error('matched runs require two CPUs')
    os.sched_setaffinity(0, cpus[:2])
    os.environ['FLINT_WORKERS'] = '2'
    rng = random.Random(18)
    projects = LLVM_PROJECTS if args.llvm else PROJECTS
    if args.compiler_input:
        projects = {**projects, 'compiler': PROJECTS['compiler']}
    paths = list(projects)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        # link.root accepts compiler/build/front and the archive layout.
        # Keep stage 2 outside build/ so a measured rebuild cannot replace it.
        (root / 'src').symlink_to(ROOT / 'src')
        for path in dict.fromkeys(['compiler', *paths]):
            shutil.copytree(ROOT / path / 'src', root / path / 'src')
            shutil.copy(ROOT / path / 'flint.toml', root / path)
        compiler = root / 'compiler'
        shutil.copy(ROOT / 'compiler/support.c', compiler)
        # Match the release layout. Prepare the host runtime once, outside
        # the timed builds, just as flint embeds it when building the CLI.
        subprocess.run(['sh', 'compiler/build-runtime.sh', root], cwd=ROOT, check=True)
        zig = [args.flint.resolve(), 'build', '--release']
        subprocess.run(zig, cwd=compiler, check=True)
        subprocess.run([compiler / 'build/front', '--build'], cwd=compiler, check=True)
        (compiler / 'build/front').rename(root / 'front')
        if args.compiler_input:
            # The seed must use this checkout's backend. Only the measured
            # input should stay identical across compiler revisions.
            shutil.rmtree(compiler / 'src')
            shutil.copytree(args.compiler_input, compiler / 'src')
        variants = [('zig', [*zig, '--timings']), ('front', [root / 'front', '--build', '--timings'])]
        with args.output.open('w') as stream:
            fields = ['round', 'project', 'compiler', 'build_ns', 'build_KiB', 'run_ns', 'run_KiB', 'exe_bytes']
            writer = csv.DictWriter(stream, fields + COMMON + EXTRA['zig'] + EXTRA['front'], lineterminator='\n')
            writer.writeheader()
            for index in range(args.samples + 1):
                rows = []
                rng.shuffle(paths)
                for path in paths:
                    rng.shuffle(variants)
                    for variant, command in variants:
                        rows.append(dict(round=index, **sample(root, path, variant, command, projects[path])))
                if index:  # Drop the warm-up. Publish only complete pairs.
                    writer.writerows(rows)
                    stream.flush()
    summarize(args.output)


if __name__ == '__main__':
    main()
