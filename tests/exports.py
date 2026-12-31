"""Compile C hosts and exercise library publication and editor checks."""

import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import unittest


class LibraryProject(unittest.TestCase):
    flags = ()

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = Path(tmp.name)
        (self.project / 'flint.toml').write_text('name = "probe"\n')
        (self.project / 'src').mkdir()
        self.api = self.project / 'src/api.fl'

    def invoke(self, *args, status=0, cwd=None):
        if args[0] == FLINT:
            args = (*args[:2], *self.flags, *args[2:])
        result = subprocess.run(args, cwd=cwd or self.project, stdin=subprocess.DEVNULL,
                                capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, status, f'{args}: {result.stderr}')
        return result


class Exports(LibraryProject):
    def test_c_host(self):
        # A nested module still keeps its generated symbols private.
        self.api = self.api.with_name('shop') / 'api_2.fl'
        self.api.parent.mkdir()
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

    def test_two_libraries(self):
        # Both libraries define the same module, helpers, constructors and
        # literal positions. Each must expose only its C export. In release
        # builds the padding crosses the 4 MiB ThinLTO threshold, which
        # promotes shared data such as .lit0 to hidden globals.
        padding = 'x' * 1_400_000 if '--release' in self.flags else ''
        for name in ('first', 'second'):
            project = self.project / name
            (project / 'src').mkdir(parents=True)
            (project / 'flint.toml').write_text(f'name = "{name}"\n')
            (project / 'src/api.fl').write_text(f'''import flint/string
type Shape {{ Empty Square(Int) }}
fn area(s: Shape) -> Int {{ case s {{ Empty -> 0 Square(n) -> n * n }} }}
fn helper(n: Int) -> Int {{ area(Square(n)) + area(Empty) + string.byte_length("{name}{padding}") }}
@export(c, "{name}_value") pub fn value(n: Int) -> Int {{ helper(n) }}
''')
            self.invoke(FLINT, 'build', '--lib', cwd=project)
            for lib in (f'build/lib{name}.a', f'build/lib{name}.so'):
                with self.subTest(lib=lib):
                    symbols = self.invoke('nm', '-g', '--defined-only', '--format=just-symbols', lib, cwd=project).stdout
                    self.assertEqual(set(symbols.split()), {f'{name}_value'})
        (self.project / 'host.c').write_text('''#include <stdint.h>
#include <stdio.h>
int64_t first_value(int64_t), second_value(int64_t);
int main(void) { printf("%lld %lld\\n", (long long)first_value(2), (long long)second_value(3)); }
''')
        self.invoke('cc', 'host.c', 'first/build/libfirst.a', 'second/build/libsecond.a', '-o', 'host')
        self.assertEqual(self.invoke('./host').stdout, f'{4 + 5 + len(padding)} {9 + 6 + len(padding)}\n')

    def test_imported_c_names(self):
        # ld -r would bind the C import adapter's call to the export itself.
        (self.project / 'flint.toml').write_text('name = "probe"\n[c.libc]\nheaders = ["unistd.h"]\n')
        source = '''import c/libc
@export(c, "NAME") @native_only @no_suspend pub fn value() -> Int { unsafe { libc.getpid() } + 1 }
'''
        self.api.write_text(source.replace('NAME', 'getpid'))
        error = self.invoke(FLINT, 'build', '--lib', status=1).stderr
        self.assertIn('api.fl:2:', error)
        self.assertIn("C export name 'getpid'", error)
        self.assertFalse((self.project / 'build/libprobe.a').exists())
        self.api.write_text(source.replace('NAME', 'next_pid'))
        self.invoke(FLINT, 'build', '--lib')
        (self.project / 'host.c').write_text('#include <stdint.h>\n#include <unistd.h>\nint64_t next_pid(void);\nint main(void) { return next_pid() != getpid() + 1; }\n')
        for lib in ('build/libprobe.a', 'build/libprobe.so'):
            with self.subTest(lib=lib):
                self.invoke('cc', 'host.c', lib, '-o', 'host')
                self.invoke('./host')
        # An imported C library function also collides with a C export name.
        (self.project / 'flint.toml').write_text('name = "probe"\n[c.sqlite]\nheaders = ["sqlite3.h"]\nlink = ["sqlite3"]\n')
        self.api.write_text('import c/sqlite\n@export(c, "sqlite3_libversion_number") @native_only @no_suspend pub fn value() -> Int { unsafe { sqlite.sqlite3_libversion_number() } }\n')
        self.assertIn("C export name 'sqlite3_libversion_number'", self.invoke(FLINT, 'build', '--lib', status=1).stderr)

    def test_failed_header_publication(self):
        header = self.project / 'build/probe.h'
        self.api.write_text('@export(c, "first") pub fn value() -> Int { 42 }')
        self.invoke(FLINT, 'build', '--lib', '--header')

        # Block only the final rename, leaving both library paths writable.
        saved = header.rename(self.project / 'saved.h')
        header.mkdir()
        self.api.write_text('@export(c, "second") pub fn value() -> Int { 73 }')
        self.invoke(FLINT, 'build', '--lib', '--header', status=1)
        header.rmdir()
        saved.rename(header)

        def check_pair(name, expected):
            (self.project / 'host.c').write_text(f'''
#include "probe.h"
int main(void) {{ return {name}() != {expected}; }}
''')
            for lib in ('build/libprobe.a', 'build/libprobe.so'):
                with self.subTest(name=name, lib=lib):
                    self.invoke('cc', '-Werror', '-Ibuild', 'host.c', lib, '-o', 'host')
                    self.invoke('./host')

        check_pair('first', 42)
        self.invoke(FLINT, 'build', '--lib', '--header')
        check_pair('second', 73)

    def test_lib_refreshes_existing_header(self):
        header = self.project / 'build/probe.h'
        self.api.write_text('@export(c, "first") pub fn value() -> Int { 42 }')
        self.invoke(FLINT, 'build', '--lib', '--header')
        self.assertIn('first(void)', header.read_text())
        self.api.write_text('@export(c, "second") pub fn value() -> Int { 42 }')
        self.invoke(FLINT, 'build', '--lib')
        self.assertIn('second(void)', header.read_text())
        self.assertNotIn('first(void)', header.read_text())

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
            # A C owner would outlive the provider of a scoped handle.
            ('@scoped pub opaque type Context { Context(Int) }\n'
             '@export(c, "make") pub fn make(x: Int) -> Context { Context(x) }', 'return'),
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


class ResidentExports(LibraryProject):
    source = '@export(c, "first") pub fn value() -> Int { 42 }'

    def test_watch_stdio(self):
        self.api.write_text(self.source)
        build = self.project / 'build'
        header = build / 'probe.h'
        outputs = [header, build / 'libprobe.a', build / 'libprobe.so']
        env = dict(os.environ, PATH=f'{self.project}:{os.environ["PATH"]}')
        with subprocess.Popen([FLINT, 'watch', '--stdio', '--lib', '--header'], cwd=self.project,
                              env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as p:
            def request(ok=True):
                p.stdin.write('\n')
                p.stdin.flush()
                self.assertTrue(select.select([p.stdout], [], [], 30)[0], 'no reply')
                report = json.loads(p.stdout.readline())
                self.assertIs(report['ok'], ok, report)
                return report

            try:
                request()
                self.assertIn('first(void)', header.read_text())
                self.api.write_text(self.source.replace('42', '43'))
                self.assertTrue(request()['generated'])
                before = [path.read_bytes() for path in outputs]

                # Fail in exports.publish after staging the archive. The next
                # request must retry the new C name even with a cached body.
                self.api.write_text(self.api.read_text().replace('first', 'second'))
                cc = self.project / 'cc'
                cc.write_text('''#!/bin/sh
if [ "$1" = -shared ]; then exit 1; fi
PATH=${PATH#*:} exec cc "$@"
''')
                cc.chmod(0o755)
                failure = request(False)
                self.assertIn('LinkFailed', failure['diagnostic'])
                self.assertTrue(failure['retry'])
                self.assertEqual(before, [path.read_bytes() for path in outputs])
                cc.unlink()
                self.assertEqual(request()['generated'], [])
                self.assertNotIn('first(void)', header.read_text())
                self.assertIn('second(void)', header.read_text())
                (self.project / 'host.c').write_text('#include "probe.h"\nint main(void) { return second() != 43; }')
                for lib in outputs[1:]:
                    self.invoke('cc', '-Ibuild', 'host.c', lib, '-o', 'host')
                    self.invoke('./host')
                p.stdin.close()
                self.assertEqual(p.wait(timeout=10), 0)
            finally:
                if p.poll() is None:
                    p.kill()

    def test_watch_without_header(self):
        self.api.write_text(self.source)
        with subprocess.Popen([FLINT, 'watch', '--lib'], cwd=self.project,
                              stderr=subprocess.PIPE, text=True) as p:
            try:
                self.assertTrue(select.select([p.stderr], [], [], 30)[0])
                self.assertIn('built:', p.stderr.readline())
                self.assertTrue((self.project / 'build/libprobe.so').exists())
                self.assertFalse((self.project / 'build/probe.h').exists())
            finally:
                p.terminate()

    def test_editor(self):
        self.api.write_text(self.source)
        edit = {'path': 'src/api.fl', 'text': self.source.replace('first', 'bad-name')}
        messages = ''.join(json.dumps(m) + '\n' for m in ({}, edit, {}))
        result = subprocess.run([FLINT, 'editor', '--lib'], cwd=self.project, input=messages,
                                capture_output=True, text=True, timeout=30, check=True)
        reports = [json.loads(line) for line in result.stdout.splitlines()]
        self.assertEqual([r['ok'] for r in reports], [True, False, True], reports)
        self.assertIn('C export name', reports[1]['diagnostic'])
        for report in reports:
            self.assertEqual(report['bytes_written'], 0)
            self.assertEqual(report['generated'], [])
            self.assertEqual(report['link_ns'], 0)
        self.assertEqual(self.api.read_text(), self.source)
        self.assertFalse((self.project / 'build').exists())

    def test_invalid_options(self):
        for args in ('watch --stdio --header', 'watch --stdio --stdio', 'watch --lib --lib',
                     'watch --lib --header --header', 'watch --lib --release', 'editor --stdio',
                     'editor --lib --header', 'editor --lib --lib', 'editor --timings'):
            with self.subTest(args=args):
                self.invoke(FLINT, *args.split(), status=2)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
