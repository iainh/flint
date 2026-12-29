"""ROADMAP 0.3: compile a C host against both forms of a Flint library."""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class Exports(unittest.TestCase):
    flags = ()

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = Path(tmp.name)
        (self.project / 'flint.toml').write_text('name = "probe"\n')
        (self.project / 'src').mkdir()
        self.api = self.project / 'src/api.fl'

    def invoke(self, *args, status=0):
        if args[0] == FLINT:
            args = (*args[:2], *self.flags, *args[2:])
        result = subprocess.run(args, cwd=self.project, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, status, f'{args}: {result.stderr}')
        return result

    def test_c_host(self):
        self.api = self.api.with_name('café API.fl')
        self.api.write_text('''
fn adjust(n: Int) -> Int { n - 3 }
@export(c, "pick")
pub fn choose(flag: Bool, x: Int, b: Int, c: Int, d: Int, e: Int, y: Int) -> Int {
  case flag { True -> adjust(x) False -> y }
}
@export(c, "negative") pub fn below(n: Int) -> Bool { n < 0 }
@export(c, "ping") pub fn nothing() -> Nil { Nil }
''')
        self.invoke(FLINT, 'build', '--lib')
        self.assertFalse((self.project / 'build/probe.h').exists())
        self.invoke(FLINT, 'build', '--lib', '--header')
        (self.project / 'host.c').write_text('''
#include "probe.h"
#include <assert.h>
int main(void) {
    _Bool (*check)(int64_t) = negative;
    void (*run)(void) = ping;
    run();
    assert(check(-1) && !check(0));
    assert(pick(1, -5000000000LL, 2, 3, 4, 5, 6) == -5000000003LL);
    assert(pick(0, 1, 2, 3, 4, 5, INT64_MAX) == INT64_MAX);
}
''')
        for lib in ('build/libprobe.a', 'build/libprobe.so'):
            with self.subTest(lib=lib):
                symbols = self.invoke('nm', '-g', '--defined-only', lib).stdout
                self.assertNotIn(' fl_', symbols)
                self.invoke('cc', '-std=c11', '-Wall', '-Werror', '-Ibuild', 'host.c', lib, '-o', 'host')
                self.invoke('./host')

    def test_rename_with_cached_body(self):
        for name in ('first', 'second'):
            self.api.write_text(f'@export(c, "{name}") pub fn value() -> Int {{ 42 }}')
            self.invoke(FLINT, 'build', '--lib', '--header')
            self.assertIn(f'{name}(void)', (self.project / 'build/probe.h').read_text())
            (self.project / 'build/libprobe.a').rename(self.project / f'{name}.a')
        self.assertNotIn('first', (self.project / 'build/probe.h').read_text())
        (self.project / 'host.c').write_text('''
#include "probe.h"
int64_t first(void);
int main(void) { return first() != 42 || second() != 42; }
''')
        self.invoke('cc', '-Ibuild', 'host.c', 'first.a', 'second.a', '-o', 'host')
        self.invoke('./host')

    def test_diagnostics(self):
        for source, message in [
            ('pub fn f() -> Int { 1 }', 'at least one @export'),
            ('@export(c, "bad-name") pub fn f() -> Int { 1 }', 'C export name'),
            ('@export(c, "while") pub fn f() -> Int { 1 }', 'C export name'),
            ('@export(c, "fl_main") pub fn f() -> Int { 1 }', 'C export name'),
            ('@export(c, "exit") pub fn f() -> Int { 1 }', 'C export name'),
            ('@export(c, "stdin") pub fn f() -> Int { 1 }', 'C export name'),
            ('@export(c, "f") fn f() -> Int { 1 }', 'public'),
            ('@export(c, "f") pub fn f(x: String) -> Int { 1 }', 'parameters'),
            ('@export(c, "f") pub fn f() -> String { "x" }', 'return'),
            ('@export(c, "f") pub fn f() -> Int { 1 }\n@export(c, "f") pub fn g() -> Int { 2 }', 'duplicate C export'),
        ]:
            with self.subTest(source=source):
                self.api.write_text(source)
                error = self.invoke(FLINT, 'build', '--lib', '--header', status=1).stderr
                self.assertIn(message, error)
        self.invoke(FLINT, 'build', '--header', status=2)
        self.assertIn('missing main module', self.invoke(FLINT, 'build', status=1).stderr)


# ROADMAP 0.4: link the same C host against both optimized library forms.
class ReleaseExports(Exports):
    flags = ('--release',)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
