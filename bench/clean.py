"""DESIGN §13 clean development builds: python3 bench/clean.py path/to/flint"""

import hashlib
import math
import os
from pathlib import Path
import platform
import random
import shutil
from statistics import median
import subprocess
import sys
import tempfile
from time import perf_counter_ns


RECEIPT = Path(__file__).resolve().parents[1] / 'examples/receipt'
CASES = {
    # stdin, stdout, aspirational median build time in ms (DESIGN §7)
    'hello': (b'', b'Hello, world!\n', 10),
    'chain': (b'', b'31125\n', 20),
    'receipt': (b'200\n', b'tax=26 total=226\n', None),
}


def prepare(project, name):
    if name == 'receipt':
        shutil.copy(RECEIPT / 'flint.toml', project)
        shutil.copytree(RECEIPT / 'src', project / 'src')
        return

    (project / 'flint.toml').write_text(f'name = "{name}"\nversion = "0.1.0"\n')
    lines = ['import flint/io']
    output = 'io.println("Hello, world!")'
    if name == 'chain':
        # One import + 249 four-line functions + three lines for main.
        for i in range(1, 250):
            value = 'x' if i == 1 else f'f{i - 1}(x)'
            lines.extend([f'fn f{i}(x: Int) -> Int {{', f'  let y = {value}', f'  y + {i}', '}'])
        output = 'io.println_int(f249(0))'
    lines.extend(['pub fn main() -> Nil {', f'  {output}', '}'])
    (project / 'src').mkdir()
    (project / 'src/main.fl').write_text('\n'.join(lines) + '\n')


def measure(compiler, project, name):
    stdin, expected, _ = CASES[name]
    exe = project / 'build' / name
    # wait4(2) gives per-build peak RSS on Linux (largest process, not
    # simultaneous total). A file avoids filling a pipe while we wait.
    with tempfile.TemporaryFile() as log:
        start = perf_counter_ns()
        with subprocess.Popen([compiler, 'build', '--timings'], cwd=project, stderr=log) as p:
            _, status, usage = os.wait4(p.pid, 0)
            build_ns = perf_counter_ns() - start
            p.returncode = os.waitstatus_to_exitcode(status)
        log.seek(0)
        timings = log.read().decode()
        if p.returncode:
            raise RuntimeError(f'{name}: build exited {p.returncode}: {timings}')
        fields = dict(line.split('=', 1) for line in timings.splitlines() if '=' in line)

    # Include process startup and cleanup, but keep both outside build time.
    start = perf_counter_ns()
    run = subprocess.run([exe], cwd=project, input=stdin, capture_output=True, timeout=30)
    run_ns = perf_counter_ns() - start
    if run.returncode or run.stdout != expected:
        raise RuntimeError(f'{name}: expected {expected!r} and status 0, got {run}')
    return {
        'build_ms': build_ns / 1e6,
        'link_ms': int(fields['link_ns']) / 1e6,
        'run_ms': run_ns / 1e6,
        'peak_KiB': usage.ru_maxrss,
        'functions': int(fields['functions']),
        'exe_bytes': exe.stat().st_size,
    }


def main(compiler):
    print(platform.node(), platform.platform(), len(os.sched_getaffinity(0)), 'available CPUs')
    print(next(line for line in Path('/proc/cpuinfo').read_text().splitlines() if line.startswith('model name')))
    print('Flint:', compiler, 'sha256:', hashlib.sha256(compiler.read_bytes()).hexdigest())
    for tool in ('zig', 'cc', 'ld'):
        if shutil.which(tool):
            flag = 'version' if tool == 'zig' else '--version'
            print(tool, subprocess.check_output([tool, flag], text=True).splitlines()[0])
    print('Fresh processes, empty projects before source copy, warm filesystem, full links.')
    print('5 warm-ups + 50 measured builds per case, shuffled each round (seed 13).')
    rng = random.Random(13)
    samples = {name: [] for name in CASES}
    order = list(CASES)
    for i in range(55):
        rng.shuffle(order)
        for name in order:
            with tempfile.TemporaryDirectory() as tmp:
                project = Path(tmp)
                prepare(project, name)
                sample = measure(compiler, project, name)
                if i >= 5:
                    samples[name].append(sample)

    # Nearest-rank p95: the 48th smallest of 50 observations.
    for name, rows in samples.items():
        print(f'{name:12} {"median":>12} {"p95":>12}')
        for metric in rows[0]:
            values = sorted(row[metric] for row in rows)
            mid = median(values)
            p95 = values[math.ceil(len(values) * 0.95) - 1]
            print(f'{metric:12} {mid:12.3f} {p95:12.3f}')
            target = CASES[name][2]
            if metric == 'build_ms' and target:
                print(f'  Median target < {target} ms: {"met" if mid < target else "missed"}')


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve())
