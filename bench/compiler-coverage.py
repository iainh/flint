"""Compare two Zig bootstrap compilers: python3 bench/compiler-coverage.py BASE NEW"""

from pathlib import Path
import shutil
from statistics import median
import subprocess
import sys
import tempfile

from frontend import single_file
from seven import timed


def compare(project, compilers):
    for stage in ('core', 'owned'):
        before, after = [subprocess.check_output([exe, stage], cwd=project) for exe in compilers]
        if before != after:
            raise ValueError(f'{project.name}: {stage} changed')
    samples = {exe: [] for exe in compilers}
    for i in range(13):
        for exe in (compilers if i % 2 else reversed(compilers)):
            ns, kib, _ = timed(project, [exe, 'check'])
            if i:
                samples[exe].append((ns / 1e6, kib / 1024))
    for exe, runs in samples.items():
        ms, mib = zip(*runs)
        print(f'{project.name} {exe}: {median(ms):.2f} ms, {median(mib):.2f} MiB')


if __name__ == '__main__':
    base, new = (Path(arg).resolve() for arg in sys.argv[1:])
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        source = Path(__file__).resolve().parents[1] / 'compiler'
        shutil.copytree(source / 'src', root / 'compiler/src')
        shutil.copy(source / 'flint.toml', root / 'compiler')
        compare(root / 'compiler', (base, new))
        for n in (250, 500, 1000):
            arms = ''.join(f'Box({i}) -> {i}\n' for i in range(n))
            _, project = single_file(root, f'wide{n}',
                'type Box { Box(Int) }\npub fn main() -> Int { case Box(173) {\n'
                + arms + '_ -> -1 } }\n')
            compare(project, (base, new))
