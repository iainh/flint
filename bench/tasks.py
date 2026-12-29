"""Compare release task.map builds: python3 bench/tasks.py --baseline OLD --candidate NEW"""

import argparse
import csv
import math
import os
from pathlib import Path
import random
from statistics import median
import subprocess
import sys
import tempfile
from time import perf_counter_ns


SOURCE = '''import flint/io
import flint/list
import flint/task

fn range(n: Int, acc: List(Int)) -> List(Int) {
  case n {
    0 -> acc
    _ -> range(n - 1, [n, ..acc])
  }
}

@native_only
pub fn main() -> Int {
  case task.read_ints() {
    Ok([n]) -> case task.map(range(n, []), fn(x) { x * 13 / 100 }) {
      Ok(values) -> {
        io.println_int(list.fold(values, 0, fn(acc, x) { (acc * 31 + x) % 1000000007 }))
        0
      }
      Error(_) -> 1
    }
    _ -> 1
  }
}
'''


def timed(root, command, **kwargs):
    start = perf_counter_ns()
    result = subprocess.run(command, cwd=root, capture_output=True, timeout=60, **kwargs)
    elapsed = perf_counter_ns() - start
    if result.returncode:
        raise RuntimeError(f'{command} exited {result.returncode}: {result.stderr!r}')
    return elapsed, result.stdout


def summarize(path):
    groups = {}
    with path.open() as stream:
        for row in csv.DictReader(stream):
            for metric in ('build_ns', 'app_bytes', 'app_1_worker_ns', 'app_2_workers_ns'):
                value = int(row[metric])
                if metric.endswith('_ns'):
                    metric = metric[:-3] + '_ms'
                    value /= 1e6
                key = row['variant'], row['items'], metric
                groups.setdefault(key, []).append(value)
    print('variant,items,metric,count,median,p95')
    for key, values in sorted(groups.items()):
        values.sort()
        p95 = values[math.ceil(.95 * len(values)) - 1]  # nearest rank
        print(*key, len(values), round(median(values), 6), round(p95, 6), sep=',')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--baseline', type=Path)
    parser.add_argument('--candidate', type=Path)
    parser.add_argument('--samples', type=int, default=20)
    parser.add_argument('--items', type=int, default=200_003)
    parser.add_argument('--output', type=Path, default=Path('tasks.csv'))
    parser.add_argument('--summary', type=Path, help='summarize an existing raw CSV instead')
    args = parser.parse_args()
    if args.summary:
        return summarize(args.summary)
    if args.samples < 1 or args.items < 1:
        parser.error('samples and items must be positive')
    compilers = {}
    for name, path in [('baseline', args.baseline), ('candidate', args.candidate)]:
        if not path or not path.is_file() or not os.access(path, os.X_OK):
            parser.error(f'--{name} must point to an executable file')
        compilers[name] = path.resolve()

    # Compute the ordered reference once, outside the timed processes.
    data = f'{args.items}\n'.encode()
    checksum = 0
    for i in range(1, args.items + 1):
        checksum = (checksum * 31 + i * 13 // 100) % 1_000_000_007
    expected = f'{checksum}\n'.encode()
    rng = random.Random(13)
    builds = list(compilers)
    runs = [(name, workers) for name in compilers for workers in (1, 2)]
    with args.output.open('w') as stream:
        writer = csv.writer(stream, lineterminator='\n')
        writer.writerow(('round', 'variant', 'items', 'build_ns', 'app_bytes',
                         'app_1_worker_ns', 'app_2_workers_ns', 'checksum'))
        for index in range(args.samples + 1):
            rng.shuffle(builds)
            rng.shuffle(runs)
            print(index, builds, runs, file=sys.stderr, flush=True)
            with tempfile.TemporaryDirectory() as tmp:
                rows = {}
                for name in builds:
                    root = Path(tmp) / name
                    (root / 'src').mkdir(parents=True)
                    (root / 'flint.toml').write_text('name="probe"\n')
                    (root / 'src/main.fl').write_text(SOURCE)
                    # Fresh project, compiler launch through link and exit.
                    # Both worker counts use this same release executable.
                    build, _ = timed(root, [compilers[name], 'build', '--release'])
                    rows[name] = (index, name, args.items, build, (root / 'build/probe').stat().st_size)
                times = {}
                for name, workers in runs:
                    env = dict(os.environ, FLINT_WORKERS=str(workers))
                    # Launch through exit, including stdin, list construction,
                    # worker startup, map, ordered fold, output and cleanup.
                    elapsed, out = timed(Path(tmp) / name, ['./build/probe'], input=data, env=env)
                    if out != expected:
                        raise RuntimeError(f'{name} workers={workers}: {out!r} != {expected!r}')
                    times[name, workers] = elapsed
                # Discard the warm-up and publish only complete, checked rounds.
                if index:
                    for name in builds:
                        writer.writerow((*rows[name], times[name, 1], times[name, 2], checksum))
                    stream.flush()
    summarize(args.output)


if __name__ == '__main__':
    main()
