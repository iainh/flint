"""C dependencies in flint.toml: local sources, pkg-config discovery and
replaceable bundles (proposals/c-dependencies.md, phases 1 to 3).
Run with python3 tests/c_deps.py path/to/flint."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest

FLINT = None
BASE_ENV = {k: v for k, v in os.environ.items()
            if k not in ('CLANG', 'CC', 'CPPFLAGS', 'CFLAGS', 'LDFLAGS', 'PKG_CONFIG', 'PKG_CONFIG_PATH')}
HAVE_SQLITE = subprocess.run(['pkg-config', '--exists', 'sqlite3']).returncode == 0
PRINT_INT = 'import flint/io\n'


def dedent(text):
    return textwrap.dedent(text).lstrip('\n')


class Project(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        # A space in every path checks argument quoting end to end.
        self.root = Path(tmp.name) / 'my project'
        (self.root / 'src').mkdir(parents=True)
        self.outside = Path(tmp.name)

    def write(self, path, text):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(dedent(text))
        return target

    def flint(self, *args, status=0, env=None, input=None):
        result = subprocess.run([FLINT, *args], cwd=self.root, text=True, capture_output=True,
                                env={**BASE_ENV, **(env or {})}, input=input, timeout=120)
        self.assertEqual(result.returncode, status, f'{args}\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}')
        return result

    def fails(self, *args, message, env=None):
        stderr = self.flint(*args, '--format', 'compact', status=1, env=env).stderr
        self.assertIn(message, stderr)
        return stderr

    def exe(self, name='probe', env=None):
        return subprocess.run([self.root / 'build' / name], text=True, capture_output=True,
                              env={**BASE_ENV, **(env or {})}, timeout=30).stdout

    def needed(self, name='probe'):
        out = subprocess.run(['readelf', '-d', self.root / 'build' / name], text=True, capture_output=True, check=True).stdout
        return [line.split('[')[1].rstrip(']') for line in out.splitlines() if '(NEEDED)' in line]

    def watch(self, *args, env=None):
        return Watcher(self, [FLINT, 'watch', *args], cwd=self.root, env={**BASE_ENV, **(env or {})})

    def main(self, body, imports=('c/api',)):
        lines = ''.join(f'import {name}\n' for name in imports)
        self.write('src/main.fl', f'{lines}import flint/io\n@native_only @no_suspend\npub fn main() -> Nil {{\n{body}\n}}\n')


class Watcher:
    """Collect watch output on a thread; poll for conditions with a deadline."""

    def __init__(self, test, argv, **kwargs):
        import threading
        self.test = test
        self.log = []
        self.proc = subprocess.Popen(argv, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, **kwargs)
        test.addCleanup(self.stop)
        self.thread = threading.Thread(target=lambda: self.log.extend(iter(self.proc.stderr.readline, '')), daemon=True)
        self.thread.start()

    def stop(self):
        self.proc.kill()
        self.proc.wait()

    def text(self):
        return ''.join(self.log)

    def until(self, predicate, what):
        deadline = time.time() + 30
        while time.time() < deadline:
            if predicate():
                return
            time.sleep(0.1)
        self.test.fail(f'timed out waiting for {what}:\n{self.text()}')

    def saw(self, message, count=1):
        self.until(lambda: self.text().count(message) >= count, repr(message))


class LocalSources(Project):
    def setUp(self):
        super().setUp()
        self.write('flint.toml', '''
            name = "probe"

            # The codec reads its header through an include directory.
            [c.api]
            headers = ["api.h"]
            include_dirs = ["native/include"]
            defines = ["CODEC_WIDE=1", "GREETING"]
            sources = [
                "native/encode/codec.c",
                "native/decode/codec.c", # Same basename, different directory.
            ]
        ''')
        # A macro-dependent prototype: without CODEC_WIDE the adapter would
        # narrow its argument to unsigned char.
        self.write('native/include/api.h', '''
            #ifndef GREETING
            #error defines must reach the header import
            #endif
            #if CODEC_WIDE == 1
            long long encode(long long value);
            #else
            unsigned char encode(unsigned char value);
            #endif
            int decode(int value);
        ''')
        self.write('native/encode/codec.c', '''
            #include <api.h>
            #include "shift.h"
            long long encode(long long value) { return value + SHIFT; }
        ''')
        self.write('native/encode/shift.h', '#define SHIFT 1\n')
        self.write('native/decode/codec.c', '''
            #include <api.h>
            int decode(int value) { return value * 2; }
        ''')
        self.main('  io.println_int(unsafe { api.encode(300) })\n  io.println_int(unsafe { api.decode(21) })')

    def test_sources_include_dirs_and_defines(self):
        for flags in ([], ['--release']):
            self.flint('build', *flags)
            self.assertEqual(self.exe(), '301\n42\n')
        self.write('flint.toml', (self.root / 'flint.toml').read_text().replace('CODEC_WIDE=1', 'CODEC_WIDE=0'))
        # The narrower prototype now applies to the import and the adapter.
        self.write('native/encode/codec.c', '#include <api.h>\nunsigned char encode(unsigned char v) { return v + 1; }\n')
        self.flint('build')
        self.assertEqual(self.exe(), '45\n42\n')

    def test_check_imports_without_compiling(self):
        self.write('native/decode/codec.c', 'this is not C\n')
        verbose = self.flint('check', '--verbose').stderr
        self.assertNotIn(' -c native/', verbose)
        self.assertNotIn('-pie', verbose)
        self.assertFalse((self.root / 'build').exists())
        (self.root / 'native/decode/codec.c').unlink()
        self.fails('check', message="flint.toml:8:1: cannot read C source 'native/decode/codec.c'")

    def test_failed_c_build_keeps_last_executable(self):
        self.flint('build')
        self.write('native/decode/codec.c', 'int decode(int value) { return value * ; }\n')
        stderr = self.fails('build', message='cannot compile native/decode/codec.c for [c.api]')
        self.assertIn('flint.toml:8:1:', stderr)
        self.assertIn('expected expression', stderr)
        self.assertEqual(self.exe(), '301\n42\n')
        self.assertEqual([p.name for p in (self.root / 'build').iterdir() if p.name.startswith('.flint-') and p.name != '.flint-cache'], [])

    def test_body_edit_keeps_declarations(self):
        self.flint('build')
        self.write('native/decode/codec.c', '#include <api.h>\nint decode(int value) { return value * 3; }\n')
        verbose = self.flint('build', '--verbose').stderr
        self.assertNotIn('-ast-dump=json', verbose)
        self.assertEqual(self.exe(), '301\n63\n')
        # A header edit changes the transcript and imports again.
        self.write('native/include/api.h', (self.root / 'native/include/api.h').read_text() + 'int extra(void);\n')
        self.assertIn('-ast-dump=json', self.flint('build', '--verbose').stderr)

    def test_unsupported_modes_reject_recipes_before_discovery(self):
        self.fails('build', '--lib', message='flint.toml:8:1: [c.api] sources is not supported with --lib')
        self.fails('build', '--release', '--target', 'aarch64-linux-musl', message='[c.api] sources is not supported for aarch64-linux-musl')


    def test_input_drift_blocks_publication(self):
        self.flint('build')
        marker = self.outside / 'edited'
        clang = self.outside / 'drifting-clang'
        # Edit a header that only a C source includes while that source compiles.
        clang.write_text(dedent(f'''
            #!/bin/sh
            clang "$@"; status=$?
            case "$*" in *" -MD "*) if [ ! -e "{marker}" ]; then touch "{marker}"; echo '#define SHIFT 2' > native/encode/shift.h; fi ;; esac
            exit $status
        '''))
        clang.chmod(0o755)
        self.write('native/decode/codec.c', '#include <api.h>\nint decode(int value) { return value * 4; }\n')
        self.fails('build', env={'CLANG': str(clang)}, message='SourcesChangedDuringBuild')
        self.assertEqual(self.exe(), '301\n42\n')
        self.flint('build', env={'CLANG': str(clang)})
        self.assertEqual(self.exe(), '302\n84\n')

    def test_editor_checks_without_compiling(self):
        self.write('native/decode/codec.c', 'not C\n')
        report = self.flint('editor', input='{}\n').stdout
        self.assertIn('"ok":true', report)


class ConflictingMacros(Project):
    def test_definitions_stay_in_their_section(self):
        self.write('flint.toml', '''
            name = "probe"
            [c.left]
            headers = ["left/api.h"]
            sources = ["left/api.c"]
            defines = ["MODE=1", "LEFT_ONLY"]
            [c.right]
            headers = ["right/api.h"]
            sources = ["right/api.c"]
            defines = ["MODE=2"]
        ''')
        for side, name in (('left', 'left_mode'), ('right', 'right_mode')):
            guard = '#ifdef LEFT_ONLY\n#error leaked definition\n#endif\n' if side == 'right' else ''
            self.write(f'{side}/api.h', f'{guard}int {name}(void);\n')
            self.write(f'{side}/api.c', f'#include "api.h"\n{guard}int {name}(void) {{ return MODE; }}\n')
        self.main('  io.println_int(unsafe { left.left_mode() } * 10 + unsafe { right.right_mode() })', ('c/left', 'c/right'))
        self.flint('build')
        self.assertEqual(self.exe(), '12\n')


class ManifestErrors(Project):
    def manifest(self, section):
        self.write('flint.toml', 'name = "probe"\n[c.api]\nheaders = ["api.h"]\n' + dedent(section))

    def test_syntax(self):
        self.write('api.h', 'int f(void);\n')
        self.write('a.c', 'int f(void) { return 1; }\n')
        self.main('  io.println_int(unsafe { api.f() })')
        for section, message in (
            ('sources = ["/abs/a.c"]', "flint.toml:4:1: C path '/abs/a.c' must be relative to flint.toml"),
            ('sources = ["../a.c"]', "flint.toml:4:1: C path '../a.c' leaves the project"),
            ('sources = ["a.h"]', "C source 'a.h' must name a .c file"),
            ('sources = ["*.c"]', "invalid C path '*.c'"),
            ('sources = ["a.c", "./a.c"]', "flint.toml:4:1: duplicate C source './a.c'"),
            ('sources = ["a.c",\n  "b.c"', 'flint.toml:4:1: unterminated array'),
            ('sources = [,]', 'expected quoted string'),
            ('sources = ["a.c" "b.c"]', "expected ',' or ']'"),
            ('defines = ["1X"]', "invalid C macro name in '1X'"),
            ('defines = ["A=1", "A"]', "duplicate C macro 'A'"),
            ('defines = ["-DX"]', 'invalid C dependency'),
            ('include_dirs = ["inc/"]', "invalid C path 'inc/'"),
            ('min_version = "1.0"', 'flint.toml:4:1: min_version requires pkg_config in [c.api]'),
            ('provider = "bundled"', 'flint.toml:4:1: provider requires [c.api.bundled]'),
            ('pkg_config = "-lfoo"', 'invalid C dependency'),
            ('sources = ["a.c"]\nsources = ["a.c"]', "flint.toml:5:1: unknown or duplicate key 'sources'"),
            ('[c.api.bundled]\nlink = ["m"]', 'flint.toml:4:1: [c.api.bundled] requires sources or include_dirs'),
            ('[c.other.bundled]\nsources = ["a.c"]', '[c.other.bundled] requires a preceding [c.other]'),
            ('[c.api.bundled]\npkg_config = "x"', "unknown or duplicate key 'pkg_config'"),
            ('sources = ["a.c"]\n[c.api.bundled]\nsources = ["a.c"]', 'flint.toml:4:1: sources belong in [c.api.bundled] for a replaceable module'),
            ('provider = "vendored"', 'provider must be "system" or "bundled"'),
        ):
            with self.subTest(section=section):
                self.manifest(section)
                for command in ('check', 'build'):
                    self.fails(command, message=message)
        # Parsing and cleaning never inspect C files or run tools.
        self.manifest('sources = ["missing.c"] # comment\ndefines = [\n  "A",\n]\n')
        self.flint('clean')
        self.flint('fmt', '--check')

    def test_paths_stay_in_the_project(self):
        self.write('api.h', 'int f(void);\n')
        self.write('a.c', '#include "api.h"\nint f(void) { return 1; }\n')
        self.main('  io.println_int(unsafe { api.f() })')
        (self.outside / 'escape.c').write_text('int f(void) { return 2; }\n')
        (self.root / 'link.c').symlink_to(self.outside / 'escape.c')
        (self.root / 'alias.c').symlink_to('a.c')
        (self.outside / 'inc').mkdir()
        (self.root / 'inc').symlink_to(self.outside / 'inc')
        for section, message in (
            ('sources = ["link.c"]', "flint.toml:4:1: C source 'link.c' resolves outside the project"),
            ('sources = ["a.c", "alias.c"]', "C source 'alias.c' is also listed as 'a.c'"),
            ('sources = ["none.c"]', "cannot read C source 'none.c'"),
            ('sources = ["a.c"]\ninclude_dirs = ["inc"]', "flint.toml:5:1: include directory 'inc' resolves outside the project"),
            ('sources = ["a.c"]\ninclude_dirs = ["a.c"]', "include directory 'a.c' is not a directory"),
        ):
            with self.subTest(section=section):
                self.manifest(section)
                self.fails('check', message=message)
        self.manifest('sources = ["a.c"]')
        self.flint('build')
        self.assertEqual(self.exe(), '1\n')


class Watch(Project):
    def test_source_edits_rebuild_and_failures_keep_the_binary(self):
        self.write('flint.toml', 'name = "probe"\n[c.api]\nheaders = ["api.h"]\nsources = ["impl/api.c"]\n')
        self.write('api.h', 'int value(void);\n')
        self.write('impl/api.c', '#include "../api.h"\n#include "value.h"\nint value(void) { return VALUE; }\n')
        self.write('impl/value.h', '#define VALUE 1\n')
        self.main('  io.println_int(unsafe { api.value() })')
        exe = self.root / 'build/probe'
        watch = self.watch()

        def output(expected):
            watch.until(lambda: exe.exists() and self.exe() == expected, f'output {expected!r}')

        output('1\n')
        # Neither file is a Flint source or a declared header.
        self.write('impl/api.c', '#include "../api.h"\n#include "value.h"\nint value(void) { return VALUE + 1; }\n')
        output('2\n')
        self.write('impl/value.h', '#define VALUE 5\n')
        output('6\n')
        self.write('impl/api.c', 'int value(void) { return ; }\n')
        watch.saw('cannot compile impl/api.c')
        self.assertEqual(self.exe(), '6\n')
        self.write('impl/api.c', 'int value(void) { return 9; }\n')
        output('9\n')


class Fixture(Project):
    """An installed pkg-config module in a prefix with a space in its path."""

    def setUp(self):
        super().setUp()
        self.prefix = self.outside / 'install prefix'
        (self.prefix / 'include/fix').mkdir(parents=True)
        (self.prefix / 'lib/pkgconfig').mkdir(parents=True)
        (self.prefix / 'include/fix/fix.h').write_text('#ifndef FIX_ENABLED\n#error cflags missing\n#endif\nint fix_impl(void);\n')
        src = self.outside / 'fix.c'
        src.write_text('int fix_impl(void) { return 2; }\n')
        subprocess.run(['cc', '-shared', '-fPIC', '-Wl,-soname,libfix.so.1', src, '-o', self.prefix / 'lib/libfix.so.1'], check=True)
        (self.prefix / 'lib/libfix.so').symlink_to('libfix.so.1')
        self.pc('-I${includedir}/fix -DFIX_ENABLED=1', '-L${libdir} -lfix')
        self.env = {'PKG_CONFIG_PATH': str(self.prefix / 'lib/pkgconfig')}
        self.run_env = {'LD_LIBRARY_PATH': str(self.prefix / 'lib')}

    def pc(self, cflags, libs, version='1.4.0'):
        # The .pc file escapes the space; pkg-config prints it escaped.
        escaped = str(self.prefix).replace(' ', '\\ ')
        (self.prefix / 'lib/pkgconfig/fix.pc').write_text(dedent(f'''
            prefix={escaped}
            includedir=${{prefix}}/include
            libdir=${{prefix}}/lib
            Name: fix
            Description: synthetic fixture
            Version: {version}
            Cflags: {cflags}
            Libs: {libs}
        '''))



class Discovery(Fixture):
    def system(self, extra=''):
        self.write('flint.toml', 'name = "probe"\n[c.api]\nheaders = ["fix.h"]\npkg_config = "fix"\nmin_version = "1.2"\n' + dedent(extra))
        self.main('  io.println_int(unsafe { api.fix_impl() })')

    def test_installed_module(self):
        self.system()
        # A project header with the same name must not replace the installed one.
        self.write('fix.h', '#error project root header\n')
        verbose = self.flint('build', '--verbose', env=self.env).stderr
        self.assertEqual(self.exe(env=self.run_env), '2\n')
        self.assertIn('libfix.so.1', self.needed())
        self.assertIn('flint: c.api: pkg-config fix 1.4.0', verbose)
        self.assertIn('flint: run: pkg-config --atleast-version=1.2 fix', verbose)
        self.assertIn(f"'-I{self.prefix}/include/fix' -DFIX_ENABLED=1", verbose)
        self.assertIn(f"'-L{self.prefix}/lib' -lfix", verbose)
        self.assertLess(verbose.index('--cflags fix'), verbose.index('--libs fix'))
        self.flint('build', '--release', env=self.env)
        self.assertEqual(self.exe(env=self.run_env), '2\n')

    def test_missing_old_and_unsupported_metadata(self):
        self.system()
        self.fails('check', message="flint.toml:4:1: pkg-config module 'fix' for [c.api] not found")
        self.pc('-I${includedir}/fix -DFIX_ENABLED=1', '-L${libdir} -lfix', version='1.0')
        self.fails('check', env=self.env, message='flint.toml:5:1: [c.api] requires fix >= 1.2, found 1.0')
        for cflags, libs, arg, query in (
            ('-fplugin=evil.so', '-lfix', '-fplugin=evil.so', '--cflags'),
            ('-I${includedir}/fix', '@response', '@response', '--libs'),
            ('-I${includedir}/fix -m32', '-lfix', '-m32', '--cflags'),
            ('-I${includedir}/fix', '-Wl,-rpath,/opt -lfix', '-Wl,-rpath,/opt', '--libs'),
        ):
            with self.subTest(arg=arg):
                self.pc(cflags, libs)
                self.fails('check', env=self.env, message=f"flint.toml:4:1: ")
                self.assertIn(f"'{arg}' from pkg-config module 'fix' ({query})", self.flint('check', status=1, env=self.env).stderr)
        # Real pkg-config normalizes quoting; a broken tool must not be trusted.
        broken = self.outside / 'broken-pkg-config'
        broken.write_text('#!/bin/sh\ncase "$1" in --cflags) echo \'-I"/open\' ;; --modversion) echo 1.4.0 ;; *) echo ;; esac\n')
        broken.chmod(0o755)
        self.fails('check', env={'PKG_CONFIG': str(broken)}, message="flint.toml:4:1: pkg-config --cflags fix: malformed quoting in '-I\"/open'")

    def test_discovery_drift_blocks_publication(self):
        self.system()
        counter = self.outside / 'calls'
        tool = self.outside / 'drifting-pkg-config'
        # The first resolution sees the original metadata; the recheck before
        # publication sees a changed .pc file.
        tool.write_text(dedent(f'''
            #!/bin/sh
            echo x >> "{counter}"
            if [ "$1" = --cflags ] && [ "$(wc -l < "{counter}")" -gt 4 ]; then echo "$(pkg-config "$@") -DDRIFTED"; exit; fi
            exec pkg-config "$@"
        '''))
        tool.chmod(0o755)
        env = {**self.env, 'PKG_CONFIG': str(tool)}
        self.fails('build', env=env, message='SourcesChangedDuringBuild')
        self.assertFalse((self.root / 'build/probe').exists())
        self.flint('build', env=env)
        self.assertEqual(self.exe(env=self.run_env), '2\n')

    def test_wrapper_owns_its_dependency(self):
        # The wrapper header is a project file; the library header is installed.
        self.write('flint.toml', 'name = "probe"\n[c.api]\nheaders = ["native/wrap.h"]\nsources = ["native/wrap.c"]\npkg_config = "fix"\nlink = ["m"]\n')
        self.write('native/wrap.h', 'int doubled(void);\n')
        self.write('native/wrap.c', '#include <fix.h>\n#include "wrap.h"\nint doubled(void) { return 2 * fix_impl(); }\n')
        self.write('fix.h', '#error project root header\n')
        self.main('  io.println_int(unsafe { api.doubled() })')
        verbose = self.flint('build', '--verbose', env=self.env).stderr
        self.assertEqual(self.exe(env=self.run_env), '4\n')
        link = next(line for line in verbose.splitlines() if ' -pie ' in line)
        # Objects precede libraries; explicit link names follow discovered ones.
        self.assertLess(link.index('wrap.o'), link.index('-lfix'))
        self.assertLess(link.index('-lfix'), link.index('-lm'))

    def test_environment(self):
        self.system()
        self.write('src/main.fl', 'import c/api\nimport flint/io\n@native_only @no_suspend\npub fn main() -> Nil { io.println_int(unsafe { api.fix_impl() } + unsafe { api.from_flags() }) }\n')
        (self.prefix / 'include/fix/fix.h').write_text((self.prefix / 'include/fix/fix.h').read_text() + '#ifdef FROM_CPPFLAGS\nint from_flags(void);\n#endif\n')
        src = self.outside / 'fix.c'
        src.write_text('int fix_impl(void) { return 2; }\nint from_flags(void) { return 40; }\n')
        subprocess.run(['cc', '-shared', '-fPIC', '-Wl,-soname,libfix.so.1', src, '-o', self.prefix / 'lib/libfix.so.1'], check=True)
        logs = self.outside / 'logs'
        logs.mkdir()
        tools = self.outside / 'tool dir'
        tools.mkdir()
        for name, real in (('my-clang', 'clang'), ('my-cc', 'cc'), ('my-pkg-config', 'pkg-config')):
            script = tools / name
            script.write_text(f'#!/bin/sh\necho "$@" >> "{logs}/{name}"\nexec {real} "$@"\n')
            script.chmod(0o755)
        env = {**self.env,
               'CLANG': f"'{tools}/my-clang'",
               'CC': f"'{tools}/my-cc'",
               'PKG_CONFIG': f"'{tools}/my-pkg-config'",
               'CPPFLAGS': "-DFROM_CPPFLAGS '-DQUOTED=a b'",
               'CFLAGS': '-O1 -pipe',
               'LDFLAGS': '-Wl,--as-needed -fuse-ld=bfd'}
        verbose = self.flint('build', '--release', '--verbose', env=env).stderr
        self.assertEqual(self.exe(env=self.run_env), '42\n')
        self.assertIn(f"tool clang: '{tools}/my-clang' (from CLANG)", verbose)
        clang = (logs / 'my-clang').read_text()
        self.assertIn('-DFROM_CPPFLAGS -DQUOTED=a b -O1 -pipe', clang)
        # Release IR compilation uses the driver without C flags.
        ir = [line for line in clang.splitlines() if '-x ir' in line]
        self.assertTrue(ir)
        self.assertTrue(all('-DFROM_CPPFLAGS' not in line for line in ir))
        cc = (logs / 'my-cc').read_text()
        self.assertIn('-pie -Wl,--as-needed -fuse-ld=bfd', cc)
        self.assertIn('--cflags fix', (logs / 'my-pkg-config').read_text())
        # check and the build agree on the environment's declarations.
        self.flint('check', env=env)
        self.fails('check', env=self.env, message="unknown C function 'from_flags'")

    def test_environment_cannot_change_the_abi(self):
        self.system()
        for name, value, message in (
            ('CFLAGS', '-m32', "environment variable CFLAGS: unsupported flag '-m32' (conflicts with Flint's target ABI)"),
            ('CPPFLAGS', '-funsigned-char', "unsupported flag '-funsigned-char'"),
            ('CFLAGS', '--target=i686-linux-gnu', "unsupported flag '--target=i686-linux-gnu'"),
            ('CFLAGS', '@flags.txt', 'response files are not supported'),
            ('CFLAGS', '-fplugin=x.so', 'controls the compiler'),
            ('CFLAGS', '-c', 'changes the output mode'),
            ('LDFLAGS', '-shared', "environment variable LDFLAGS: unsupported flag '-shared' (changes the output mode)"),
            ('CC', 'cc -m32', "environment variable CC: unsupported flag '-m32'"),
            ('CFLAGS', "-DX='open", 'environment variable CFLAGS: malformed quoting'),
        ):
            with self.subTest(name=name, value=value):
                self.fails('check', env={**self.env, name: value}, message=message)
        # A driver that hides an ABI change is caught by the importer's check.
        wrapper = self.outside / 'clang32'
        wrapper.write_text('#!/bin/sh\nexec clang "$@" -funsigned-char\n')
        wrapper.chmod(0o755)
        self.fails('check', env={**self.env, 'CLANG': str(wrapper)}, message='C toolchain overrides change the signedness of plain char')

    def test_watch_refreshes_discovery(self):
        self.system()
        # Watch cannot see the .pc file except by rerunning discovery.
        (self.prefix / 'include/fix/fix.h').write_text('int fix_impl(void);\n#if FIX_ENABLED == 7\nint seven(void);\n#endif\n')
        self.main('  io.println_int(unsafe { api.fix_impl() })')
        watch = self.watch(env=self.env)
        watch.saw('built:')
        self.main('  io.println_int(unsafe { api.seven() })')
        watch.saw("unknown C function 'seven'")
        src = self.outside / 'fix.c'
        src.write_text('int fix_impl(void) { return 2; }\nint seven(void) { return 7; }\n')
        subprocess.run(['cc', '-shared', '-fPIC', '-Wl,-soname,libfix.so.1', src, '-o', self.prefix / 'lib/libfix.so.1'], check=True)
        # Only the .pc output changes.
        self.pc('-I${includedir}/fix -DFIX_ENABLED=7', '-L${libdir} -lfix')
        watch.saw('built:', 2)
        self.assertEqual(self.exe(env=self.run_env), '7\n', watch.text())


@unittest.skipUnless(HAVE_SQLITE, 'requires the sqlite3 pkg-config module')
class InstalledSqlite(Project):
    def test_wrappers_and_lookup(self):
        example = Path(__file__).resolve().parents[1] / 'examples/directory'
        shutil.copytree(example / 'src', self.root / 'src', dirs_exist_ok=True)
        self.write('flint.toml', 'name = "directory"\n[c.sqlite]\nheaders = ["sqlite3.h"]\npkg_config = "sqlite3"\nmin_version = "3.35.0"\n')
        self.write('sqlite3.h', '#error project root header\n')
        for flags in ([], ['--release']):
            self.assertEqual(self.flint('run', *flags, input='7\n').stdout, 'Ada\n')
        self.assertTrue(any(lib.startswith('libsqlite3.so') for lib in self.needed('directory')))
        self.write('flint.toml', 'name = "directory"\n[c.sqlite]\nheaders = ["sqlite3.h"]\nmin_version = "3.35.0"\n')
        self.fails('check', message='min_version requires pkg_config')
        # flint/lookup needs definitions, not a particular link name.
        self.write('src/main.fl', 'import flint/lookup\n@native_only pub fn main() { assert True }\n')
        self.write('flint.toml', 'name = "directory"\n[c.sqlite]\nheaders = ["sqlite3.h"]\ndefines = ["UNUSED_MACRO"]\n')
        self.fails('check', message='flint/lookup requires an SQLite implementation in [c.sqlite]')
        self.write('flint.toml', 'name = "directory"\n[c.sqlite]\nheaders = ["sqlite3.h"]\npkg_config = "sqlite3"\n')
        self.flint('check')


class Bundles(Fixture):
    """The fixture's bundled copy returns 1; the installed library returns 2."""

    def setUp(self):
        super().setUp()
        self.write('flint.toml', '''
            name = "probe"

            [c.api]
            headers = ["fix.h"]
            pkg_config = "fix"
            min_version = "1.2"
            provider = "bundled"

            [c.api.bundled]
            sources = ["vendor/fix/fix.c"]
            include_dirs = ["vendor/fix"]
            defines = ["FIX_ENABLED=1"]
            link = ["m"]
        ''')
        self.write('vendor/fix/fix.h', '#ifndef FIX_ENABLED\n#error bundled defines missing\n#endif\nint fix_impl(void);\n')
        self.write('vendor/fix/fix.c', '#include "fix.h"\nint fix_impl(void) { return 1; }\n')
        self.main('  io.println_int(unsafe { api.fix_impl() })')
        failing = self.outside / 'failing-pkg-config'
        failing.write_text('#!/bin/sh\necho "pkg-config must not run" >&2\nexit 1\n')
        failing.chmod(0o755)
        self.failing = {'PKG_CONFIG': str(failing)}

    def build(self, *flags, env=None):
        return self.flint('build', *flags, env={**self.env, **(env or {})}).stderr

    def test_selection(self):
        verbose = self.flint('build', '--verbose', env=self.failing).stderr
        self.assertIn('flint: c.api: provider bundled (flint.toml provider)', verbose)
        self.assertNotIn('run: ' + self.failing['PKG_CONFIG'], verbose)
        self.assertEqual(self.exe(), '1\n')
        self.assertNotIn('libfix.so.1', self.needed())
        verbose = self.build('--system-libs', '--verbose')
        self.assertIn('flint: c.api: provider system (--system-libs)', verbose)
        self.assertEqual(self.exe(env=self.run_env), '2\n')
        self.assertIn('libfix.so.1', self.needed())
        self.build('--c-provider', 'api=bundled', env=self.failing)
        self.assertEqual(self.exe(), '1\n')
        self.assertIn('provider system (--c-provider)', self.build('--c-provider', 'api=system', '--verbose'))
        self.assertEqual(self.exe(env=self.run_env), '2\n')
        self.flint('build', '--release', env=self.failing)
        self.assertEqual(self.exe(), '1\n')

    def test_distribution_replaces_the_bundle(self):
        self.flint('check', env=self.failing)
        shutil.rmtree(self.root / 'vendor')
        for command in ('check', 'build'):
            self.flint(command, '--system-libs', env=self.env)
        self.assertEqual(self.exe(env=self.run_env), '2\n')
        self.fails('build', env=self.env, message="flint.toml:11:1: cannot read include directory 'vendor/fix'")
        # Restore the bundle and remove the installed fixture: no fallback.
        self.setUp()
        self.fails('build', '--system-libs', message="flint.toml:5:1: pkg-config module 'fix' for [c.api] not found")
        self.flint('build')
        self.assertEqual(self.exe(), '1\n')

    def test_selection_errors(self):
        self.fails('check', '--system-libs', '--c-provider', 'api=bundled', message='--c-provider api=bundled conflicts with --system-libs')
        self.fails('check', '--c-provider', 'api=system', '--c-provider', 'api=bundled', message='--c-provider names api more than once')
        self.fails('check', '--c-provider', 'nope=system', message='--c-provider nope: no [c.nope] in flint.toml')
        self.assertIn('usage:', self.flint('check', '--c-provider', 'api=vendored', status=2).stderr)
        self.assertIn('usage:', self.flint('build', '--c-provider', status=2).stderr)
        text = (self.root / 'flint.toml').read_text()
        self.write('flint.toml', text + '[c.fixed]\nheaders = ["fixed.h"]\ninclude_dirs = ["vendor/fix"]\n')
        self.write('vendor/fix/fixed.h', 'int fixed(void);\n')
        self.fails('check', '--c-provider', 'fixed=bundled', message='--c-provider fixed: [c.fixed] has no [c.fixed.bundled] recipe')
        # --system-libs leaves fixed project code alone.
        self.flint('check', '--system-libs', env=self.env)
        self.write('flint.toml', text + '[c.other]\nheaders = ["fix.h"]\npkg_config = "fix"\n')
        self.fails('check', env=self.env, message="flint.toml:16:1: [c.other] requests installed pkg-config module 'fix' while [c.api] uses its bundled recipe")
        self.flint('check', '--system-libs', env=self.env)

    def test_watch_uses_the_selection(self):
        watch = self.watch('--system-libs', '--verbose', env=self.env)
        watch.saw('built:')
        self.assertIn('provider system (--system-libs)', watch.text())
        self.assertEqual(self.exe(env=self.run_env), '2\n')


AMALGAMATION = os.environ.get('FLINT_SQLITE_AMALGAMATION')


@unittest.skipUnless(HAVE_SQLITE and AMALGAMATION, 'set FLINT_SQLITE_AMALGAMATION to a directory with sqlite3.c and sqlite3.h')
class BundledSqlite(Project):
    def test_wrapper_with_either_provider(self):
        example = Path(__file__).resolve().parents[1] / 'examples/directory'
        shutil.copytree(example / 'src', self.root / 'src', dirs_exist_ok=True)
        vendor = self.root / 'vendor/sqlite'
        vendor.mkdir(parents=True)
        for name in ('sqlite3.c', 'sqlite3.h'):
            shutil.copy(Path(AMALGAMATION) / name, vendor)
        self.write('flint.toml', '''
            name = "directory"
            [c.sqlite]
            headers = ["sqlite3.h"]
            pkg_config = "sqlite3"
            min_version = "3.35.0"
            provider = "bundled"
            [c.sqlite.bundled]
            sources = ["vendor/sqlite/sqlite3.c"]
            include_dirs = ["vendor/sqlite"]
            defines = ["SQLITE_THREADSAFE=1"]
            link = ["m", "pthread", "dl"]
        ''')
        failing = {'PKG_CONFIG': '/bin/false'}
        self.assertEqual(self.flint('run', input='7\n', env=failing).stdout, 'Ada\n')
        self.assertFalse(any(lib.startswith('libsqlite3') for lib in self.needed('directory')))
        shutil.rmtree(self.root / 'vendor')
        self.assertEqual(self.flint('run', '--system-libs', input='7\n').stdout, 'Ada\n')
        self.assertTrue(any(lib.startswith('libsqlite3') for lib in self.needed('directory')))


class Legacy(Project):
    def test_projects_without_c_run_no_probes(self):
        self.write('flint.toml', 'name = "probe"\n')
        self.write('src/main.fl', 'import flint/io\npub fn main() -> Nil { io.println_int(3) }\n')
        verbose = self.flint('build', '--verbose').stderr
        commands = [line for line in verbose.splitlines() if line.startswith('flint: run:')]
        self.assertEqual(len(commands), 1, verbose)
        self.assertIn(' -pie ', commands[0])


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
