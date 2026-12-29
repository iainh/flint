"""ROADMAP 0.1, gate 6. Run with python3 tests/integration.py path/to/flint."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
MIN, MAX = -(2**63), 2**63 - 1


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
        # DESIGN §14. Put the operands in parameters to exercise runtime checks.
        # Each pair crosses one boundary by a single unit. Python // would round
        # negative quotients down, so compute magnitudes before applying signs.
        limit = MAX // 15
        for expr, x, y, expected in [
            ('x + y', MAX - 1, 1, MAX), ('x + y', MAX, 1, 'integer overflow'),
            ('x + y', MIN + 1, -1, MIN), ('x + y', MIN, -1, 'integer overflow'),
            ('x - y', MIN + 1, 1, MIN), ('x - y', MIN, 1, 'integer overflow'),
            ('x - y', MAX - 1, -1, MAX), ('x - y', MAX, -1, 'integer overflow'),
            ('-x', MIN + 1, 0, MAX), ('-x', MIN, 0, 'integer overflow'),
            ('x * y', MAX // 2, 2, MAX - 1), ('x * y', MAX // 2 + 1, 2, 'integer overflow'),
            ('x * y', MIN // 2, 2, MIN), ('x * y', MIN // 2 - 1, 2, 'integer overflow'),
            ('x * y / 100', limit, 15, limit * 15 // 100),
            ('x * y / 100', limit + 1, 15, 'integer overflow'),
            ('x * y / 100', -limit, 15, -(limit * 15 // 100)),
            ('x * y / 100', -limit - 1, 15, 'integer overflow'),
            ('x / y', MIN + 1, -1, MAX), ('x / y', MIN, -1, 'integer overflow'),
            ('x / y', MIN, -2, 2**62), ('x % y', MIN, -1, 0),
            ('x / y', -7, 3, -2), ('x % y', -7, 3, -1),
            ('x / y', 7, 0, 'division by zero'), ('x % y', 7, 0, 'remainder by zero'),
        ]:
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
        self.main.write_text('''import flint/io
import flint/int
import flint/string
type Label { Text(String) Empty }
fn show(label: Label) -> String {
  case label {
    Empty -> "empty"
    Text(s) -> string.concat(s, s)
  }
}
pub fn main() -> Nil {
  let word = string.concat("hé", "!")
  io.println(show(Text(word)))
  io.println(word)
  case int.parse("-42") {
    Ok(n) -> io.println_int(n)
    Error(_) -> io.println(show(Empty))
  }
}
''')
        self.compare('hé!hé!\nhé!\n-42\n')

    def test_diagnostics(self):
        for bad, reason in [
            ('fn unused() -> Int { True }', 'Int|Bool|type'),
            ('fn unused(b: Bool) -> Int { case b { True -> 1 } }', 'False|missing|exhaust|cover'),
            ('pub fn bad(x) -> Int { x }', 'type|signature|annotation|expected'),
            ('pub fn bad() { 1 }', 'return|signature|annotation|expected'),
            ('fn unused() -> Int { 9223372036854775808 }', 'range|overflow|literal'),
        ]:
            with self.subTest(source=bad):
                self.main.write_text('pub fn main() -> Int { 0 }\n' + bad + '\n')
                _, err = self.invoke(FLINT, 'build', status=1)
                self.assertRegex(err, rf'(?i)main\.fl:2:[1-9]\d*: .*({reason})')
                self.assertFalse((self.project / 'build/probe').exists())

    def test_cycle(self):
        self.main.write_text('import other\npub fn main() -> Int { other.value() }\n')
        (self.src / 'other.fl').write_text('import main\npub fn value() -> Int { main.main() }\n')
        _, err = self.invoke(FLINT, 'build', status=1)
        self.assertRegex(err, '(?i)cycl')

    def test_publication(self):
        self.main.write_text('pub fn main() -> Int { 17 }\n')
        self.invoke(FLINT, 'build')
        exe = self.project / 'build/probe'
        original = exe.read_bytes()
        self.main.write_text('pub fn main() -> Int { 23 }\n')
        # Change the source after linking, before the driver regains control.
        # Same-length edits catch revalidation based solely on file size.
        wrapper = self.project / 'cc'
        wrapper.write_text('''#!/bin/sh
set -eu
"$REAL_CC" "$@"
echo 'pub fn main() -> Int { 31 }' > "$SOURCE"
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
        # System V AMD64 §3.2.3: six integer registers, then stack slots.
        # Distinct weights expose swaps; a nested call keeps a wide value live.
        (self.src / 'maths.fl').write_text('''pub fn twice(x: Int) -> Int { x * 2 }
''')
        self.main.write_text('''import maths
pub fn mix(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int, g: Int, h: Int) -> Int {
  a + maths.twice(b) + 3*c + 4*d + 5*e + 6*f + 7*g + 8*h
}
pub fn main() -> Int {
  mix(1, 2, 3, 4, 5, 6, 7, 8)
}
''')
        self.compare('', status=204)
        (self.project / 'caller.c').write_text('''#include <stdint.h>
extern int64_t fl_main(void);
extern int64_t fl_main_mix(int64_t, int64_t, int64_t, int64_t,
                           int64_t, int64_t, int64_t, int64_t);
int main(void) {
    int64_t wide = -(INT64_C(1) << 44);
    if (fl_main() != 204) return 1;
    if (fl_main_mix(wide, -2, 3, 4, 5, 6, 7, 8) != wide + 195) return 2;
    return 0;
}
''')
        self.invoke('cc', '-O2', '-DFLINT_NO_MAIN', 'caller.c', 'build/program.o',
                    ROOT / 'src/runtime.c', '-o', 'caller')
        self.invoke('./caller')


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
