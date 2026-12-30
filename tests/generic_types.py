"""Run with python3 tests/generic_types.py path/to/flint."""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class GenericTypes(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = Path(tmp.name)
        (self.project / 'flint.toml').write_text('name = "probe"\nversion = "0.1.0"\n')
        self.src = self.project / 'src'
        self.src.mkdir()
        self.main = self.src / 'main.fl'

    def invoke(self, *args, status=0):
        p = subprocess.run([FLINT, *args], cwd=self.project, text=True,
                           capture_output=True, timeout=30)
        self.assertEqual(p.returncode, status, p.stderr)
        return p

    def compare(self, expected):
        for flags in ((), ('--release',)):
            with self.subTest(flags=flags):
                self.assertEqual(self.invoke('run', *flags).stdout, expected)

    def test_imported_instances(self):
        (self.src / 'data.fl').write_text('''pub type Box(a) { Box(a) }
pub type Pair(a, b) { Pair(first: a, second: b) }
pub fn unbox(x: Box(a)) -> a { case x { Box(v) -> v } }
''')
        self.main.write_text('''import data
import flint/io
import flint/string
fn show(p: data.Pair(data.Box(String), data.Box(Int))) -> Nil {
  case p {
    data.Pair(s, n) -> {
      io.println(data.unbox(s))
      io.println_int(data.unbox(n))
    }
  }
}
pub fn main() -> Nil {
  show(data.Pair(data.Box(string.append("ab", "c")), data.Box(42)))
}
''')
        self.compare('abc\n42\n')

    def test_recursive_and_phantom(self):
        self.main.write_text('''import flint/io
type Chain(a) { End Link(a, Chain(a)) }
type Marker(tag) { Marker }
fn sum(xs: Chain(Int)) -> Int {
  case xs { End -> 0 Link(n, rest) -> n + sum(rest) }
}
fn marked(m: Marker(String), xs: Chain(Int)) -> Int {
  case m { Marker -> sum(xs) }
}
pub fn main() -> Nil { io.println_int(marked(Marker, Link(8, Link(3, End)))) }
''')
        self.compare('11\n')

    def test_invalid(self):
        # DESIGN §15: even a parameter absent from the layout participates
        # in type identity. Both Marker values have the same representation.
        cases = (
            ('type Box(a, a) { Box(a) }', 'duplicate type parameter'),
            ('type Box(Int) { Box(Int) }', 'lowercase type parameter'),
            ('type Box(a) { Box(b) }', 'unbound type variable'),
            ('type Box(a) { Box(a) } fn bad(x: Box) { x }', 'type arguments'),
            ('type Box(a) { Box(a) } fn bad(x: Box(Int, Bool)) { x }', 'type arguments'),
            ('type Box(a) { Box(a) } fn bad() -> Box(Int) { Box(False) }', 'type mismatch'),
            ('type Marker(a) { Marker } fn bad(x: Marker(Int)) -> Marker(String) { x }',
             'type mismatch'),
        )
        for source, diagnostic in cases:
            with self.subTest(source=source):
                self.main.write_text(source + '\npub fn main() -> Int { 0 }\n')
                err = self.invoke('build', status=1).stderr
                self.assertIn('main.fl:1:', err)
                self.assertIn(diagnostic, err)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
