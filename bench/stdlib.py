"""Linux runtime benchmark: python3 bench/stdlib.py --output stdlib.csv"""

import argparse
import csv
import math
from pathlib import Path
import random
from statistics import median
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]


def checksum(values):
    result = 0
    for value in values:
        result = (result * 31 + value) & 0xffffffffffffffff
    return result


def summarize(path):
    groups = {}
    with path.open() as stream:
        for row in csv.DictReader(stream):
            key = row['operation'], row['bytes'], row['items']
            elapsed = int(row['elapsed_ns'])
            metrics = {'ms': elapsed / 1e6, 'MiB/s': int(row['bytes']) * 1e9 / (2**20 * elapsed),
                       'allocations': int(row['allocations']), 'requested_bytes': int(row['requested_bytes'])}
            for metric, value in metrics.items():
                groups.setdefault((*key, metric), []).append(value)
    print('operation,bytes,items,metric,samples,median,p95')
    for key, values in sorted(groups.items()):
        values.sort()
        p95 = values[math.ceil(.95 * len(values)) - 1]  # nearest rank, as in tasks.py
        print(*key, len(values), round(median(values), 6), round(p95, 6), sep=',')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--samples', type=int, default=20)
    parser.add_argument('--output', type=Path, default=Path('stdlib.csv'))
    parser.add_argument('--summary', type=Path, help='summarize an existing raw CSV instead')
    args = parser.parse_args()
    if args.summary:
        return summarize(args.summary)
    if args.samples < 1:
        parser.error('samples must be positive')

    # Distinct identifiers and constants, with 2-, 3- and 4-byte scalars in
    # comments (RFC 3629 §3). Python supplies independent byte and rune walks.
    functions = range(32768)
    text = ''.join(f'// café → 🌲\nfn add_{i}(x: Int) -> Int {{ x + {i} }}\n' for i in functions)
    source = text.encode()
    code = [f'Word add_{i}(Word x) {{ return x + {i}; }}\n'.encode() for i in functions]
    # fl_concat copies both arguments (runtime.c). Cap its quadratic work
    # and compare the writer on exactly that prefix as well as the full file.
    prefix = b''.join(code[:2048])
    runs = [('get', source, len(source)), ('decode', source, len(text)), ('hash', source, 1),
            ('writer', b''.join(code), len(code)), ('writer', prefix, 2048), ('concat', prefix, 2048)]
    expected = {'get': checksum(source), 'decode': checksum(map(ord, text))}
    rng = random.Random(13)
    with tempfile.TemporaryDirectory() as tmp:
        binary = Path(tmp) / 'stdlib'
        command = ['cc', '-std=c11', '-O3', '-DFLINT_NO_MAIN', '-Isrc', 'bench/stdlib.c',
                   'src/runtime.c', 'src/bytes.c', 'src/string.c', '-Wl,--wrap=malloc',
                   '-Wl,--wrap=calloc', '-Wl,--wrap=realloc', '-o', str(binary)]
        print(*command, file=sys.stderr)
        subprocess.run(command, cwd=ROOT, check=True)
        with args.output.open('w') as stream:
            writer = csv.writer(stream, lineterminator='\n')
            writer.writerow(('round', 'operation', 'bytes', 'items', 'elapsed_ns', 'allocations',
                             'requested_bytes', 'checksum'))
            for index in range(args.samples + 1):
                rng.shuffle(runs)
                rows = []
                for op, data, items in runs:
                    out = subprocess.check_output([binary, op, str(len(data))], input=data, timeout=60)
                    count, ns, calls, requested, result = map(int, out.split(b','))
                    if op == 'hash':
                        expected.setdefault(op, result)  # stable across fresh processes
                    if count != items or ns <= 0 or result != expected.get(op, 0):
                        raise ValueError(f'{op} failed validation: {out!r}')
                    rows.append((index, op, len(data), count, ns, calls, requested, result))
                if index:  # discard warm-up, save only complete validated rounds
                    writer.writerows(rows)
                    stream.flush()
    summarize(args.output)


if __name__ == '__main__':
    main()
