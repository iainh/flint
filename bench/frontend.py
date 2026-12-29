"""Linux front-end benchmark: python3 bench/frontend.py path/to/front --output frontend.csv"""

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


def summarize(path):
    groups = {}
    with path.open() as stream:
        for row in csv.DictReader(stream):
            key = row['project'], row['files'], row['bytes'], row['mode'], row['workers']
            elapsed = int(row['elapsed_ns'])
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
    rng = random.Random(13)
    with tempfile.TemporaryDirectory() as tmp:
        generated = Path(tmp).resolve()
        generate(generated)
        rss = generated / 'rss'
        runs = []
        for name, project in [('receipt', ROOT / 'examples/receipt'), ('compiler', ROOT / 'compiler'),
                              ('generated', generated)]:
            files = [p for p in (project / 'src').rglob('*.fl') if p.is_file()]
            if not files:
                parser.error(f'no Flint sources in {project}/src')
            size = sum(p.stat().st_size for p in files)
            for mode, workers in [('serial', 1), ('parallel', 1), ('parallel', 2), ('parallel', 4)]:
                runs.append((name, project, len(files), size, mode, workers))

        with args.output.open('w') as stream:
            writer = csv.writer(stream, lineterminator='\n')
            writer.writerow(('round', 'project', 'files', 'bytes', 'mode', 'workers', 'elapsed_ns', 'peak_KiB'))
            for index in range(args.samples + 1):
                rng.shuffle(runs)
                rows = []
                for name, project, count, size, mode, workers in runs:
                    env = dict(os.environ, FLINT_WORKERS=str(workers))
                    # GNU time %M (https://www.gnu.org/software/time/manual/time.html)
                    # isolates child RSS. As in clean.py, include wrapper startup in
                    # wall time: %e rounds short invocations down to 0.00 seconds.
                    command = ['/usr/bin/time', '-f', '%M', '-o', rss, front, f'--{mode}']
                    start = perf_counter_ns()
                    result = subprocess.run(command, cwd=project, env=env, capture_output=True, timeout=60)
                    elapsed = perf_counter_ns() - start
                    if result.returncode or result.stderr or result.stdout != f'ok={count}\n'.encode():
                        raise RuntimeError(f'{name} {mode} workers={workers}: exit {result.returncode}, '
                                           f'stdout={result.stdout!r}, stderr={result.stderr!r}, expected ok={count}')
                    peak = int(rss.read_text())
                    if elapsed <= 0 or peak <= 0:
                        raise ValueError(f'{name}: invalid measurement {elapsed} ns, {peak} KiB')
                    rows.append((index, name, count, size, mode, workers, elapsed, peak))
                if index:  # Discard warm-up and save only complete validated rounds.
                    writer.writerows(rows)
                    stream.flush()
    summarize(args.output)


if __name__ == '__main__':
    main()
