"""Compare checked arithmetic across modes: python3 tests/ranges.py path/to/flint."""

from pathlib import Path
import random
import subprocess
import sys
import tempfile
import unittest

from arithmetic import CASES, MAX, MIN


# Read operands at runtime so all inputs exercise the same compiled branches.
OPS = list(dict.fromkeys(expr for expr, _, _, _ in CASES)) + [
    'joined(x, y)', '(x + 1) / y', 'x / y + (x + 1)', 'down(x, y)',
    'other(x, y)', 'up(x, y)', 'swap(x, y, 37)',
]
SOURCE = '''import flint/io
import flint/int
fn read() -> Int {
  case io.read_line() {
    Ok(line) -> case int.parse(line) { Ok(n) -> n Error(_) -> 0 }
    Error(_) -> 0
  }
}
fn joined(x: Int, y: Int) -> Int {
  let n = case x < 0 { True -> x % 17 False -> y }
  n * 3
}
fn down(i: Int, total: Int) -> Int {
  case i {
    0 -> total
    _ -> down(i - 1, total + (i % 10000) * 13 / 100)
  }
}
fn other(i: Int, total: Int) -> Int {
  case i {
    0 -> total
    _ -> other(i - 1, total + (i % 23) * 7 / 5)
  }
}
fn up(i: Int, total: Int) -> Int {
  case i < 0 {
    True -> up(i + 1, total + i % 11)
    False -> total
  }
}
fn swap(i: Int, a: Int, b: Int) -> Int {
  case i { 0 -> a _ -> swap(i - 1, b, a) }
}
pub fn main() -> Nil {
  let op = read()
  let x = read()
  let y = read()
  io.println_int(case op {
''' + ''.join(f'    {i} -> {expr}\n' for i, expr in enumerate(OPS)) + '''    _ -> 0
  })
}
'''


def trap(site, operator, reason='integer overflow'):
    line, text = next((i, s) for i, s in enumerate(SOURCE.splitlines(), 1) if site in s)
    column = text.index(operator, text.index(site)) + 1
    return rf'\A.*main\.fl:{line}:{column}: {reason}\n\Z'


def cases():
    # DESIGN §14: MIN / -1 traps, MIN % -1 is zero. Check the first
    # failing operator even when both operands of a later sum would trap.
    for expr, x, y, expected in CASES:
        if isinstance(expected, str):
            expected = trap(expr, '-' if expr == '-x' else expr[2], expected)
        yield expr, x, y, expected
    yield '(x + 1) / y', MAX, 0, trap('(x + 1) / y', '+')
    yield '(x + 1) / y', MAX - 1, 0, trap('(x + 1) / y', '/', 'division by zero')
    yield 'x / y + (x + 1)', MAX, 0, trap('x / y + (x + 1)', '/', 'division by zero')

    # The narrow arm cannot bound the value arriving from the other arm.
    rng = random.Random(13)
    limit = MAX // 3
    pairs = [(x, y) for x in (MIN, -1, 0, 1) for y in (-limit - 1, -limit, limit, limit + 1)]
    pairs.extend((rng.randint(MIN, MAX), rng.randint(MIN, MAX)) for _ in range(32))
    for x, y in pairs:
        n = -(abs(x) % 17) if x < 0 else y
        yield 'joined(x, y)', x, y, 3 * n if MIN <= 3 * n <= MAX else trap('n * 3', '*')

    # DESIGN §13: evaluate arguments before the back edge, then move them
    # simultaneously. MIN traps on the first decrement, before the sum.
    yield 'down(x, y)', MIN, MIN, trap('down(i - 1', '-')
    yield 'down(x, y)', 8, MAX, trap('down(i - 1', '+')
    yield 'down(x, y)', 8, MAX - 1, MAX
    yield 'other(x, y)', 2, MAX - 2, trap('other(i - 1', '+')
    yield 'up(x, y)', -2, MIN + 2, trap('total + i % 11', '+')
    for i in (0, 1, 23, 100_001):
        steps = range(1, i + 1)
        yield 'down(x, y)', i, -9, sum(j % 10000 * 13 // 100 for j in steps) - 9
        yield 'other(x, y)', i, 4, sum(j % 23 * 7 // 5 for j in steps) + 4
        yield 'up(x, y)', -i, 8, 8 - sum(j % 11 for j in steps)
    for i in (100_000, 100_001):
        yield 'swap(x, y, 37)', i, MIN, 37 if i % 2 else MIN


class Ranges(unittest.TestCase):
    def test_ranges(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        (root / 'flint.toml').write_text('name="probe"\n')
        (root / 'src').mkdir()
        (root / 'src/main.fl').write_text(SOURCE)
        for mode in ('interpret', 'dev', 'release'):
            command = [FLINT, 'interpret']
            if mode != 'interpret':
                flags = ['--release'] if mode == 'release' else []
                subprocess.run([FLINT, 'build', *flags], cwd=root, check=True, timeout=30)
                command = [root / 'build/probe']
            for expr, x, y, expected in cases():
                with self.subTest(mode=mode, expr=expr, x=x, y=y):
                    op = OPS.index(expr)
                    p = subprocess.run(command, cwd=root, input=f'{op}\n{x}\n{y}\n',
                                       capture_output=True, text=True, timeout=10)
                    if isinstance(expected, int):
                        self.assertEqual((p.returncode, p.stdout, p.stderr), (0, f'{expected}\n', ''))
                    else:
                        self.assertEqual((p.returncode, p.stdout), (70, ''), p.stderr)
                        self.assertRegex(p.stderr, expected)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
