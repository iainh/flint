"""DESIGN §13 receipt builds and diagnostics: python3 bench/incremental.py path/to/flint"""

from contextlib import contextmanager
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import random
from select import select
import shutil
import signal
from statistics import median
import subprocess
import sys
import tempfile
from time import perf_counter_ns

from clean import prepare, RECEIPT


PRICING = 'src/pricing.fl'
SOURCE = (RECEIPT / PRICING).read_text()
TAX = ['fl_pricing_calculate_tax']
ALL = sorted(TAX + ['fl_main', 'fl_main_receipt', 'fl_main_invalid_input'])


def cli(compiler, project):
    # Match clean.py: GNU time avoids counting Python's pre-exec RSS. Include
    # the wrapper, compiler startup, publication and exit in CLI wall time.
    start = perf_counter_ns()
    build = subprocess.run(['/usr/bin/time', '-f', 'peak_KiB=%M', compiler, 'build', '--timings'],
                           cwd=project, capture_output=True, text=True, timeout=30)
    elapsed = perf_counter_ns() - start
    if build.returncode:
        raise RuntimeError(build.stderr)
    fields = dict(line.split('=', 1) for line in build.stderr.splitlines() if '=' in line)
    for key in ('checked', 'generated'):
        fields[key] = fields[key].split(',') if fields[key] else []
    return elapsed, fields


@contextmanager
def resident(compiler, project, *args):
    # One peak for the whole session (including warm-ups and linker children),
    # not a distribution of repeated readings of the same high-water mark.
    peak = project / 'peak_KiB'
    with subprocess.Popen(['/usr/bin/time', '-o', peak, '-f', '%M', compiler, *args],
                          cwd=project, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          start_new_session=True) as proc:
        try:
            yield proc
            proc.stdin.close()
            if proc.wait(timeout=30):
                raise RuntimeError(f'{args}: exited {proc.returncode}')
        finally:
            # A wedged compiler would also stall GNU time's implicit wait.
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGKILL)
    print(args[0], 'session peak KiB:', int(peak.read_text()))


def request(proc, message, start):
    proc.stdin.write(message + b'\n')
    proc.stdin.flush()
    if not select([proc.stdout], [], [], 30)[0]:
        raise TimeoutError(proc.args)
    reply = proc.stdout.readline()
    elapsed = perf_counter_ns() - start
    return elapsed, json.loads(reply)


def check_disk(checker):
    _, disk = request(checker, b'{}', perf_counter_ns())
    if not disk['ok'] or disk['diagnostic'] or disk['generated'] or disk['link_ns'] or disk['bytes_written']:
        raise RuntimeError(f'editor disk check failed: {disk}')


def measure(case, project, result, rate):
    elapsed, fields = result
    checked = sorted(fields['checked'])
    generated = sorted(fields['generated'])
    link = int(fields['link_ns'])
    written = int(fields['bytes_written'])
    row = dict(wall_ms=elapsed / 1e6, link_ms=link / 1e6, checked=len(checked),
               generated=len(generated), bytes_written=written)
    if case == 'editor':
        # A failed check may not produce a completed query record.
        diagnostic = 'pricing.fl:2:17: type mismatch: expected Int, got Bool'
        if (fields['ok'] or diagnostic not in fields['diagnostic'] or
                checked not in ([], TAX) or generated or link or written):
            raise RuntimeError(f'unexpected editor result: {fields}')
        return row

    expected = {'clean': ALL, 'warm': [], 'watch': TAX}[case]
    if (not fields.get('ok', True) or checked != expected or generated != expected or
            link < 0 or written < 0 or (case != 'warm' and not (link and written))):
        raise RuntimeError(f'unexpected {case} work: {fields}')
    if 'peak_KiB' in fields:
        row['peak_KiB'] = int(fields['peak_KiB'])

    # ROADMAP 0.2: run the published file directly, never rebuild via flint run.
    exe = project / 'build/receipt'
    row['exe_bytes'] = exe.stat().st_size
    start = perf_counter_ns()
    run = subprocess.run([exe], cwd=project, input=b'200\n', capture_output=True, timeout=30)
    row['run_ms'] = (perf_counter_ns() - start) / 1e6
    output = f'tax={2 * rate} total={200 + 2 * rate}\n'.encode()
    if run.returncode or run.stdout != output:
        raise RuntimeError(f'{case}: expected {output!r} and status 0, got {run}')
    return row


def benchmark(compiler, root):
    warm, watch, editor = (root / name for name in ('warm', 'watch', 'editor'))
    for project in (warm, watch, editor):
        project.mkdir()
        prepare(project, 'receipt')
    measure('clean', warm, cli(compiler, warm), 13)
    if not (warm / 'build/.flint-cache').exists():
        raise RuntimeError('no disk cache after seed build')

    samples = {case: [] for case in ('clean', 'warm', 'watch', 'editor')}
    order = list(samples)
    rng = random.Random(13)
    with resident(compiler, watch, 'watch', '--stdio') as builder, resident(compiler, editor, 'editor') as checker:
        measure('clean', watch, request(builder, b'', perf_counter_ns()), 13)
        check_disk(checker)
        for i in range(55):
            rng.shuffle(order)
            # DESIGN §13: start with 13 -> 15. Never time a reversion that can
            # recover an old fragment. Keep the literal width constant.
            rate = 15 + i
            source = SOURCE.replace('13', str(rate))
            for case in order:
                if case == 'clean':
                    with tempfile.TemporaryDirectory() as tmp:
                        project = Path(tmp)
                        prepare(project, 'receipt')
                        row = measure(case, project, cli(compiler, project), 13)
                elif case == 'warm':
                    row = measure(case, warm, cli(compiler, warm), 13)
                elif case == 'watch':
                    start = perf_counter_ns()
                    (watch / PRICING).write_text(source)
                    row = measure(case, watch, request(builder, b'', start), rate)
                else:
                    # Time delivery of the prepared overlay through receipt of
                    # the diagnostic. Restore disk state outside the timer.
                    overlay = {'path': PRICING, 'text': source.replace('/ 100', '/ False')}
                    message = json.dumps(overlay).encode()
                    row = measure(case, editor, request(checker, message, perf_counter_ns()), rate)
                    check_disk(checker)
                if i >= 5:
                    samples[case].append(row)
    return samples


def main(compiler):
    print(platform.node(), platform.platform(), len(os.sched_getaffinity(0)), 'available CPUs')
    print(next(line for line in Path('/proc/cpuinfo').read_text().splitlines() if line.startswith('model name')))
    print('Flint:', compiler, 'sha256:', hashlib.sha256(compiler.read_bytes()).hexdigest())
    for tool in ('zig', 'cc', 'ld'):
        if shutil.which(tool):
            flag = 'version' if tool == 'zig' else '--version'
            print(tool, subprocess.check_output([tool, flag], text=True).splitlines()[0])
    print('Receipt, warm filesystem. Fresh CLI: empty project cache vs unchanged disk restart.')
    print('Resident watch: save through publication. Editor: unsaved type error through diagnostic.')
    print('5 warm-ups + 50 samples per case, shuffled each round (seed 13).')
    with tempfile.TemporaryDirectory() as tmp:
        samples = benchmark(compiler, Path(tmp))
    for case, rows in samples.items():
        print(f'{case:14} {"median":>12} {"p95":>12}')
        for metric in rows[0]:
            values = sorted(row[metric] for row in rows)
            # Nearest-rank p95, as in clean.py.
            print(f'{metric:14} {median(values):12.3f} {values[math.ceil(len(values) * 0.95) - 1]:12.3f}')
            if case == 'watch' and metric == 'wall_ms':
                print(f'  Median target < 10 ms: {"met" if median(values) < 10 else "missed"}')


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve())
