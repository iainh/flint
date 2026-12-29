"""python3 bench/clock.py path/to/flint [--samples 10]"""

import argparse
import json
import math
from pathlib import Path
import random
import shutil
from statistics import median
import subprocess
import tempfile
from time import perf_counter_ns

from clean import EXAMPLES
from environment import report_environment
from incremental import check_disk, request, resident


API = 'src/api.fl'
EXPECTED = b'hours=9,17,17 destroyed=3\n'


def prepare(project):
    # Never copy a local build, disk cache or extra source into a clean sample.
    (project / 'src').mkdir(parents=True)
    for name in ('flint.toml', API, 'Makefile', 'host.c', 'clock_sqlite.h'):
        shutil.copy(EXAMPLES / 'clock' / name, project / name)


def cli(compiler, project):
    # As in incremental.py, include GNU time startup and compiler exit. %M
    # reports peak RSS in KiB without Python's pre-exec high-water mark.
    start = perf_counter_ns()
    build = subprocess.run(['/usr/bin/time', '-f', 'peak_KiB=%M', compiler,
                            'build', '--lib', '--header', '--timings'],
                           cwd=project, capture_output=True, text=True, timeout=30)
    elapsed = perf_counter_ns() - start
    if build.returncode:
        raise RuntimeError(build.stderr)
    # src/main.zig emits comma-separated symbols on stderr, JSON arrays in serve.
    fields = dict(line.split('=', 1) for line in build.stderr.splitlines() if '=' in line)
    for key in ('checked', 'generated'):
        fields[key] = fields[key].split(',') if fields[key] else []
    return elapsed, fields


def timed(project, args, expected):
    start = perf_counter_ns()
    run = subprocess.run(args, cwd=project, capture_output=True, timeout=30)
    elapsed = perf_counter_ns() - start
    if run.returncode or run.stdout != expected:
        raise RuntimeError(f'expected {expected!r} and status 0, got {run}')
    return elapsed / 1e6


def measure(case, project, result):
    elapsed, fields = result
    # src/exports.zig: link_ns covers the library tools, not the host link.
    row = dict(wall_ms=elapsed / 1e6, link_ms=int(fields['link_ns']) / 1e6,
               parsed=int(fields['parsed']), checked=len(fields['checked']),
               generated=len(fields['generated']), bytes_written=int(fields['bytes_written']))
    if case == 'editor':
        if (fields['ok'] or 'type mismatch: expected Int, got Bool' not in fields['diagnostic']
                or row['generated'] or row['link_ms'] or row['bytes_written']):
            raise RuntimeError(f'unexpected diagnostic or publication: {fields}')
        return row

    if not fields.get('ok', True) or not row['bytes_written'] or not row['link_ms']:
        raise RuntimeError(f'expected library publication: {fields}')
    if 'peak_KiB' in fields:
        row['peak_KiB'] = int(fields['peak_KiB'])
    row['archive_bytes'] = (project / 'build/libclock.a').stat().st_size
    row['shared_bytes'] = (project / 'build/libclock.so').stat().st_size
    row['header_bytes'] = (project / 'build/clock.h').stat().st_size

    # ROADMAP 0.9: time the actual make run, then the same executable alone
    # through close and exit. Silent Make suppresses recipe echoes only.
    host = project / 'build/host'
    previous = host.stat().st_mtime_ns if host.exists() else None
    row['make_run_ms'] = timed(project, ['make', '-s', 'run'], EXPECTED)
    published = host.stat()
    if published.st_mtime_ns == previous:
        raise RuntimeError('make run reused the previous host after library publication')
    row['exe_bytes'] = published.st_size
    row['run_ms'] = timed(project, ['./build/host'], EXPECTED)

    # GNU Make manual, “Instead of Executing Recipes”: -W treats just the
    # archive as new. This isolates host publication and tests its dependency
    # even when Flint also replaced the header. Measure idle Make separately
    # rather than subtracting independent timings from make run.
    row['make_host_ms'] = timed(project, ['make', '-s', '-W', 'build/libclock.a', 'build/host'], b'')
    rebuilt = host.stat().st_mtime_ns
    if rebuilt == published.st_mtime_ns:
        raise RuntimeError('build/host does not depend on build/libclock.a')
    row['make_idle_ms'] = timed(project, ['make', '-s', 'build/host'], b'')
    if host.stat().st_mtime_ns != rebuilt:
        raise RuntimeError('make rebuilt an up-to-date host')
    return row


def benchmark(compiler, root, count):
    # ROADMAP measurement gate: isolate caches and shuffle as in lookup.py.
    # resident() prints one peak per session including seeds and warm-up.
    warm, watch, editor = (root / name for name in ('warm', 'watch', 'editor'))
    for project in (warm, watch, editor):
        prepare(project)
    measure('clean', warm, cli(compiler, warm))
    if not (warm / 'build/.flint-cache').exists():
        raise RuntimeError('no disk cache after seed build')

    source = (watch / API).read_text()
    samples = {case: [] for case in ('clean', 'warm', 'watch', 'editor')}
    order = list(samples)
    rng = random.Random(13)
    with resident(compiler, watch, 'watch', '--stdio', '--lib', '--header') as builder, \
            resident(compiler, editor, 'editor', '--lib') as checker:
        measure('clean', watch, request(builder, b'', perf_counter_ns()))
        check_disk(checker)
        for i in range(count + 1):
            rng.shuffle(order)
            edit = source + ('\n' if i % 2 == 0 else '\n\n')
            for case in order:
                if case == 'clean':
                    with tempfile.TemporaryDirectory(dir=root) as tmp:
                        project = Path(tmp)
                        prepare(project)
                        row = measure(case, project, cli(compiler, project))
                elif case == 'warm':
                    row = measure(case, warm, cli(compiler, warm))
                elif case == 'watch':
                    start = perf_counter_ns()
                    (watch / API).write_text(edit)
                    row = measure(case, watch, request(builder, b'', start))
                else:
                    overlay = {'path': API, 'text': edit + 'fn bench_error() -> Int { False }\n'}
                    message = json.dumps(overlay).encode()
                    row = measure(case, editor, request(checker, message, perf_counter_ns()))
                    check_disk(checker)
                if i:
                    samples[case].append(row)
    return samples


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('compiler', type=Path)
    parser.add_argument('--samples', type=int, default=10)
    args = parser.parse_args()
    if args.samples < 1:
        parser.error('--samples must be positive')
    compiler = args.compiler.resolve()
    report_environment(compiler)
    print(subprocess.check_output(['make', '--version'], text=True).splitlines()[0])
    print('SQLite:', subprocess.check_output(['pkg-config', '--modversion', 'sqlite3'], text=True).strip())
    print('examples/clock, dev library + header, warm filesystem. Empty cache vs unchanged disk restart.')
    print('Watch: trailing newline save through publication. Editor: unsaved type error through diagnostic.')
    print('Peak compiler RSS in KiB (GNU time). Make: run including rebuild, host rebuild alone, idle host target.')
    print('run_ms: build/host directly through exit, including cleanup.')
    print(f'1 warm-up + {args.samples} samples per case, shuffled each round (seed 13).')
    with tempfile.TemporaryDirectory() as tmp:
        samples = benchmark(compiler, Path(tmp), args.samples)
    for case, rows in samples.items():
        print(f'{case:14} {"median":>12} {"p95":>12}')
        for metric in rows[0]:
            values = sorted(row[metric] for row in rows)
            # Nearest-rank p95, as in clean.py.
            print(f'{metric:14} {median(values):12.3f} {values[math.ceil(len(values) * 0.95) - 1]:12.3f}')
