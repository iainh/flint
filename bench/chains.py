"""Compare warm editor checks in both declaration orders, without linking."""

import json
from pathlib import Path
from statistics import median
import subprocess
import sys
import tempfile

from environment import report_environment


def measure(compiler, project, count, reverse):
    # The public leaf's effect bound has to reach the first caller. Moving
    # the leaf to the top used to save one whole-program scan per edge.
    lines = [f'fn f{i}(n: Int) -> Int {{ f{i+1}(n) }}' for i in range(count)]
    lines.append(f'pub fn f{count}(n: Int) -> Int {{ n }}')
    if reverse:
        lines.reverse()
    (project / 'src/main.fl').write_text('pub fn main() -> Int { f0(0) }\n' + '\n'.join(lines))
    run = subprocess.run([compiler, 'editor'], cwd=project, input='{}\n' * 6,
                         text=True, capture_output=True, check=True, timeout=120)
    reports = [json.loads(line) for line in run.stdout.splitlines()]
    if len(reports) != 6 or not all(r['ok'] for r in reports):
        raise RuntimeError(run.stdout[:500])
    warm = reports[1:]
    if any(r['parsed'] or r['checked'] for r in warm):
        raise RuntimeError('editor cache miss')
    return median(r['total_ns'] for r in warm) / 1e6


if __name__ == '__main__':
    compiler = Path(sys.argv[1]).resolve()
    report_environment(compiler)
    with tempfile.TemporaryDirectory() as tmp:
        project = Path(tmp)
        (project / 'src').mkdir()
        (project / 'flint.toml').write_text('name="chain"\n')
        print('edges caller_first_ms callee_first_ms')
        for count in (200, 400, 800):
            print(count, *(f'{measure(compiler, project, count, r):.3f}' for r in (False, True)))
