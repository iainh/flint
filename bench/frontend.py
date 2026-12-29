"""Linux front-end benchmark: python3 bench/frontend.py path/to/front --output frontend.csv

For a matched comparison, build the reference with Zig 0.17.1:
zig build-exe src/frontend_reference.zig -O ReleaseFast -femit-bin=frontend-reference
Pass --reference ./frontend-reference --baseline path/to/v0.16.1/front with the
current front. Build both Flint executables with --release (see bench/frontend.md).
"""

import argparse
import csv
import math
import os
from pathlib import Path
import random
from statistics import median
import subprocess
import tempfile
from time import perf_counter_ns


ROOT = Path(__file__).resolve().parents[1]


def generate(project):
    # Use receipt's local imports and stdlib.py's distinct function bodies.
    src = project / 'src'
    src.mkdir()
    (project / 'flint.toml').write_text('name = "generated"\nversion = "0.1.0"\n')
    imports = []
    for i in range(256):
        imports.append(f'import part_{i}\n')
        (src / f'part_{i}.fl').write_text(''.join(
            f'pub fn add_{j}(x: Int) -> Int {{ x + {64 * i + j} }}\n' for j in range(64)))
    (src / 'main.fl').write_text(''.join(imports) + 'pub fn main() -> Int { part_0.add_0(0) }\n')


def single_file(root, name, text):
    project = root / name
    (project / 'src').mkdir(parents=True)
    (project / 'flint.toml').write_text(f'name = "{name}"\nversion = "0.1.0"\n')
    (project / 'src/main.fl').write_text(text)
    return name, project


def dense(root):
    # Retain 100,000 statements in one block (compiler/src/expr.fl).
    return single_file(root, 'dense', 'fn f() { ' + '1 ' * 100_000 + '}\n')


def summarize(path):
    groups = {}
    with path.open() as stream:
        for row in csv.DictReader(stream):
            key = row['project'], row['files'], row['bytes'], row['mode'], row['workers']
            elapsed = int(row['elapsed_ns'])
            # Whole source bytes read, not tokens consumed. On early failure this
            # measures time to reject the input, not successful parsing throughput.
            metrics = {'ms': elapsed / 1e6, 'MiB/s': int(row['bytes']) * 1e9 / (2**20 * elapsed),
                       'peak_KiB': int(row['peak_KiB'])}
            for metric, value in metrics.items():
                groups.setdefault((*key, metric), []).append(value)
    print('project,files,bytes,mode,workers,metric,samples,median,p95')
    for key, values in sorted(groups.items()):
        values.sort()
        p95 = values[math.ceil(.95 * len(values)) - 1]  # nearest rank, as in stdlib.py
        print(*key, len(values), round(median(values), 6), round(p95, 6), sep=',')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('front', type=Path, nargs='?')
    parser.add_argument('--reference', type=Path, help='Zig frontend-reference for matched runs')
    parser.add_argument('--baseline', type=Path, help='previous front for matched runs (e.g. v0.16.1)')
    parser.add_argument('--samples', type=int, default=20)
    parser.add_argument('--output', type=Path, default=Path('frontend.csv'))
    parser.add_argument('--summary', type=Path, help='summarize an existing raw CSV instead')
    args = parser.parse_args()
    if args.summary:
        return summarize(args.summary)
    if not args.front or not args.front.is_file():
        parser.error('provide the front-end binary')
    if args.samples < 1:
        parser.error('samples must be positive')

    front = args.front.resolve()
    if args.reference or args.baseline:
        if not (args.reference and args.reference.is_file() and args.baseline and args.baseline.is_file()):
            parser.error('matched runs require both --reference and --baseline binaries')
        # FLINT_WORKERS does not govern std.Io.Group in src/project.zig.
        # Children inherit the same two CPUs without a timed taskset wrapper:
        # https://man7.org/linux/man-pages/man2/sched_setaffinity.2.html
        cpus = sorted(os.sched_getaffinity(0))
        if len(cpus) < 2:
            parser.error('matched runs require two available CPUs')
        os.sched_setaffinity(0, cpus[:2])
        variants = [('zig', args.reference.resolve(), 'parallel', 2),
                    ('baseline', args.baseline.resolve(), 'parallel', 2),
                    ('flint', front, 'parallel', 2)]
    else:
        variants = [('serial', front, 'serial', 1)] + [('parallel', front, 'parallel', n) for n in (1, 2, 4)]
    rng = random.Random(13)
    with tempfile.TemporaryDirectory() as tmp:
        generated = Path(tmp).resolve()
        generate(generated)
        rss = generated / 'rss'
        # Share one current checkout and one generated corpus across releases.
        projects = [('receipt', ROOT / 'examples/receipt'), ('compiler', ROOT / 'compiler'),
                    ('generated', generated)]
        if args.reference:
            # Separate the cost of retaining a large block from scanning past
            # an invalid function name (src/parser.zig and compiler/src/parser.fl).
            projects.append(dense(generated))
            projects.append(single_file(generated, 'early', 'fn ( ' + '()' * 400_000))
        runs = []
        for name, project in projects:
            files = [p for p in (project / 'src').rglob('*.fl') if p.is_file()]
            if not files:
                parser.error(f'no Flint sources in {project}/src')
            size = sum(p.stat().st_size for p in files)
            expected = (0, f'ok={len(files)}\n'.encode(), b'')
            if name == 'early':
                expected = (1, b'', b'src/main.fl:1:4: expected a name\n')
            for variant in variants:
                runs.append((name, project, len(files), size, expected, variant))

        with args.output.open('w') as stream:
            writer = csv.writer(stream, lineterminator='\n')
            writer.writerow(('round', 'project', 'files', 'bytes', 'mode', 'workers', 'elapsed_ns', 'peak_KiB'))
            for index in range(args.samples + 1):
                rng.shuffle(runs)
                rows = []
                for name, project, count, size, expected, variant in runs:
                    label, binary, mode, workers = variant
                    env = dict(os.environ, FLINT_WORKERS=str(workers))
                    # GNU time %M (https://www.gnu.org/software/time/manual/time.html)
                    # isolates child RSS. As in clean.py, include wrapper startup in
                    # wall time: %e rounds short invocations down to 0.00 seconds.
                    # -q keeps the expected nonzero exit out of the RSS file.
                    command = ['/usr/bin/time', '-q', '-f', '%M', '-o', rss, binary, f'--{mode}']
                    start = perf_counter_ns()
                    result = subprocess.run(command, cwd=project, env=env, capture_output=True, timeout=60)
                    elapsed = perf_counter_ns() - start
                    actual = result.returncode, result.stdout, result.stderr
                    if actual != expected:
                        raise RuntimeError(f'{name} {label} workers={workers}: got {actual!r}, expected {expected!r}')
                    peak = int(rss.read_text())
                    if elapsed <= 0 or peak <= 0:
                        raise ValueError(f'{name}: invalid measurement {elapsed} ns, {peak} KiB')
                    rows.append((index, name, count, size, label, workers, elapsed, peak))
                if index:  # Discard warm-up and save only complete validated rounds.
                    writer.writerows(rows)
                    stream.flush()
    summarize(args.output)


if __name__ == '__main__':
    main()
