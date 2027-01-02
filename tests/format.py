"""Exercise either formatter: python3 tests/format.py path/to/flint or path/to/front --fmt."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class Formatter(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / 'flint.toml').write_text('name = "probe"\n')
        self.src = self.root / 'src'
        self.src.mkdir()
        self.main = self.src / 'main.fl'

    def invoke(self, *args, status=0):
        p = subprocess.run([FLINT, COMMAND, *args], cwd=self.root, capture_output=True,
                           text=True, timeout=30)
        self.assertEqual(p.returncode, status, p.stderr)
        return p.stdout.splitlines()

    def test_project(self):
        nested = self.src / 'math/answer.fl'
        nested.parent.mkdir()
        clean = self.src / 'clean.fl'
        original = {self.main: b'pub fn main()->Int{42}',
                    nested: b'pub fn answer()->Int{40+2}',
                    clean: b'pub fn zero() -> Int { 0 }\n',
                    self.root / 'outside.fl': b'not Flint',
                    self.src / 'notes.txt': b'not Flint'}
        for path, data in original.items():
            path.write_bytes(data)
        self.main.chmod(0o600)
        nested.chmod(0o664)
        # Windows keeps only a read-only flag, so compare with what chmod set.
        modes = [p.stat().st_mode & 0o777 for p in (self.main, nested)]
        # Detect a rewrite even if the bytes are identical.
        os.utime(clean, (1000000000, 1000000000))
        stamp = clean.stat().st_mtime_ns
        changed = ['src/main.fl', 'src/math/answer.fl']
        self.assertCountEqual(self.invoke('--check', status=1), changed)
        self.assertEqual({p: p.read_bytes() for p in original}, original)
        self.assertCountEqual(self.invoke(), changed)
        self.assertEqual([p.stat().st_mode & 0o777 for p in (self.main, nested)], modes)
        expected = {**original, self.main: b'pub fn main() -> Int { 42 }\n',
                    nested: b'pub fn answer() -> Int { 40 + 2 }\n'}
        self.assertEqual({p: p.read_bytes() for p in expected}, expected)
        self.assertEqual(self.invoke('--check'), [])
        self.assertEqual(self.invoke(), [])
        self.assertEqual({p: p.read_bytes() for p in expected}, expected)
        self.assertEqual(clean.stat().st_mtime_ns, stamp)

    def test_links_do_not_escape_project(self):
        outside = self.root / 'external'
        outside.mkdir()
        target = outside / 'main.fl'
        original = 'pub fn main()->Int{42}'
        target.write_text(original)
        self.main.symlink_to(target)
        (self.src / 'linked').symlink_to(outside)
        self.assertEqual(self.invoke(), [])
        self.assertTrue(self.main.is_symlink())
        self.src.rename(self.root / 'saved')
        self.src.symlink_to(outside)
        self.invoke(status=1)
        self.assertEqual(target.read_text(), original)

    def test_comments_and_strings(self):
        self.main.write_text('/// Return  the answer.\npub fn main()->Int{\n'
                             '// Keep  this.\nlet s="//  not /// a comment"\n'
                             'case True{\nTrue->42 // yes\nFalse->0\n}\n}')
        self.assertEqual(self.invoke(), ['src/main.fl'])
        formatted = self.main.read_text()
        self.assertEqual(formatted.splitlines()[:5], [
            '/// Return  the answer.', 'pub fn main() -> Int {', '  // Keep  this.',
            '  let s = "//  not /// a comment"', '  case True {'])
        self.assertRegex(formatted, r'\n    True -> 42 +// yes\n    False -> 0\n  }\n}\n\Z')
        self.assertEqual(self.invoke(), [])
        self.assertEqual(self.main.read_text(), formatted)

    def test_declarations(self):
        self.main.write_text('import flint/option.{type Option as Maybe,Some} as opt\n'
                             'type Answer=Maybe(Int)\nconst value:Answer=Some(42)\n'
                             'fn get(){let result:opt.Option(_)=value}')
        self.assertEqual(self.invoke(), ['src/main.fl'])
        self.assertEqual(self.main.read_text(),
                         'import flint/option.{ type Option as Maybe, Some } as opt\n'
                         'type Answer = Maybe(Int)\nconst value: Answer = Some(42)\n'
                         'fn get() { let result: opt.Option(_) = value }\n')
        self.assertEqual(self.invoke(), [])

    def test_scoped_attribute(self):
        self.main.write_text('/// A  handle.\n@deprecated("use v2")\n@scoped\npub opaque type Handle{RawHandle(Int)}\n'
                             '@scoped pub opaque type Other{RawOther(Int)}')
        self.assertEqual(self.invoke(), ['src/main.fl'])
        self.assertEqual(self.main.read_text(),
                         '/// A  handle.\n@deprecated("use v2")\n@scoped\npub opaque type Handle { RawHandle(Int) }\n'
                         '@scoped pub opaque type Other { RawOther(Int) }\n')
        self.assertEqual(self.invoke(), [])
        # The strict parse rejects @scoped anywhere but an opaque type.
        for source in ['@scoped pub type Handle { RawHandle(Int) }', '@scoped pub fn f() { 1 }',
                       '@scoped pub const n = 1', '@scoped pub type Handle = Int']:
            with self.subTest(source=source):
                self.main.write_text(source)
                p = subprocess.run([FLINT, COMMAND], cwd=self.root, capture_output=True, text=True, timeout=30)
                self.assertEqual(p.returncode, 1)
                self.assertIn('@scoped requires an opaque type declaration', p.stderr)
                self.assertEqual(self.main.read_text(), source)

    def test_labels_and_projections(self):
        self.main.write_text('fn pick(from pair){let Pair(x : ,..)=pair\n'
                             'Pair(..pair,x: #(x,1) . 0).x}')
        self.invoke()
        self.assertEqual(self.main.read_text(), 'fn pick(from pair) { let Pair(x:, ..) = pair\n'
                         '  Pair(..pair, x: #(x, 1).0).x }\n')
        self.assertEqual(self.invoke(), [])

    def test_bit_segments(self):
        self.main.write_text('fn pack(n){<<n-1 : size(n - 2) - little, -1:4>>}')
        self.invoke()
        self.assertEqual(self.main.read_text(), 'fn pack(n) { <<n - 1:size(n - 2)-little, -1:4>> }\n')
        self.assertEqual(self.invoke(), [])

    def test_newline_minus(self):
        # After a newline, -1 starts a new expression but - 1 continues subtraction.
        for minus in ('-1', '- 1'):
            with self.subTest(minus=minus):
                self.main.write_text('pub fn main()->Int{\n2\n' + minus + '\n}')
                self.assertEqual(self.invoke(), ['src/main.fl'])
                self.assertEqual(self.main.read_text().splitlines(),
                                 ['pub fn main() -> Int {', '  2', '  ' + minus, '}'])

    def test_blank_line_after_multiline_statement(self):
        # Only statements in blocks get the blank line, never case arms or
        # items, and never the last statement. Operators and `=` join lines.
        self.main.write_text('fn f(x){\n'
                             'let a=g(\n1,\n)\n'
                             '// about b\n'
                             'let b=x\n|>h\n'
                             'let c=\n1\n'
                             'case case x{_->x}{\n0->{\nk(\n1,\n)\n2\n}\n_->k(\n3,\n)\n}\n'
                             'let d=case unsafe{u()}{\n_->0\n}\n'
                             'list.map(a,fn(y){\ny\n})\n'
                             '}')
        self.assertEqual(self.invoke(), ['src/main.fl'])
        self.assertEqual(self.main.read_text().splitlines(), [
            'fn f(x) {', '  let a = g(', '    1,', '  )', '',
            '  // about b', '  let b = x', '    |> h', '',
            '  let c =', '    1', '',
            '  case case x { _ -> x } {', '    0 -> {', '      k(', '        1,', '      )', '',
            '      2', '    }', '    _ -> k(', '      3,', '    )', '  }', '',
            '  let d = case unsafe { u() } {', '    _ -> 0', '  }', '',
            '  list.map(a, fn(y) {', '    y', '  })', '}'])
        self.assertEqual(self.invoke(), [])

    def test_syntax_error_prevents_all_writes(self):
        broken = self.src / 'z/broken.fl'
        broken.parent.mkdir()
        original = {self.main: b'pub fn main()->Int{42}', broken: b'pub fn bad()->Int{'}
        for path, data in original.items():
            path.write_bytes(data)
        for args in [('--check',), ()]:
            with self.subTest(args=args):
                self.invoke(*args, status=1)
                self.assertEqual({p: p.read_bytes() for p in original}, original)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    COMMAND = sys.argv.pop(1) if sys.argv[1:2] == ['--fmt'] else 'fmt'
    unittest.main()
