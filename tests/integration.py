"""ROADMAP 0.1, gate 6. Run with python3 tests/integration.py path/to/flint."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

from arithmetic import CASES, MAX, MIN

ROOT = Path(__file__).resolve().parents[1]


class Integration(unittest.TestCase):
    # ROADMAP 0.4: check optimized traps, branch results and owned strings
    # against the same oracle. Run development last for the program.o ABI probe.
    commands = (('interpret',), ('run', '--release'), ('run',))

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = Path(tmp.name)
        (self.project / 'flint.toml').write_text('name = "probe"\nversion = "0.1.0"\n')
        self.src = self.project / 'src'
        self.src.mkdir()
        self.main = self.src / 'main.fl'

    def invoke(self, *args, stdin='', status=0, env=None):
        p = subprocess.run(args, cwd=self.project, input=stdin, capture_output=True,
                           encoding='utf-8', timeout=30, env=env)
        self.assertEqual(p.returncode, status, f'{args}: {p.stdout!r} {p.stderr!r}')
        return p.stdout, p.stderr

    def compare(self, stdout, stderr='', status=0, stdin=''):
        # Agreement alone would let bugs in shared lowering pass both checks.
        for command in self.commands:
            with self.subTest(command=command):
                out, err = self.invoke(FLINT, *command, stdin=stdin, status=status)
                self.assertEqual(out, stdout)
                self.assertRegex(err, rf'\A{stderr}\Z')

    def test_echo_ownership(self):
        self.main.write_text('''import flint/io
import flint/string
pub fn main() -> Nil {
  let x = string.append("a", "b")
  io.println(string.append(echo x as x, x))
}
''')
        self.compare('abab\n', 'src/main[.]fl:5 ab\n"ab"\n')

    def test_byte_fallback(self):
        # Byte offsets include embedded NULs and UTF-8 continuation bytes.
        # The interpreter and both backends must preserve the full fallback.
        self.main.write_text('''import flint/bytes
import flint/io
fn byte(data: bytes.Bytes, i: Int) -> Int { bytes.get_or(data, i, -1) }
fn text(data: bytes.Bytes, i: Int, n: Int) -> String {
  case bytes.slice(data, i, n) {
    Ok(raw) -> case bytes.to_string(raw) { Ok(s) -> s Error(_) -> "" }
    Error(_) -> ""
  }
}
pub fn main() -> Nil {
  let data = bytes.from_string("é\0")
  io.println_int(byte(data, 1))
  io.println_int(byte(data, 2))
  io.println_int(bytes.get_or(data, 3, 512))
  io.println_int(bytes.get_or(data, -1, -7))
  io.println(text(data, 0, 3))
  io.println(text(data, 1, 1))
  io.println(text(data, -1, 1))
  io.println(case bytes.slice(data, 0, 1) {
    Ok(raw) -> case bytes.to_string(raw) { Ok(s) -> s Error(_) -> "split" }
    Error(_) -> ""
  })
}
''')
        self.compare('169\n0\n512\n-7\né\0\n\n\nsplit\n')

    def test_ascii_runs(self):
        shutil.copy(ROOT / 'compiler/src/lexer.fl', self.src)
        self.main.write_text(r'''import flint/bytes
import lexer
pub fn main() -> Nil {
  let data = bytes.from_string("// abc🙂def\r\n   \t  _aZ09   //é tail")
  let first = lexer.scan(data)
  let assert lexer.Cursor(lexer.Token("name", "_aZ09", 2, 7, True), _, _, 2, 12) = first
  let assert lexer.Stopped(lexer.Token("eof", "", 2, 23, False)) = lexer.next(first)
  assert lexer.word_end(bytes.from_string("a9_Z"), 1) == 4
  let assert Ok(bad) = bytes.from_list([10, 32, 32, 47, 47, 97, 195, 169, 98, 0, 255])
  let assert lexer.Stopped(lexer.Token("error", "source is not valid UTF-8", 2, 9, True)) = lexer.scan(bad)
  Nil
}
''')
        self.compare('')

    def test_receipt(self):
        receipt = ROOT / 'examples/receipt'
        shutil.copy(receipt / 'flint.toml', self.project)
        shutil.copytree(receipt / 'src', self.src, dirs_exist_ok=True)
        self.compare('tax=26 total=226\n', stdin='200\n')
        self.compare('tax=-25 total=-224\n', stdin='-199\n')
        for invalid in ('oops', str(MAX + 1), str(MIN - 1)):
            with self.subTest(invalid=invalid):
                self.compare('', 'invalid input\n', 1, invalid + '\n')
        for sign in (1, -1):
            amount = sign * (MAX // 13)
            tax = sign * (abs(amount) * 13 // 100)
            self.compare(f'tax={tax} total={amount + tax}\n', stdin=f'{amount}\n')
            self.compare('', r'.*pricing\.fl:2:10: integer overflow\n', 70, f'{amount + sign}\n')

    def test_arithmetic(self):
        for expr, x, y, expected in CASES:
            with self.subTest(expr=expr, x=x, y=y):
                self.main.write_text(f'''import flint/io
fn calc(x: Int, y: Int) -> Int {{
  {expr}
}}
pub fn main() -> Nil {{
  io.println_int(calc({x}, {y}))
}}
''')
                if isinstance(expected, int):
                    self.compare(f'{expected}\n')
                else:
                    column = 3 if expr == '-x' else 5
                    self.compare('', rf'.*main\.fl:3:{column}: {expected}\n', 70)

    def test_patterns(self):
        # These ordinary source names must not resolve to runtime readers.
        (self.src / 'field.fl').write_text('pub fn borrow() -> Int { 17 }')
        (self.src / 'str.fl').write_text('pub fn eq_borrow() -> Int { 25 }')
        self.main.write_text('''import flint/io
import flint/int
import flint/string
import field
import str
type Label { Text(String) Empty }
type Entry { Missing Found(Int, String) }
fn pick(label: Label, other: String) -> String {
  case label {
    Text(s) -> case s == other { True -> s False -> other }
    Empty -> other
  }
}
fn same(a: String, b: String) -> Bool { a == b }
fn show(label: Label) -> String {
  case label {
    Empty -> "empty"
    Text(s) -> string.append(s, s)
  }
}
pub fn main() -> Nil {
  io.println_int(field.borrow() + str.eq_borrow())
  case Missing { Found(1, s) -> io.println(s) _ -> Nil }
  let word = string.append("hé", "!")
  io.println(show(Text(word)))
  io.println(word)
  let a = string.append("a\0", "x")
  io.println(pick(Text(a), a))
  io.println(pick(Text(a), string.append("a\0", "y")))
  case same(a, string.append("a", "\0x")) { True -> io.println("equal") False -> Nil }
  case int.parse("-42") {
    Ok(n) -> io.println_int(n)
    Error(_) -> io.println(show(Empty))
  }
}
''')
        self.compare('42\nhé!hé!\nhé!\na\0x\na\0y\nequal\n-42\n')

    def test_nested_joins(self):
        # Checked arithmetic splits each inner predecessor before it passes
        # a string to the join. Keep the original live across both joins.
        self.main.write_text('''import flint/int
import flint/io
import flint/string
fn show(n: Int) -> Nil {
  let original = int.to_string(n)
  let text = case n {
    0 -> original
    _ -> case n > 0 {
      True -> int.to_string(n * 3)
      False -> int.to_string(n - 5)
    }
  }
  io.println(string.append(text, original))
}
pub fn main() -> Nil { show(4) show(-2) show(0) }
''')
        self.compare('124\n-7-2\n00\n')

    def test_diagnostics(self):
        for bad, reason in [
            ('fn unused() -> Int { True }', 'Int|Bool|type'),
            ('fn unused(b: Bool) -> Int { case b { True -> 1 } }', 'False|missing|exhaust|cover'),
            ('pub fn bad(x) -> Int { x > 0 }', 'type mismatch'),
            ('pub fn bad(x) { case x { True -> x + 1 False -> 0 } }', 'type mismatch'),
            ('fn unused() -> Int { 9223372036854775808 }', 'range|overflow|literal'),
        ]:
            with self.subTest(source=bad):
                self.main.write_text('pub fn main() -> Int { 0 }\n' + bad + '\n')
                _, err = self.invoke(FLINT, 'build', '--format', 'compact', status=1)
                self.assertRegex(err, rf'(?i)main\.fl:2:[1-9]\d*: .*({reason})')
                self.assertFalse((self.project / 'build/probe').exists())

    def test_cycle(self):
        self.main.write_text('import other\npub fn main() -> Int { other.value() }\n')
        (self.src / 'other.fl').write_text('import main\npub fn value() -> Int { main.main() }\n')
        _, err = self.invoke(FLINT, 'build', status=1)
        self.assertRegex(err, '(?i)cycl')

    def test_publication(self):
        self.main.write_text('import flint/process pub fn main() { process.set_exit_status(17) }\n')
        self.invoke(FLINT, 'build')
        exe = self.project / 'build/probe'
        original = exe.read_bytes()
        self.main.write_text('import flint/process pub fn main() { process.set_exit_status(23) }\n')
        # Change the source after linking, before the driver regains control.
        # Same-length edits catch revalidation based solely on file size.
        wrapper = self.project / 'cc'
        wrapper.write_text('''#!/bin/sh
set -eu
"$REAL_CC" "$@"
echo 'import flint/process pub fn main() { process.set_exit_status(31) }' > "$SOURCE"
''')
        wrapper.chmod(0o755)
        env = dict(os.environ, REAL_CC=shutil.which('cc'), SOURCE=str(self.main),
                   PATH=f'{self.project}:{os.environ["PATH"]}', CC=str(wrapper))
        self.invoke(FLINT, 'run', env=env, status=1)
        self.assertIn('31', self.main.read_text())
        self.assertEqual(exe.read_bytes(), original)
        self.invoke(exe, status=17)
        self.invoke(FLINT, 'run', status=31)

    def test_c_abi(self):
        # Exceed the six SysV AMD64 and eight AAPCS64 integer registers.
        # Distinct weights expose swaps; a nested call keeps a wide value live.
        (self.src / 'maths.fl').write_text('''pub fn twice(x: Int) -> Int { x * 2 }
''')
        self.main.write_text('''import maths
pub fn mix(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int, i: Int, j: Int) -> Int {
  a + maths.twice(b) + 3*c + 4*d + 5*e + 6*f + 7*g + 8*h + 9*i + 10*j
}
pub fn main() -> Int {
  mix(1, 2, 3, 4, 5, 6, 7, 8, 2, -1)
}
''')
        # The shell ignores the result, but the C caller below still sees 212.
        self.compare('')
        (self.project / 'caller.c').write_text('''#include <stdint.h>
extern int64_t fl_main(void);
extern int64_t fl_main_mix(int64_t, int64_t, int64_t, int64_t,
                           int64_t, int64_t, int64_t, int64_t, int64_t, int64_t);
int main(void) {
    int64_t wide = -(INT64_C(1) << 44);
    if (fl_main() != 212) return 1;
    if (fl_main_mix(wide, -2, 3, 4, 5, 6, 7, 8, -3, 5) != wide + 218) return 2;
    return 0;
}
''')
        self.invoke('cc', '-O2', '-DFLINT_NO_MAIN', 'caller.c', 'build/program.o',
                    ROOT / 'src/runtime.c', '-o', 'caller')
        self.invoke('./caller')


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
