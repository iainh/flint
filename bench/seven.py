"""Run the seven-language comparison serially. See compare/README.md."""

import argparse
import csv
from functools import cache
from importlib import import_module
import itertools
import math
import os
from pathlib import Path
import random
from select import select
import signal
from statistics import median
import subprocess
import tempfile
import time
from unittest.mock import patch

from environment import report_environment
from incremental import resident, request


LANGUAGES = ('flint', 'zig', 'rust', 'ocaml', 'gleam', 'blood', 'roc')
WORKLOADS = ('receipt', 'chain', 'batch')
BATCH = 2_000_000


@cache
def expected(workload, edit, n):
    # Derive the checksum independently of the generated loops. A complete
    # period contains each residue once, including zero at the wraparound.
    rate = 15 if edit == 'private' else 13
    delta = 3 if edit == 'public' else 0
    if workload == 'receipt':
        tax = n * rate // 100 + delta
        answer = f'tax={tax} total={n + tax}'
    elif workload == 'chain':
        answer = n + 55 + (2 if edit == 'private' else delta)
    else:
        periods, tail = divmod(n, 10000)
        answer = (periods * sum(i * rate // 100 for i in range(10000))
                  + sum(i * rate // 100 for i in range(1, tail + 1)) + n * delta)
    return f'{answer}\n'.encode()


def timed(root, argv, stdin=b'', prestart=False):
    # GNU time %M is the largest process high-water mark, not the sum of
    # simultaneous children. Keep it off stderr so diagnostics remain intact.
    peak = root.parent / 'peak_KiB'
    start = time.perf_counter_ns()
    with subprocess.Popen(['/usr/bin/time', '-f', '%M', '-o', peak, *argv], cwd=root,
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          start_new_session=True) as proc:
        if prestart:
            # Every program waits for its one input line. Give even a fresh
            # BEAM VM time to start. Include input delivery, output and exit.
            time.sleep(0.5)
            start = time.perf_counter_ns()
        try:
            out, err = proc.communicate(stdin, timeout=180)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            raise
        elapsed = time.perf_counter_ns() - start
    if proc.returncode:
        raise RuntimeError(f'{argv} exited {proc.returncode}: {(err or out)[:1200]!r}')
    return elapsed, int(peak.read_text()), out


def verify(adapter, root, workload, edit, mode, n, prestart=False):
    elapsed, peak, out = timed(root, adapter.run(root, mode), f'{n}\n'.encode(), prestart)
    want = expected(workload, edit, n)
    if out != want:
        raise RuntimeError(f'{adapter.__name__} {mode} {workload} {edit} {n}: {out!r} != {want!r}')
    return elapsed, peak


def measure(adapter, root, workload, mode):
    adapter.write(root, workload, 'base')
    command = adapter.build(root, mode)
    if command is None:
        return []
    if hasattr(adapter, 'prepare'):
        adapter.prepare(root)
    elapsed, peak, _ = timed(root, command)
    if mode == 'check':
        return [('check', elapsed, peak, '')]
    size = sum(path.stat().st_size for path in adapter.files(root, mode))
    rows = [('clean-' + mode, elapsed, peak, size)]
    n = 10007 if workload == 'batch' else 200
    startup, rss = verify(adapter, root, workload, 'base', mode, 1)
    rows.append(('startup-' + mode, startup, rss, size))
    verify(adapter, root, workload, 'base', mode, n)
    if workload == 'batch':
        batch, rss = verify(adapter, root, workload, 'base', mode, BATCH, True)
        rows.append(('batch-' + mode, batch, rss, size))
    if mode == 'dev':
        # Restore and verify the original caller before changing the API.
        # Otherwise the public edit also measures reverting the private edit.
        for case in ('unchanged', 'private', 'restore', 'public'):
            edit = case if case in ('private', 'public') else 'base'
            if case != 'unchanged':
                adapter.write(root, workload, edit)
            elapsed, peak, _ = timed(root, command)
            verify(adapter, root, workload, edit, mode, n)
            if case != 'restore':
                rows.append((case, elapsed, peak, ''))
    return rows


def watch(adapter, root, workload):
    rows = []
    adapter.write(root, workload, 'base')
    with resident('flint', root, 'watch', '--stdio') as proc:
        for edit in ('base', 'private', 'base', 'public'):
            start = time.perf_counter_ns()
            adapter.write(root, workload, edit)
            elapsed, report = request(proc, b'', start)
            if not report['ok']:
                raise RuntimeError(report)
            verify(adapter, root, workload, edit, 'dev', 10007)
            if edit != 'base':
                rows.append(('watch-' + edit, elapsed, '', ''))
    return rows


def filesystem_watch(adapter, root, workload, marker):
    # Dune and Roc acknowledge builds on their console. Wait for success,
    # not the first filesystem event: a public edit spans multiple files.
    adapter.write(root, workload, 'base')
    if hasattr(adapter, 'prepare'):
        adapter.prepare(root)
    rows = []
    with subprocess.Popen([*adapter.build(root, 'dev'), '--watch'], cwd=root,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True) as proc:
        try:
            for edit in ('base', 'private', 'base', 'public'):
                start = time.perf_counter_ns()
                adapter.write(root, workload, edit)
                log = b''
                while marker not in log:
                    if not select([proc.stdout], [], [], 30)[0]:
                        raise TimeoutError(log[-1000:])
                    chunk = os.read(proc.stdout.fileno(), 4096)
                    if not chunk:
                        raise RuntimeError(log[-1000:])
                    log += chunk
                elapsed = time.perf_counter_ns() - start
                verify(adapter, root, workload, edit, 'dev', 10007)
                if edit != 'base':
                    rows.append(('watch-' + edit, elapsed, '', ''))
        finally:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGTERM)
    return rows


def summarize(path):
    groups = {}
    with path.open() as stream:
        for row in csv.DictReader(stream):
            key = tuple(row[k] for k in ('workload', 'case', 'language'))
            groups.setdefault(key, []).append(row)
    print('workload,case,language,count,median_ms,p95_ms,peak_KiB,median_app_bytes,Mitems_per_s')
    for key, rows in sorted(groups.items()):
        ms = sorted(int(row['ns']) / 1e6 for row in rows)
        rss = max((int(row['peak_KiB']) for row in rows if row['peak_KiB']), default='')
        sizes = [int(row['app_bytes']) for row in rows if row['app_bytes']]
        rate = round(BATCH / median(ms) / 1000, 3) if key[1].startswith('batch-') else ''
        print(*key, len(ms), round(median(ms), 3), round(ms[math.ceil(.95 * len(ms)) - 1], 3),
              rss, median(sizes) if sizes else '', rate, sep=',')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--languages', nargs='+', choices=LANGUAGES, default=LANGUAGES)
    parser.add_argument('--samples', type=int, default=5)
    parser.add_argument('--output', type=Path, default=Path('seven.csv'))
    parser.add_argument('--summary', type=Path)
    args = parser.parse_args()
    if args.summary:
        return summarize(args.summary)
    if args.samples < 1:
        parser.error('samples must be positive')
    base = Path(__file__).resolve().parents[1]
    compiler = base / ('zig-out/bin/flint' if (base / 'build.zig').exists() else 'flint')
    os.environ['PATH'] = f'{compiler.parent}:{os.environ["PATH"]}'
    report_environment(compiler)
    adapters = {name: import_module('compare.' + name) for name in args.languages}
    for name, adapter in adapters.items():
        print(name, adapter.NOTES)
    order = list(itertools.product(adapters, WORKLOADS, ('dev', 'opt', 'check')))
    markers = {'ocaml': b'Success, waiting for filesystem changes', 'roc': b'while successfully building:'}
    for name in adapters:
        if name in markers or name == 'flint':
            order.extend((name, w, 'watch') for w in WORKLOADS)
    rng = random.Random(13)
    with args.output.open('w') as stream:
        writer = csv.writer(stream, lineterminator='\n')
        writer.writerow(('round', 'language', 'workload', 'case', 'ns', 'peak_KiB', 'app_bytes'))
        for index in range(args.samples + 1):
            rng.shuffle(order)
            for name, workload, mode in order:
                print(index, name, workload, mode, flush=True)
                with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ):
                    # Blood normally shares compiled objects across checkouts.
                    # Isolate those, keeping the installed std-store available.
                    os.environ['BLOOD_CACHE_DIR'] = str(Path(tmp) / 'cache')
                    root = Path(tmp) / 'project'
                    root.mkdir()
                    adapter = adapters[name]
                    if mode != 'watch':
                        rows = measure(adapter, root, workload, mode)
                    elif name == 'flint':
                        rows = watch(adapter, root, workload)
                    else:
                        rows = filesystem_watch(adapter, root, workload, markers[name])
                    if index:
                        writer.writerows((index, name, workload, *row) for row in rows)
                        stream.flush()
    summarize(args.output)


if __name__ == '__main__':
    main()
