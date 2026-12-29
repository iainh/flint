"""Compare release builds in shuffled rounds. Supply Flint paths and/or --languages."""

import argparse
import csv
from importlib import import_module
import math
import os
from pathlib import Path
import random
from statistics import median
import subprocess
import tempfile

from seven import BATCH, WORKLOADS, timed, verify


LARGE = 22_000_000
FLINT = ('baseline', 'local-only', 'guarded')
LANGUAGES = ('zig', 'blood', 'roc')


def build_project(root, adapter, compiler, workload):
    adapter.write(root, workload, 'base')
    if not compiler:
        # Match Flint's n..1 traversal without changing the archived v0.12
        # generators. Blood and Roc retain their original unsigned types.
        language = adapter.__name__.split('.')[-1]
        path = root / ('main.' + language)
        source = path.read_text()
        edits = {
            'zig': [('i: i64 = 1', 'i: i64 = n'), ('i <= n', 'i != 0'), ('i += 1', 'i -= 1')],
            'blood': [('i: u64 = 1', 'i: u64 = n'), ('i <= n', 'i != 0'), ('i += 1', 'i -= 1')],
            'roc': [('$i = 1', '$i = n'), ('$i <= n', '$i != 0'), ('$i + 1', '$i - 1')],
        }
        for old, new in edits[language]:
            if source.count(old) != 1:
                raise ValueError(f'expected one {old!r} in {path}')
            source = source.replace(old, new)
        path.write_text(source)
    if hasattr(adapter, 'prepare'):
        adapter.prepare(root)
    command = adapter.build(root, 'opt')
    if compiler:
        command[0] = compiler
    elif command[0] == 'zig':
        # https://ziglang.org/documentation/0.17.1/#ReleaseSafe keeps safety
        # checks enabled, unlike the ReleaseFast comparison in seven.py.
        command[command.index('-OReleaseFast')] = '-OReleaseSafe'
    build, _, _ = timed(root, command)
    return build


def measure(root, adapter, compiler, workload, rng):
    # Rebuild each Flint project from scratch. The external controls compare
    # runtime only, so reuse their binaries and leave build time blank.
    build = build_project(root, adapter, compiler, workload) if compiler else ''
    size = sum(path.stat().st_size for path in adapter.files(root, 'opt'))
    if workload != 'batch':
        # Single-result controls include launch through exit, not a loop rate.
        control, _ = verify(adapter, root, workload, 'base', 'opt', 200)
        return build, size, control, '', '', ''

    # seven.verify checks exit status and exact output against seven.expected.
    # Exercise a partial period too: both timed inputs end at a wraparound.
    verify(adapter, root, workload, 'base', 'opt', 10007)
    times = {}
    for n in rng.sample([BATCH, LARGE], 2):
        # seven.timed gives a fresh process 500 ms to block on stdin (no
        # handshake), then times input delivery through checksum and exit.
        times[n], _ = verify(adapter, root, workload, 'base', 'opt', n, prestart=True)
    # Difference on the same binary before ranking, to estimate marginal cost
    # without a constant I/O and exit cost. Keep noisy negative samples too.
    slope = (times[LARGE] - times[BATCH]) / (LARGE - BATCH)
    return build, size, '', times[BATCH], times[LARGE], slope


def summarize(path):
    groups = {}
    with path.open() as stream:
        for row in csv.DictReader(stream):
            for metric in ('build_ns', 'app_bytes', 'control_ns', 'batch_2M_ns',
                           'batch_22M_ns', 'ns_per_item'):
                if row[metric]:
                    value = float(row[metric])
                    if metric.endswith('_ns'):
                        metric = metric[:-3] + '_ms'
                        value /= 1e6
                    key = row['workload'], row['variant'], metric
                    groups.setdefault(key, []).append(value)
    print('workload,variant,metric,count,median,p95')
    for key, values in sorted(groups.items()):
        values.sort()
        # Nearest rank as in seven.summarize: observation 19 of 20.
        p95 = values[math.ceil(.95 * len(values)) - 1]
        print(*key, len(values), round(median(values), 6), round(p95, 6), sep=',')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in FLINT:
        parser.add_argument('--' + name, type=Path, metavar='FLINT')
    parser.add_argument('--languages', nargs='+', choices=LANGUAGES, default=[],
                        help='additional batch variants on PATH (Zig 0.17.1 ReleaseSafe)')
    parser.add_argument('--samples', type=int, default=20)
    parser.add_argument('--output', type=Path, default=Path('ranges.csv'))
    parser.add_argument('--summary', type=Path)
    args = parser.parse_args()
    if args.summary:
        return summarize(args.summary)
    if args.samples < 1:
        parser.error('samples must be positive')
    variants = {}
    for name in FLINT:
        path = getattr(args, name.replace('-', '_'))
        if path:
            if not path.is_file() or not os.access(path, os.X_OK):
                parser.error(f'{path} is not an executable file')
            variants[name] = path.resolve()
    variants.update(dict.fromkeys(args.languages))
    if not variants:
        parser.error('supply at least one Flint path or --languages')
    if 'zig' in variants and subprocess.check_output(['zig', 'version']).strip() != b'0.17.1':
        parser.error('expected Zig 0.17.1 on PATH')

    # Like seven.main, discard one complete warm-up. Write only complete
    # rounds so interrupted runs still compare equal numbers of observations.
    rng = random.Random(13)
    order = [(name, workload) for name, compiler in variants.items()
             for workload in (WORKLOADS if compiler else ('batch',))]
    with tempfile.TemporaryDirectory() as tmp, args.output.open('w') as stream:
        os.environ['BLOOD_CACHE_DIR'] = str(Path(tmp) / 'cache')
        for name in args.languages:
            root = Path(tmp) / name
            root.mkdir()
            build_project(root, import_module('compare.' + name), None, 'batch')
        writer = csv.writer(stream, lineterminator='\n')
        writer.writerow(('round', 'variant', 'workload', 'build_ns', 'app_bytes',
                         'control_ns', 'batch_2M_ns', 'batch_22M_ns', 'ns_per_item'))
        for index in range(args.samples + 1):
            rng.shuffle(order)
            rows = []
            for name, workload in order:
                compiler = variants[name]
                adapter = import_module('compare.' + ('flint' if compiler else name))
                print(index, name, workload, compiler or name, flush=True)
                root = Path(tmp) / name
                if compiler:
                    root = root / str(index) / workload
                    root.mkdir(parents=True)
                rows.append((index, name, workload, *measure(root, adapter, compiler, workload, rng)))
            if index:
                writer.writerows(rows)
                stream.flush()
    summarize(args.output)


if __name__ == '__main__':
    main()
