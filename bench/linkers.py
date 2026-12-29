"""python3 bench/linkers.py path/to/flint [--samples 50]"""

import argparse
import math
import os
from pathlib import Path
import random
import shlex
import shutil
from statistics import median
import subprocess
import tempfile
from time import perf_counter_ns

import clean
import clock
from environment import report_environment
from incremental import PRICING, SOURCE


def drivers(root):
    cc = shutil.which('cc')
    if not cc:
        raise RuntimeError('cc is required')
    for linker in ('bfd', 'lld', 'mold'):
        directory = root / linker
        directory.mkdir()
        wrapper = directory / 'cc'
        wrapper.write_text(f'#!/bin/sh\nexec {shlex.quote(cc)} -fuse-ld={linker} "$@"\n')
        wrapper.chmod(0o755)
        env = dict(os.environ, PATH=f'{directory}:{os.environ["PATH"]}')
        probe = subprocess.run(['cc', '-Wl,--version'], env=env, cwd=directory,
                               capture_output=True, text=True, timeout=30)
        if probe.returncode:
            print(linker, 'unavailable:', probe.stderr.strip())
            continue
        print(linker, probe.stdout.splitlines()[0])
        yield linker, env


def build(compiler, project, env, case):
    args = [compiler, 'build', '--timings']
    if project.name == 'clock':
        args.extend(['--lib', '--header'])
    start = perf_counter_ns()
    result = subprocess.run(args, cwd=project, env=env, capture_output=True, text=True, timeout=30)
    elapsed = perf_counter_ns() - start
    if result.returncode:
        raise RuntimeError(f'{project}: {result.stderr}')
    fields = dict(line.split('=', 1) for line in result.stderr.splitlines() if '=' in line)
    link = int(fields['link_ns'])
    if not (link and int(fields['bytes_written'])) or (case == 'edit' and not fields['generated']):
        raise RuntimeError(f'expected a full link for {case}: {fields}')
    if case == 'unchanged' and (fields['checked'] or fields['generated']):
        raise RuntimeError(f'expected disk reuse: {fields}')
    # Flint times the external tools inside publication. Subtract per sample.
    return dict(check=int(fields['check_ns']) / 1e6, codegen=int(fields['codegen_ns']) / 1e6,
                link=link / 1e6, publish=(int(fields['publish_ns']) - link) / 1e6, wall=elapsed / 1e6)


def check_output(project, executable, expected, stdin=None):
    run = subprocess.run([executable], cwd=project, input=stdin, capture_output=True, timeout=30)
    if run.returncode or run.stdout != expected:
        raise RuntimeError(f'{project}: expected {expected!r}, got {run}')


def verify(project, value):
    if project.name == 'receipt':
        expected = f'tax={2 * value} total={200 + 2 * value}\n'.encode()
        check_output(project, './build/receipt', expected, b'200\n')
        return

    # clock.prepare leaves SQLite lifetime checks in C and hour checks here.
    first, second = 9 + value, 17 + value
    expected = f'hours={first},{second},{second} destroyed=3\n'.encode()
    for library in ('build/libclock.a', 'build/libclock.so'):
        subprocess.run(['cc', '-Ibuild', 'host.c', library, '-pthread', '-lsqlite3', '-o', 'build/host'],
                       cwd=project, check=True, timeout=30)
        check_output(project, './build/host', expected)


def benchmark(compiler, root, count):
    environments = dict(drivers(root))
    if not environments:
        raise RuntimeError('no supported linkers')
    api = (clean.EXAMPLES / 'clock' / clock.API).read_text()
    order = [(name, linker) for name in ('receipt', 'clock') for linker in environments]
    cases = ('edit', 'unchanged')
    samples = {(name, linker, case): [] for name, linker in order for case in cases}
    for name, linker in order:
        project = root / linker / name
        project.mkdir()
        if name == 'receipt':
            clean.prepare(project, name)
        else:
            clock.prepare(project)
        build(compiler, project, environments[linker], 'seed')
        verify(project, 13 if name == 'receipt' else 0)

    rng = random.Random(13)
    for i in range(count + 5):
        rng.shuffle(order)
        value = 15 + i
        for name, linker in order:
            project = root / linker / name
            if name == 'receipt':
                (project / PRICING).write_text(SOURCE.replace('13', str(value)))
            else:
                (project / clock.API).write_text(api.replace('-> n }', f'-> n + {value} }}'))
            for case in cases:
                row = build(compiler, project, environments[linker], case)
                verify(project, value)
                if i >= 5:
                    samples[name, linker, case].append(row)
    return samples


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('compiler', type=Path)
    parser.add_argument('--samples', type=int, default=50)
    args = parser.parse_args()
    if args.samples < 1:
        parser.error('--samples must be positive')
    compiler = args.compiler.resolve()
    report_environment(compiler)
    print('Warm disk cache, fresh dev CLI through exit. Clock includes both libraries and header.')
    print('Edit then unchanged restart. Source writes, host links and execution excluded.')
    print(f'5 warm-ups + {args.samples} samples per case, pairs shuffled each round (seed 13).')
    with tempfile.TemporaryDirectory() as tmp:
        samples = benchmark(compiler, Path(tmp), args.samples)
    print('Median / nearest-rank p95 (ms). Publish excludes link.')
    print(f'{"project linker case":26}', *(f'{key:>15}' for key in next(iter(samples.values()))[0]))
    for case, rows in samples.items():
        print(f'{" ".join(case):26}', end='')
        for key in rows[0]:
            values = sorted(row[key] for row in rows)
            print(f' {median(values):7.3f}/{values[math.ceil(len(values) * 0.95) - 1]:7.3f}', end='')
        print()
