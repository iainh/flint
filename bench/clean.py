"""DESIGN §13 clean builds: python3 bench/clean.py path/to/flint [--compare | --tiles]"""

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


EXAMPLES = Path(__file__).resolve().parents[1] / 'examples'
RECEIPT = EXAMPLES / 'receipt'
CASES = {
    # stdin, stdout, aspirational median build time in ms (DESIGN §7)
    'hello': (b'', b'Hello, world!\n', 10),
    'chain': (b'', b'31125\n', 20),
    'receipt': (b'200\n', b'tax=26 total=226\n', None),
    'directory': (b'7\n', b'Ada\n', None),
    'sales': (b'', b'rows=3 net=101 tax=14\n', None),
    'tiles': (b'', b'', None),
}


def prepare(project, name):
    if name not in ('hello', 'chain'):
        shutil.copy(EXAMPLES / name / 'flint.toml', project)
        shutil.copytree(EXAMPLES / name / 'src', project / 'src')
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


def measure(compiler, project, name, mode):
    stdin, expected, _ = CASES[name]
    exe = project / 'build' / name
    # A direct wait4 from Python includes the driver's pre-exec RSS on Linux.
    # GNU time forks from a small process instead. Include its startup in wall
    # time and report the largest process, not the sum of concurrent peaks.
    options = ['--release'] if mode == 'release' else []
    start = perf_counter_ns()
    build = subprocess.run(['/usr/bin/time', '-f', 'peak_KiB=%M', compiler, 'build', '--timings', *options],
                           cwd=project, capture_output=True, text=True, timeout=30)
    build_ns = perf_counter_ns() - start
    if build.returncode:
        raise RuntimeError(f'{name}: build exited {build.returncode}: {build.stderr}')
    fields = dict(line.split('=', 1) for line in build.stderr.splitlines() if '=' in line)

    # Include process startup and cleanup, but keep both outside build time.
    start = perf_counter_ns()
    if name == 'tiles':
        # Run under xvfb-run. Measure an entire window lifetime, including
        # the external driver's wait for visibility, not per-frame latency.
        with subprocess.Popen([exe], cwd=project, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as app:
            try:
                subprocess.run(['xdotool', 'search', '--sync', '--onlyvisible', '--all', '--pid', str(app.pid),
                                '--name', 'Tile editor', 'windowfocus'], check=True, timeout=10)
                # Use focused keyboard input. A targeted key-up would race
                # window destruction if Escape closed it on key-down.
                subprocess.run(['xdotool', 'key', 'Escape'], check=True, timeout=10)
                stdout, stderr = app.communicate(timeout=10)
                run = subprocess.CompletedProcess(app.args, app.returncode, stdout, stderr)
            finally:
                if app.poll() is None:
                    app.kill()
    else:
        run = subprocess.run([exe], cwd=project, input=stdin, capture_output=True, timeout=30)
    run_ns = perf_counter_ns() - start
    if run.returncode or run.stdout != expected or run.stderr:
        raise RuntimeError(f'{name}: expected {expected!r} and status 0, got {run}')
    return {
        'build_ms': build_ns / 1e6,
        'link_ms': int(fields['link_ns']) / 1e6,
        'run_ms': run_ns / 1e6,
        'peak_KiB': int(fields['peak_KiB']),
        'generated': len(fields['generated'].split(',')) if fields['generated'] else 0,
        'exe_bytes': exe.stat().st_size,
    }


def main(compiler, suite):
    print(platform.node(), platform.platform(), len(os.sched_getaffinity(0)), 'available CPUs')
    print(next(line for line in Path('/proc/cpuinfo').read_text().splitlines() if line.startswith('model name')))
    print('Flint:', compiler, 'sha256:', hashlib.sha256(compiler.read_bytes()).hexdigest())
    for tool in ('zig', 'cc', 'ld', 'clang'):
        if shutil.which(tool):
            flag = 'version' if tool == 'zig' else '--version'
            print(tool, subprocess.check_output([tool, flag], text=True).splitlines()[0])
    print('Fresh processes, empty projects before source copy, warm filesystem, full links.')
    print('5 warm-ups + 50 measured builds per case, shuffled each round (seed 13).')
    rng = random.Random(13)
    names = {None: ('hello', 'chain', 'receipt'), '--compare': ('receipt', 'directory', 'sales'), '--tiles': ('tiles',)}[suite]
    modes = ('development', 'release') if suite else ('development',)
    samples = {(name, mode): [] for name in names for mode in modes}
    order = list(samples)
    for i in range(55):
        rng.shuffle(order)
        for name, mode in order:
            with tempfile.TemporaryDirectory() as tmp:
                project = Path(tmp)
                prepare(project, name)
                sample = measure(compiler, project, name, mode)
                if i >= 5:
                    samples[name, mode].append(sample)

    # Nearest-rank p95: the 48th smallest of 50 observations.
    for (name, mode), rows in samples.items():
        print(f'{name} ({mode})')
        print(f'{"metric":12} {"median":>12} {"p95":>12}')
        for metric in rows[0]:
            values = sorted(row[metric] for row in rows)
            mid = median(values)
            p95 = values[math.ceil(len(values) * 0.95) - 1]
            print(f'{metric:12} {mid:12.3f} {p95:12.3f}')
            target = CASES[name][2]
            if metric == 'build_ms' and target:
                print(f'  Median target < {target} ms: {"met" if mid < target else "missed"}')


if __name__ == '__main__':
    if len(sys.argv) < 2 or sys.argv[2:] not in ([], ['--compare'], ['--tiles']):
        sys.exit(__doc__)
    main(Path(sys.argv[1]).resolve(), sys.argv[2] if len(sys.argv) > 2 else None)
