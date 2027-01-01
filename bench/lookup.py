"""python3 bench/lookup.py path/to/flint [--samples 10]"""

import argparse
import json
import math
import os
from pathlib import Path
import random
from statistics import median
import subprocess
import tempfile
from time import perf_counter_ns

from clean import prepare
from environment import report_environment
from incremental import check_disk, cli, request, resident


MAIN = 'src/main.fl'
EXPECTED = b'ok=9 cancelled=1 live_statements=0\n'


def measure(case, project, result):
    # src/main.zig: --timings prints strings; watch and editor return JSON.
    elapsed, fields = result
    row = dict(wall_ms=elapsed / 1e6, link_ms=int(fields['link_ns']) / 1e6,
               parsed=int(fields['parsed']), checked=len(fields['checked']),
               generated=len(fields['generated']), bytes_written=int(fields['bytes_written']))
    if case == 'editor':
        if (fields['ok'] or "return value of 'bench_error': expected Int, got Bool" not in fields['diagnostic']
                or row['generated'] or row['link_ms'] or row['bytes_written']):
            raise RuntimeError(f'unexpected diagnostic or publication: {fields}')
        return row

    if not fields.get('ok', True):
        raise RuntimeError(fields['diagnostic'])
    if 'peak_KiB' in fields:
        row['peak_KiB'] = int(fields['peak_KiB'])
    # ROADMAP 0.8: time the published executable through exit, including cleanup.
    exe = project / 'build/lookup'
    row['exe_bytes'] = exe.stat().st_size
    env = dict(os.environ, FLINT_WORKERS='1')
    start = perf_counter_ns()
    run = subprocess.run([exe, '--self-test'], cwd=project, env=env, capture_output=True, timeout=30)
    row['run_ms'] = (perf_counter_ns() - start) / 1e6
    if run.returncode or run.stdout != EXPECTED:
        raise RuntimeError(f'{case}: expected {EXPECTED!r} and status 0, got {run}')
    return row


def benchmark(compiler, root, count):
    warm, watch, editor = (root / name for name in ('warm', 'watch', 'editor'))
    for project in (warm, watch, editor):
        project.mkdir()
        prepare(project, 'lookup')
    cli(compiler, warm)
    if not (warm / 'build/.flint-cache').exists():
        raise RuntimeError('no disk cache after seed build')

    # ROADMAP, What measurements can change: isolate caches as in incremental.py.
    # GNU time reports one high-water mark per resident session, including seeds.
    source = (watch / MAIN).read_text()
    samples = {case: [] for case in ('clean', 'warm', 'watch', 'editor')}
    order = list(samples)
    rng = random.Random(13)
    with resident(compiler, watch, 'watch', '--stdio') as builder, resident(compiler, editor, 'editor') as checker:
        measure('clean', watch, request(builder, b'', perf_counter_ns()))
        check_disk(checker)
        for i in range(count + 1):
            rng.shuffle(order)
            edit = source + ('\n' if i % 2 == 0 else '\n\n')
            for case in order:
                if case == 'clean':
                    with tempfile.TemporaryDirectory(dir=root) as tmp:
                        project = Path(tmp)
                        prepare(project, 'lookup')
                        row = measure(case, project, cli(compiler, project))
                elif case == 'warm':
                    row = measure(case, warm, cli(compiler, warm))
                elif case == 'watch':
                    start = perf_counter_ns()
                    (watch / MAIN).write_text(edit)
                    row = measure(case, watch, request(builder, b'', start))
                else:
                    overlay = {'path': MAIN, 'text': edit + 'fn bench_error() -> Int { False }\n'}
                    message = json.dumps(overlay).encode()
                    row = measure(case, editor, request(checker, message, perf_counter_ns()))
                    check_disk(checker)
                if i:
                    samples[case].append(row)
    return samples


def cancellation(compiler, project, count):
    # Collect internal counters separately so printing them doesn't affect
    # the end-to-end timings or change the example's output contract.
    project.mkdir()
    prepare(project, 'lookup')
    main = project / MAIN
    main.write_text(main.read_text().replace('retries, _', 'retries, elapsed').replace(
        'True -> check(replies, 0, 0, live)', '''True -> {
          io.println(int.to_string(retries))
          io.println(int.to_string(elapsed))
          check(replies, 0, 0, live)
        }'''))
    cli(compiler, project)
    rows = []
    for i in range(count + 1):
        out = subprocess.check_output([project / 'build/lookup', '--self-test'], cwd=project,
                                      env=dict(os.environ, FLINT_WORKERS='1'), timeout=30)
        retries, elapsed, summary = out.split(b'\n', 2)
        if summary != EXPECTED or int(retries) < 1 or int(elapsed) < 1:
            raise RuntimeError(out)
        if i:
            rows.append(dict(full_retries=int(retries), cancel_ms=int(elapsed) / 1e6))
    return rows


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('compiler', type=Path)
    parser.add_argument('--samples', type=int, default=10)
    args = parser.parse_args()
    if args.samples < 1:
        parser.error('--samples must be positive')
    compiler = args.compiler.resolve()
    report_environment(compiler)
    print('examples/lookup, dev, warm filesystem. Fresh CLI: empty project cache vs unchanged disk restart.')
    print('Watch: trailing newline save through build reply. Editor: unsaved type error through diagnostic.')
    print('Run: build/lookup --self-test through exit, FLINT_WORKERS=1. Peak RSS in KiB (GNU time).')
    print(f'1 warm-up + {args.samples} samples per case, shuffled each round (seed 13).')
    with tempfile.TemporaryDirectory() as tmp:
        samples = benchmark(compiler, Path(tmp), args.samples)
        samples['cancellation'] = cancellation(compiler, Path(tmp) / 'counters', args.samples)
    for case, rows in samples.items():
        print(f'{case:14} {"median":>12} {"p95":>12}')
        for metric in rows[0]:
            values = sorted(row[metric] for row in rows)
            # Nearest-rank p95, as in clean.py.
            print(f'{metric:14} {median(values):12.3f} {values[math.ceil(len(values) * 0.95) - 1]:12.3f}')
