"""Exercise the public compiler and the actual SQLite provider call graph."""

import ctypes
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class Directory(unittest.TestCase):
    flags = ()

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = Path(tmp.name)
        shutil.copytree(ROOT / 'examples/directory', self.project, dirs_exist_ok=True,
                        ignore=shutil.ignore_patterns('build'))
        self.main = self.project / 'src/main.fl'

    def invoke(self, *args, stdin='', status=0, **env):
        if args[0] == FLINT and args[1] in ('run', 'build'):
            args = (*args, *self.flags)
        p = subprocess.run(args, cwd=self.project, input=stdin, capture_output=True,
                           encoding='utf-8', timeout=30, env={**os.environ, **env})
        self.assertEqual(p.returncode, status, f'{args}: {p.stdout!r} {p.stderr!r}')
        return p.stdout, p.stderr

    def test_directory(self):
        self.assertEqual(self.invoke(FLINT, 'run', stdin='7\n'), ('Ada\n', ''))
        self.assertEqual(self.invoke(FLINT, 'run', stdin='8\n'), ('not found\n', ''))
        source = self.main.read_text()
        self.main.write_text(source.replace("(7, 'Ada')", "(7, NULL), (8, ''), "
            "(9, CAST(X'4180' AS TEXT)), (4294967303, CAST(X'4100C3A9' AS TEXT))"))
        self.invoke(FLINT, 'build')
        for key, expected, error in [(7, '', 'null name\n'), (8, '\n', ''),
                                     (9, '', 'invalid UTF-8\n'), (4294967303, 'A\0é\n', '')]:
            with self.subTest(key=key):
                self.assertEqual(self.invoke('build/directory', stdin=f'{key}\n',
                                             status=int(bool(error))), (expected, error))
        self.main.write_text(source)
        self.assertEqual(self.invoke(FLINT, 'run', stdin='7\n'), ('Ada\n', ''))

    def test_provider_cleanup(self):
        self.invoke(FLINT, 'build')
        shim = self.project / 'faults.so'
        self.invoke('cc', '-DFLINT_SQL_SHIM', '-shared', '-fPIC', ROOT / 'tests/sqlite.c',
                    '-lsqlite3', '-ldl', '-o', shim)
        seed = 'open exec close '
        full = seed + 'open prepare bind step finalize close'
        for fault, trace, message in [
            ('', full, ''),
            ('open,close', 'open close', 'injected open'),
            ('exec,close', seed, 'injected exec'),
            ('prepare', seed + 'open prepare close', 'injected prepare'),
            ('bind,finalize', seed + 'open prepare bind finalize close', 'injected bind'),
            ('step,finalize', full, 'injected step'),
            ('finalize', full, 'disk I/O error'),
            ('close', seed, 'disk I/O error'),
        ]:
            with self.subTest(fault=fault):
                out, err = self.invoke('build/directory', stdin='7\n', status=int(bool(fault)),
                                       LD_PRELOAD=str(shim), FLINT_SQL_FAULT=fault)
                self.assertEqual(out, '' if fault else 'Ada\n')
                self.assertEqual(err.splitlines(), [f'sqlite: {op}' for op in trace.split()]
                                 + ([message] if message else []))

    def test_handles_do_not_escape(self):
        source = self.main.read_text()
        # Both closures have the same result type. Only the second needs the
        # statement when invoked, after the provider has finalized it.
        later = '''import sqlite
@native_only @no_suspend
fn later(path: String) {
  use db <- sqlite.with_connection(path)
  use stmt <- sqlite.with_statement(db, "SELECT 'Ada'")
  let copy = sqlite.query_string(stmt)
  Ok(fn() { copy })
}
pub fn main() -> Int { 0 }'''
        self.main.write_text(later)
        self.invoke(FLINT, 'build')
        self.main.write_text(later.replace('let copy = sqlite.query_string(stmt)',
            'let alias = stmt').replace('fn() { copy }', 'fn() { sqlite.query_string(alias) }'))
        self.assertIn('escapes', self.invoke(FLINT, 'build', status=1)[1])
        self.main.write_text(source.replace('sqlite.query_string(stmt)',
            'sqlite.query_string(sqlite.RawStatement(1))'))
        self.assertIn('private', self.invoke(FLINT, 'build', status=1)[1])

    def test_raw_import(self):
        (self.project / 'flint.toml').write_text('name = "directory"\n[c.sqlite]\nheaders = ["sqlite3.h"]\nlink = ["sqlite3"]\n')
        (self.project / 'src/sqlite.fl').unlink()
        source = '''import c/sqlite
import flint/io
@native_only @no_suspend
pub fn main() -> Nil { io.println_int(unsafe { sqlite.sqlite3_libversion_number() }) }'''
        self.main.write_text(source)
        version = ctypes.CDLL('libsqlite3.so').sqlite3_libversion_number()
        self.assertEqual(self.invoke(FLINT, 'run'), (f'{version}\n', ''))
        self.main.write_text(source.replace('unsafe ', ''))
        self.assertIn('unsafe', self.invoke(FLINT, 'build', status=1)[1])
        self.main.write_text(source.replace('@native_only ', ''))
        self.assertIn('@native_only', self.invoke(FLINT, 'build', status=1)[1])

    def test_runtime_names(self):
        self.main.with_name('array.fl').write_text('pub fn get() -> Int { 17 }')
        self.main.with_name('ray.fl').write_text('pub fn draw() -> Int { 25 }')
        self.main.write_text('''import array
import ray
import flint/io
pub fn main() -> Nil { io.println_int(array.get() + ray.draw()) }''')
        self.assertEqual(self.invoke(FLINT, 'run'), ('42\n', ''))
        self.assertNotIn(' fl_ray_draw\n', self.invoke('nm', 'build/directory')[0])

    def test_uppercase_import(self):
        (self.project / 'flint.toml').write_text('name="probe"\n[c.lib]\nheaders=["api.h"]\n')
        (self.project / 'src/sqlite.fl').unlink()
        (self.project / 'api.h').write_text('int Convert(int) __asm__("tolower");\n'
                                            'int convert(int) __asm__("toupper");\n')
        self.main.write_text('''import c/lib
import flint/io
@native_only @no_suspend
pub fn main() -> Nil { io.println_int(unsafe { lib.Convert(65) + lib.convert(98) + lib.Convert(67) }) }''')
        self.assertEqual(self.invoke(FLINT, 'run'), ('262\n', ''))  # a + B + c
        self.main.write_text(self.main.read_text().replace('Convert(65)', 'Convert()'))
        self.assertIn("'lib.Convert' expects 1 argument, got 0", self.invoke(FLINT, 'build', status=1)[1])
        self.main.write_text('fn Abs() -> Int { 1 }\npub fn main() -> Int { 0 }')
        self.assertIn('uppercase', self.invoke(FLINT, 'build', status=1)[1])

    def test_transitive_prototype_edit(self):
        (self.project / 'flint.toml').write_text('name="probe"\n[c.lib]\nheaders=["api.h"]\n')
        (self.project / 'src/sqlite.fl').unlink()
        (self.project / 'api.h').write_text('#include "nested.h"\n')
        nested = self.project / 'nested.h'
        nested.write_text('int abs(int);\n')
        self.main.write_text('''import c/lib
import flint/io
@native_only @no_suspend
pub fn main() -> Nil { io.println_int(unsafe { lib.abs(-15) }) }''')
        self.assertEqual(self.invoke(FLINT, 'run'), ('15\n', ''))
        nested.write_text('int abs(int, int);\n')
        self.assertIn('expects 2 arguments', self.invoke(FLINT, 'build', status=1)[1])

    def test_escaping_closures(self):
        self.main.write_text('''import flint/io
import flint/string
fn id(x) { x }
fn make(x: String) -> fn() -> fn(String) -> String {
  fn() { fn(y) { string.append(x, y) } }
}
pub fn main() -> Nil {
  let outer = make(id("outer"))
  let inner = outer()
  io.println(inner("!"))
  io.println_int(id(42))
}''')
        for action in ('interpret', 'run'):
            self.assertEqual(self.invoke(FLINT, action), ('outer!\n42\n', ''))


# ROADMAP 0.4: replay the same C imports and fault traces in a fresh project
# so no development binary can satisfy the optimized cleanup checks.
class ReleaseDirectory(Directory):
    flags = ('--release',)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
