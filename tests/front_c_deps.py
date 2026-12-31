"""proposals/c-dependencies.md phases 1 to 3 on the self-hosted compiler.

Run with python3 tests/front_c_deps.py path/to/front.
"""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import textwrap
import threading
import unittest


FRONT = Path(sys.argv[1]).resolve() if __name__ == '__main__' else None

MAIN = '''import c/{module}
import flint/io
@native_only pub fn main() -> Nil {{ io.println_int(unsafe {{ {module}.{call} }}) }}
'''

# An installed library under a prefix with spaces, as a static archive so
# the executable needs no RPATH or LD_LIBRARY_PATH. pkg-config escapes the
# spaces in its output. The bundled copy returns a different answer.
PC = '''prefix={prefix}
includedir=${{prefix}}/include
libdir=${{prefix}}/lib

Name: answer
Description: test fixture
Version: 2.4.0
Cflags: -I${{includedir}} -DANSWER_INSTALLED=1
Libs: -L${{libdir}} -lanswer
'''


class CDependencies(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.project = self.tmp / 'project'
        (self.project / 'src').mkdir(parents=True)
        self.env = {k: v for k, v in os.environ.items()
                    if k not in ('CLANG', 'CC', 'CPPFLAGS', 'CFLAGS', 'LDFLAGS', 'PKG_CONFIG', 'PKG_CONFIG_PATH')}

    def write(self, name, text):
        path = self.project / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(textwrap.dedent(text))
        return path

    def front(self, *args, status=0, env=None, timeout=120):
        p = subprocess.run([FRONT, *args], cwd=self.project, capture_output=True, text=True,
                           env={**self.env, **(env or {})}, timeout=timeout)
        self.assertEqual(p.returncode, status, f'{args}: {p.stdout!r} {p.stderr!r}')
        return p

    def output(self):
        exe = self.project / 'build' / 'probe'
        return subprocess.run([exe], capture_output=True, text=True, check=True).stdout

    def main(self, module, call):
        self.write('src/main.fl', MAIN.format(module=module, call=call))

    def installed(self):
        """Install libanswer under a prefix with spaces and return its pkg-config dir."""
        prefix = self.tmp / 'my prefix'
        (prefix / 'include').mkdir(parents=True)
        (prefix / 'lib/pkgconfig').mkdir(parents=True)
        (prefix / 'include/answer.h').write_text('#ifndef ANSWER_INSTALLED\n#error wrong flags\n#endif\nint answer(void);\n')
        source = self.tmp / 'answer.c'
        source.write_text('int answer(void) { return 1; }\n')
        subprocess.run(['cc', '-fPIC', '-c', source, '-o', self.tmp / 'answer.o'], check=True)
        subprocess.run(['ar', 'rcs', prefix / 'lib/libanswer.a', self.tmp / 'answer.o'], check=True)
        (prefix / 'lib/pkgconfig/answer.pc').write_text(PC.format(prefix=str(prefix).replace(' ', '\\ ')))
        return str(prefix / 'lib/pkgconfig')

    def bundle(self):
        self.write('vendor/answer/answer.h', 'int answer(void);\n')
        self.write('vendor/answer/answer.c', '#include "answer.h"\nint answer(void) { return ANSWER_BUNDLED; }\n')

    # Phase 1 ----------------------------------------------------------------

    def test_local_sources(self):
        self.write('flint.toml', '''\
            name = "probe"

            [c.codec]
            headers = ["native/codec.h"] # declarations stay in the header
            include_dirs = ["native/include"]
            defines = ["CODEC_WIDE=1", "CODEC_FLAG"]
            sources = [
                "native/a/util.c",
                "native/b/util.c", # same basename, separate object
            ]

            [c.other]
            headers = ["native/other.h"]
            defines = ["CODEC_WIDE=0"]
            sources = ["native/other.c"]
            ''')
        self.write('native/include/codec_config.h', '#define CODEC_SCALE 10\n')
        # A macro-dependent prototype: the import must see CODEC_WIDE=1.
        self.write('native/codec.h', '''\
            #include <codec_config.h>
            #if CODEC_WIDE
            long codec_a(long x);
            #else
            #error codec.h needs CODEC_WIDE
            #endif
            int codec_b(int x);
            ''')
        self.write('native/a/util.c', '#include "../codec.h"\nlong codec_a(long x) { return x * CODEC_SCALE; }\n')
        self.write('native/b/util.c', '#include "../codec.h"\n#ifndef CODEC_FLAG\n#error flag\n#endif\nint codec_b(int x) { return x + 1; }\n')
        # The same macro name with another value never leaks between sections.
        self.write('native/other.h', '#if CODEC_WIDE\n#error leaked define\n#endif\nint other(void);\n')
        self.write('native/other.c', '#if CODEC_WIDE\n#error leaked define\n#endif\nint other(void) { return 100; }\n')
        self.write('src/main.fl', '''\
            import c/codec
            import c/other
            import flint/io
            @native_only pub fn main() -> Nil {
              io.println_int(unsafe { codec.codec_a(4) } + unsafe { codec.codec_b(1) } + unsafe { other.other() })
            }
            ''')
        # check imports declarations without compiling implementations.
        self.write('native/b/util.c', 'this is not C\n')
        self.front('check')
        self.assertFalse((self.project / 'build/probe').exists())
        failed = self.front('build', status=1)
        self.assertIn('util.c', failed.stderr)
        self.write('native/b/util.c', '#include "../codec.h"\n#ifndef CODEC_FLAG\n#error flag\n#endif\nint codec_b(int x) { return x + 1; }\n')
        self.front('build')
        self.assertEqual(self.output(), '142\n')
        # A failed C rebuild leaves the last executable intact and no objects.
        self.write('native/other.c', 'broken\n')
        self.front('build', status=1)
        self.assertEqual(self.output(), '142\n')
        self.assertEqual([p.name for p in (self.project / 'build').iterdir() if p.name.startswith('.front-')], [])

    def test_manifest_rejections(self):
        self.write('native/ok.h', 'int ok(void);\n')
        self.write('native/ok.c', 'int ok(void) { return 7; }\n')
        self.main('lib', 'ok()')
        outside = self.tmp / 'outside.c'
        outside.write_text('int ok(void) { return 8; }\n')
        (self.project / 'native/escape.c').symlink_to(outside)
        (self.project / 'native/alias.c').symlink_to(self.project / 'native/ok.c')
        cases = [
            ('sources = ["/tmp/x.c"]', "flint.toml:4:1: invalid C path '/tmp/x.c'"),
            ('sources = ["native/../native/ok.c"]', "invalid C path 'native/../native/ok.c'"),
            ('sources = ["native/ok.h"]', "must be a .c file"),
            ('sources = ["native/ok.c", "native/ok.c"]', "duplicate C path 'native/ok.c'"),
            ('sources = ["native/escape.c"]', "C source 'native/escape.c' resolves outside the project"),
            ('sources = ["native/ok.c", "native/alias.c"]', "duplicate C source"),
            ('sources = ["native/missing.c"]', "C source 'native/missing.c' not found"),
            ('include_dirs = ["native/ok.c"]', "is not a directory"),
            ('include_dirs = ["../"]', "invalid C path"),
            ('defines = ["1BAD"]', "invalid C define '1BAD'"),
            ('defines = ["A=1", "A=2"]', "duplicate C define 'A'"),
            ('min_version = "1.0"', "flint.toml:4:1: min_version requires pkg_config"),
            ('provider = "bundled"', "provider requires [c.lib.bundled]"),
            ('sources = [\n  "native/ok.c",', "unterminated array"),
            ('pkg_config = "-static"', "invalid pkg-config module"),
            ('colour = "red"', "unknown or duplicate key 'colour'"),
        ]
        for line, message in cases:
            with self.subTest(line=line):
                self.write('flint.toml', f'name = "probe"\n[c.lib]\nheaders = ["native/ok.h"]\n{line}\n')
                self.assertIn(message, self.front('check', status=1).stderr)
        self.write('flint.toml', 'name = "probe"\n[c.lib]\nheaders = ["native/ok.h"]\nsources = ["native/ok.c"]\n')
        self.front('build')
        self.assertEqual(self.output(), '7\n')
        # New recipes have no --lib or musl rules yet: reject before discovery.
        self.write('src/api.fl', 'pub fn seven() -> Int { 7 }\n')
        self.assertIn('--lib builds do not support', self.front('build', '--lib', status=1).stderr)
        self.assertIn('aarch64-linux-musl builds do not support',
                      self.front('build', '--release', '--target', 'aarch64-linux-musl', status=1).stderr)

    def test_watch_source_edit(self):
        self.write('flint.toml', 'name = "probe"\n[c.lib]\nheaders = ["native/ok.h"]\nsources = ["native/ok.c"]\n')
        self.write('native/ok.h', 'int ok(void);\n')
        self.write('native/ok.c', 'int ok(void) { return 7; }\n')
        self.main('lib', 'ok()')
        watch = subprocess.Popen([FRONT, 'watch'], cwd=self.project, stdout=subprocess.DEVNULL,
                                 stderr=subprocess.PIPE, text=True, env=self.env)
        watchdog = threading.Timer(90, watch.kill)
        watchdog.start()
        try:
            self.assertIn('built:', watch.stderr.readline())
            self.assertEqual(self.output(), '7\n')
            # A .c body edit alone reaches the next slow poll.
            self.write('native/ok.c', 'int ok(void) { return 9; }\n')
            self.assertIn('built:', watch.stderr.readline())
            self.assertEqual(self.output(), '9\n')
            # A failed C build keeps the last executable.
            self.write('native/ok.c', 'broken\n')
            self.assertNotIn('built:', watch.stderr.readline())
            self.assertEqual(self.output(), '9\n')
        finally:
            watchdog.cancel()
            watch.kill()
            watch.wait()
            watch.stderr.close()

    # Phase 2 ----------------------------------------------------------------

    def test_installed_sqlite(self):
        self.write('flint.toml', 'name = "probe"\n[c.sqlite]\nheaders = ["sqlite3.h"]\npkg_config = "sqlite3"\nmin_version = "3.35.0"\n')
        # A project-root header must not replace the installed one.
        self.write('sqlite3.h', '#error project header shadowed the installed sqlite3.h\n')
        self.main('sqlite', 'sqlite3_libversion_number() / 1000000')
        p = self.front('run', '--verbose')
        self.assertEqual(p.stdout, '3\n')
        self.assertIn('c/sqlite uses pkg-config sqlite3 (found 3.', p.stderr)
        self.assertIn('+ pkg-config --atleast-version=3.35.0 sqlite3\n+ pkg-config --cflags sqlite3\n+ pkg-config --libs sqlite3', p.stderr)
        needed = subprocess.run(['readelf', '-d', self.project / 'build/probe'], capture_output=True, text=True).stdout
        self.assertIn('libsqlite3.so', needed)
        self.write('flint.toml', 'name = "probe"\n[c.sqlite]\nheaders = ["sqlite3.h"]\npkg_config = "sqlite3"\nmin_version = "99.0"\n')
        self.assertIn("flint.toml:5:1: pkg-config module 'sqlite3' for [c.sqlite] is older than 99.0 (found 3.",
                      self.front('check', status=1).stderr)
        self.write('flint.toml', 'name = "probe"\n[c.sqlite]\nheaders = ["sqlite3.h"]\npkg_config = "nosuch"\nmin_version = "1"\n')
        self.assertIn("flint.toml:4:1: pkg-config module 'nosuch' for [c.sqlite] not found", self.front('check', status=1).stderr)

    def test_lookup_needs_an_implementation(self):
        example = Path(__file__).resolve().parents[1] / 'examples/lookup'
        shutil.copytree(example / 'src', self.project / 'src', dirs_exist_ok=True)
        self.write('flint.toml', 'name = "probe"\n[c.sqlite]\nheaders = ["sqlite3.h"]\npkg_config = "sqlite3"\n')
        self.front('check')
        self.write('flint.toml', 'name = "probe"\n[c.sqlite]\nheaders = ["sqlite3.h"]\n')
        self.assertIn('flint/lookup requires an SQLite implementation', self.front('check', status=1).stderr)

    def test_custom_pc_and_environment(self):
        pc = self.installed()
        self.write('flint.toml', 'name = "probe"\n[c.answer]\nheaders = ["answer.h"]\npkg_config = "answer"\nlink = ["m", "m"]\n')
        self.main('answer', 'answer()')
        log = self.tmp / 'log'
        wrappers = {}
        for name, real in (('pkg', 'pkg-config'), ('cc', 'cc'), ('clang', 'clang')):
            script = self.tmp / f'{name}-wrapper'
            script.write_text(f'#!/bin/sh\necho "{name} $*" >> "{log}"\nexec {real} "$@"\n')
            script.chmod(0o755)
            wrappers[name] = str(script)
        env = {'PKG_CONFIG_PATH': pc, 'PKG_CONFIG': wrappers['pkg'], 'CC': wrappers['cc'], 'CLANG': wrappers['clang'],
               'CFLAGS': "-O1 '-DQUOTED=a b'", 'LDFLAGS': '-Wl,-O1 -Wl,--as-needed'}
        p = self.front('build', '--verbose', env=env)
        self.assertEqual(self.output(), '1\n')
        calls = log.read_text()
        self.assertIn('pkg --cflags answer', calls)
        # Escaped spaces survive splitting, and explicit links follow pkg-config's.
        self.assertIn("'-I" + pc.removesuffix('/lib/pkgconfig') + "/include'", p.stderr)
        self.assertRegex(p.stderr, r"-lanswer -lm -lm")
        self.assertRegex(calls, r'(?m)^cc -Wl,-O1 -Wl,--as-needed -pie')
        # CFLAGS reach C passes but never the LLVM IR compile.
        ir = [line for line in calls.splitlines() if 'program.ll ' in line and line.startswith('clang')]
        self.assertTrue(ir, calls)
        self.assertNotIn('QUOTED', ir[0])
        self.assertIn('-DQUOTED=a b', calls)

    def test_rejected_flags(self):
        pc = self.installed()
        self.write('flint.toml', 'name = "probe"\n[c.answer]\nheaders = ["answer.h"]\npkg_config = "answer"\n')
        self.main('answer', 'answer()')
        env = {'PKG_CONFIG_PATH': pc}
        for var, value, message in [
            ('CFLAGS', '-m32', "CFLAGS contains unsupported argument '-m32'"),
            ('CPPFLAGS', '-funsigned-char', "unsupported argument '-funsigned-char'"),
            ('CFLAGS', '@flags.rsp', "unsupported argument '@flags.rsp'"),
            ('CFLAGS', '-fplugin=x.so', "unsupported argument '-fplugin=x.so'"),
            ('LDFLAGS', '-shared', "LDFLAGS contains unsupported argument '-shared'"),
            ('CFLAGS', '"-O2', 'unterminated quote'),
            ('CC', 'cc -m32', 'CC must name one program'),
        ]:
            with self.subTest(var=var, value=value):
                self.assertIn(message, self.front('build', env={**env, var: value}, status=1).stderr)
        # A driver can change the ABI behind any flag: check its macros.
        clang = self.tmp / 'clang32'
        clang.write_text('#!/bin/sh\nexec clang -funsigned-char "$@"\n')
        clang.chmod(0o755)
        self.assertIn('expected signed plain char', self.front('check', env={**env, 'CLANG': str(clang)}, status=1).stderr)
        # Installed metadata may not load plugins or name response files.
        pcdir = Path(pc)
        for flags in ('-fplugin=evil.so', '@evil.rsp', '-include evil.h'):
            with self.subTest(flags=flags):
                (pcdir / 'answer.pc').write_text(f'Name: answer\nDescription: x\nVersion: 1\nCflags: {flags}\nLibs:\n')
                stderr = self.front('check', env=env, status=1).stderr
                self.assertIn("pkg-config module 'answer' for [c.answer]", stderr)

    # Phase 3 ----------------------------------------------------------------

    def replaceable(self, provider=''):
        self.write('flint.toml', f'''\
            name = "probe"

            [c.answer]
            headers = ["answer.h"]
            pkg_config = "answer"
            min_version = "2.0"
            {provider}

            [c.answer.bundled]
            sources = ["vendor/answer/answer.c"]
            include_dirs = ["vendor/answer"]
            defines = ["ANSWER_BUNDLED=2"]
            link = ["m"]
            ''')
        self.main('answer', 'answer()')

    def test_bundled_provider(self):
        pc = self.installed()
        self.bundle()
        env = {'PKG_CONFIG_PATH': pc}
        self.replaceable()
        p = self.front('build', '--verbose', env=env)
        self.assertIn('c/answer provider system (default)', p.stderr)
        self.assertEqual(self.output(), '1\n')
        self.front('build', '--c-provider', 'answer=bundled', env=env)
        self.assertEqual(self.output(), '2\n')
        # A manifest default; the bundled recipe never runs the discovery tool.
        self.replaceable('provider = "bundled"')
        failing = self.tmp / 'failing-pkg-config'
        failing.write_text('#!/bin/sh\necho called >&2\nexit 1\n')
        failing.chmod(0o755)
        p = self.front('run', '--verbose', env={**env, 'PKG_CONFIG': str(failing)})
        self.assertEqual(p.stdout, '2\n')
        self.assertIn('c/answer provider bundled (manifest provider)', p.stderr)
        self.assertNotIn('called', p.stderr)
        # Never fall back: a failed installed lookup stays an error.
        self.assertIn('not found', self.front('check', '--system-libs', env={'PKG_CONFIG_PATH': ''}, status=1).stderr)
        # Delete vendor/ and force installed libraries without editing anything.
        shutil.rmtree(self.project / 'vendor')
        self.assertIn("C source 'vendor/answer/answer.c' not found", self.front('build', env=env, status=1).stderr)
        p = self.front('build', '--system-libs', '--verbose', env=env)
        self.assertIn('c/answer provider system (--system-libs)', p.stderr)
        self.assertEqual(self.output(), '1\n')
        self.front('check', '--c-provider', 'answer=system', env=env)

    def test_provider_rejections(self):
        self.bundle()
        self.replaceable()
        self.write('flint.toml', self.project.joinpath('flint.toml').read_text()
                   + '\n[c.fixed]\nheaders = ["vendor/answer/answer.h"]\n')
        for args, message in [
            (('--system-libs', '--c-provider', 'answer=bundled'), '--system-libs conflicts with --c-provider answer=bundled'),
            (('--c-provider', 'nope=system'), "unknown C module 'nope'"),
            (('--c-provider', 'fixed=bundled'), '[c.fixed] is fixed project code'),
            (('--c-provider', 'answer=system', '--c-provider', 'answer=bundled'), 'names answer more than once'),
        ]:
            with self.subTest(args=args):
                self.assertIn(message, self.front('check', *args, status=1).stderr)
        self.assertIn('invalid arguments', self.front('check', '--c-provider', 'answer=other', status=2).stderr)
        for text, message in [
            ('[c.answer]\nheaders = ["a.h"]\nsources = ["a.c"]\n[c.answer.bundled]\nsources = ["b.c"]\n', 'cannot list sources'),
            ('[c.answer]\nheaders = ["a.h"]\ninclude_dirs = ["inc"]\n[c.answer.bundled]\nsources = ["b.c"]\n', 'cannot list include_dirs'),
            ('[c.answer]\nheaders = ["a.h"]\n[c.answer.bundled]\ndefines = ["X"]\n', 'requires sources or include_dirs'),
            ('[c.answer]\nheaders = ["a.h"]\n[c.answer.bundled]\nheaders = ["b.h"]\n', "unknown or duplicate key 'headers'"),
            ('[c.answer.bundled]\nsources = ["b.c"]\n', 'requires an earlier [c.answer]'),
            ('[c.answer]\nheaders = ["a.h"]\nprovider = "vendor"\n', 'provider must be'),
            # Selecting bundled code while another section wants the installed module.
            ('[c.answer]\nheaders = ["a.h"]\npkg_config = "answer"\nprovider = "bundled"\n[c.answer.bundled]\ninclude_dirs = ["vendor"]\n'
             '[c.other]\nheaders = ["b.h"]\npkg_config = "answer"\n', "flint.toml:10:1: [c.other] requests installed pkg-config module 'answer'"),
        ]:
            with self.subTest(text=text):
                self.write('flint.toml', 'name = "probe"\n' + text)
                self.assertIn(message, self.front('check', status=1).stderr)


if __name__ == '__main__':
    unittest.main(argv=[sys.argv[0]])
