"""Profile the serial Linux front end (Zig 0.17.1, Clang, GCC and GNU ld).

    zig build -Doptimize=fast
    (cd compiler && ../zig-out/bin/flint build --release)
    python3 bench/frontend_alloc.py compiler/build/program.o > allocations.csv

Only the object varies: runtime sources and input projects come from this checkout.
Allocator and driver rows each partition the total. Driver calls include nested
calls, but allocations belong to the outermost wrapped driver or 'other'.
GNU ld --wrap only redirects undefined references (sourceware.org/binutils/docs/ld/Options.html):
calls within one object and allocations internal to shared libc are invisible.
Requested bytes are cumulative, not live memory or RSS.
"""

import argparse
import csv
from pathlib import Path
import subprocess
import sys
import tempfile

from frontend import ROOT, dense, generate


ALLOCATORS = ('malloc', 'calloc', 'realloc')
DRIVERS = ('fl_literal', 'fl_make', 'fl_bytes_get', 'fl_bytes_get_or', 'fl_bytes_slice',
           'fl_bytes_decode', 'fl_copy', 'fl_drop', 'fl_str_eq', 'fl_bytes_get_or_borrow',
           'fl_bytes_slice_utf8_or_empty', 'fl_field_borrow', 'fl_str_eq_borrow')


def profile(binary, name, project):
    files = [p for p in (project / 'src').rglob('*.fl') if p.is_file()]
    info = name, len(files), sum(p.stat().st_size for p in files)
    result = subprocess.run([binary, '--serial'], cwd=project, capture_output=True, text=True, timeout=60)
    lines = result.stdout.splitlines()
    if not files or result.returncode or result.stderr or lines[:1] != [f'ok={len(files)}']:
        raise RuntimeError(f'{name}: exit {result.returncode}, stdout={result.stdout!r}, stderr={result.stderr!r}')

    counts = {}
    for key, calls, allocations, size in csv.reader(lines[1:]):
        counts[key] = int(calls), int(allocations), int(size)
    drivers = (*DRIVERS, 'other')
    if counts.keys() != {*ALLOCATORS, *drivers} or len(lines) != len(counts) + 1:
        raise ValueError(f'{name}: unexpected counters: {lines}')
    totals = tuple(sum(counts[k][i] for k in ALLOCATORS) for i in (1, 2))
    if not totals[0] or totals != tuple(sum(counts[k][i] for k in drivers) for i in (1, 2)):
        raise ValueError(f'{name}: invalid allocation totals: {counts}')
    yield *info, 'total', 'all', '', *totals
    for key in ALLOCATORS:
        yield *info, 'allocator', key, '', *counts[key][1:]
    for key in drivers:
        calls, allocations, size = counts[key]
        yield *info, 'driver', key, calls if key != 'other' else '', allocations, size


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('object', type=Path)
    args = parser.parse_args()
    if not args.object.is_file():
        parser.error('provide a release front-end program.o')
    with tempfile.TemporaryDirectory() as tmp:
        generated = Path(tmp).resolve()
        generate(generated)
        binary = generated / 'front'
        # build.zig: the object includes the parallel branch even in a serial run.
        # GNU ld --gc-sections (Options.html above) discards the unused get_or
        # wrapper when both the object and runtime predate that operation.
        command = ['gcc', '-std=c11', '-O3', '-pthread', '-Isrc', 'bench/frontend_alloc.c',
                   '-ffunction-sections', '-Wl,--gc-sections',
                   args.object.resolve(), 'src/runtime.c', 'src/bytes.c', 'src/string.c', 'src/fs_posix.c',
                   'src/bit_array.c', 'src/process_posix.c',
                   'src/path.c', 'src/pool.c', 'src/task_map.c', 'src/task_scope.c', 'src/actor.c', 'src/native_owner.c', 'src/channel.c',
                   'src/batch.c',
                   'src/reactor.c', 'src/timer_service.c', 'src/task_race.c', 'src/blocking_pool.c',
                   *(f'-Wl,--wrap={key}' for key in ('fl_entry', *ALLOCATORS, *DRIVERS)), '-o', binary]
        subprocess.run(command, cwd=ROOT, check=True)
        rows = []
        for name, project in [('receipt', ROOT / 'examples/receipt'), ('compiler', ROOT / 'compiler'),
                              ('generated', generated), dense(generated)]:
            rows.extend(profile(binary, name, project))
        writer = csv.writer(sys.stdout, lineterminator='\n')
        writer.writerow(('project', 'files', 'source_bytes', 'group', 'operation', 'driver_calls',
                         'allocations', 'requested_bytes'))
        writer.writerows(rows)


if __name__ == '__main__':
    main()
