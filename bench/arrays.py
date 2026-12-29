"""python3 bench/arrays.py path/to/flint

DESIGN §§23–24: for n successful edits of an n-word flat buffer, keeping
the input for Error makes each edit copy n words. Passing the last reference
to set_or_keep instead permits n slot writes. A live snapshot still forces
a copy on the first edit. Time whole native processes, including startup,
initialization, checksum and cleanup, excluding compilation.
"""

from pathlib import Path
from statistics import median
import subprocess
import sys
import tempfile
from time import perf_counter_ns

from environment import report_environment


EDITS = {
    'fallback': 'case array.set(a, i, v) { Ok(b) -> b Error(_) -> a }',
    'set_or_keep': 'array.set_or_keep(a, i, v)',
}


def measure(compiler, project, size, edit, options):
    (project / 'src/main.fl').write_text(f'''import flint/array
import flint/io
fn edit(a: Array(Int), i: Int, v: Int) -> Array(Int) {{ {edit} }}
fn fill(a: Array(Int), i: Int) -> Array(Int) {{
  case i == {size} {{
    True -> a
    False -> fill(edit(a, i, i + 1), i + 1)
  }}
}}
fn sum(a: Array(Int), i: Int, total: Int) -> Int {{
  case array.get(a, i) {{
    Ok(v) -> sum(a, i + 1, total + v)
    Error(_) -> total
  }}
}}
pub fn main() -> Nil {{
  io.println_int(sum(fill(array.new({size}, 0), 0), 0, 0))
}}
''')
    subprocess.run([compiler, 'build', *options], cwd=project, check=True, timeout=30)
    samples = []
    for _ in range(5):
        start = perf_counter_ns()
        run = subprocess.run([project / 'build/arrays'], capture_output=True, check=True, timeout=30)
        samples.append((perf_counter_ns() - start) / 1e6)
        if run.stdout != f'{size * (size + 1) // 2}\n'.encode() or run.stderr:
            raise RuntimeError(f'unexpected output: {run}')
    return median(samples)


if __name__ == '__main__':
    compiler = Path(sys.argv[1]).resolve()
    report_environment(compiler)
    with tempfile.TemporaryDirectory() as tmp:
        project = Path(tmp)
        (project / 'flint.toml').write_text('name = "arrays"\nversion = "0.1.0"\n')
        (project / 'src').mkdir()
        print('backend size edit median_ms')
        for backend, options in [('dev', []), ('release', ['--release'])]:
            for size in (16384, 32768):
                for name, edit in EDITS.items():
                    ms = measure(compiler, project, size, edit, options)
                    print(backend, size, name, f'{ms:.3f}')
