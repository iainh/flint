"""ROADMAP 0.4: run the SQLite report and persistent lists on both backends."""

from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class Sales(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = Path(tmp.name)
        shutil.copytree(ROOT / 'examples/sales', self.project, dirs_exist_ok=True,
                        ignore=shutil.ignore_patterns('build'))
        self.main = self.project / 'src/main.fl'

    def compare(self, expected, *, pure=False):
        commands = [('run',), ('run', '--release')]
        if pure:
            commands.append(('interpret',))
        for command in commands:
            with self.subTest(command=command):
                p = subprocess.run([FLINT, *command], cwd=self.project,
                                   capture_output=True, text=True, timeout=30)
                self.assertEqual((p.returncode, p.stdout, p.stderr), (0, expected, ''))

    def test_report(self):
        # ROADMAP 0.4: 26 - 25 + 13 differs from taxing the net (13).
        self.compare('rows=3 net=101 tax=14\n')
        source = self.main.read_text()
        seed = 'VALUES (200), (-199), (100)'
        self.assertIn(seed, source)
        # Change every field, including the sign. Per-row tax is -20 + 0 - 1 + 0.
        self.main.write_text(source.replace(seed, 'VALUES (-157), (7), (-8), (1)'))
        self.compare('rows=4 net=-157 tax=-21\n')

    def test_lists(self):
        # DESIGN §24: reversing one prefix must leave its sibling and tail intact.
        # Print during map to distinguish callback order from result order, then
        # fold Ints into a String so swapping accumulator and item cannot pass.
        self.main.write_text('''import flint/int
import flint/io
import flint/list
import flint/string

fn digits(items: List(Int)) -> String {
  list.fold(items, ":", fn(acc, x) { string.append(acc, int.to_string(x)) })
}

fn print_map(items: List(Int)) -> Nil {
  let words = list.map(items, fn(x) {
    io.println_int(x)
    int.to_string(x)
  })
  io.println(list.fold(words, "L", fn(acc, x) { string.append(acc, x) }))
}

fn print_map_fold(items: List(Int)) -> Nil {
  io.println(list.map_reduce(items, "M", fn(x) {
    io.println_int(x)
    int.to_string(x)
  }, fn(acc, word) {
    io.println(acc)
    string.append(acc, word)
  }))
}

pub fn main() -> Nil {
  let tail = [2, ..[7, ..[]]]
  let left = [4, ..tail]
  let right = [9, 3, 6, 1, 8, 5, 4, ..tail]
  io.println(digits(list.reverse(left)))
  print_map([])
  print_map([6])
  print_map(right)
  print_map_fold([])
  print_map_fold(left)
  io.println(list.fold_right(right, "R", fn(acc, x) { string.append(acc, int.to_string(x)) }))
  io.println(digits(tail))
  io.println(digits([]))
}
''')
        self.compare(':724\nL\n6\nL6\n9\n3\n6\n1\n8\n5\n4\n2\n7\n'
                     'L936185427\nM\n4\nM\n2\nM4\n7\nM42\nM427\nR724581639\n:27\n:\n', pure=True)

    def test_deep_traversal(self):
        # Enough frames to overflow the default Linux stack without tail calls.
        self.main.write_text('''import flint/io
import flint/list
fn range(n: Int, acc: List(Int)) -> List(Int) {
  case n {
    0 -> acc
    _ -> range(n - 1, [n, ..acc])
  }
}
pub fn main() -> Nil {
  let xs = range(100000, [])
  let ys = list.map(xs, fn(x) { x + 1 })
  io.println_int(list.fold(ys, 0, fn(sum, x) { sum + x }))
  io.println_int(list.map_reduce(xs, 0, fn(x) { x + 1 }, fn(sum, x) { sum + x }))
}
''')
        self.compare('5000150000\n5000150000\n', pure=True)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
