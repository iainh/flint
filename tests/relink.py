"""ROADMAP 0.11. Run with python3 tests/relink.py path/to/flint."""

from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


# Only the system GCC/binutils layout supplies the dependency records Flint
# understands. Other drivers still exercise the full-link controls below.
cc = Path(shutil.which('cc')).resolve()
triple = f'{os.uname().machine}-linux-gnu'
version = cc.name.removeprefix(f'{triple}-gcc-')
system_link = unittest.skipUnless(
    version.isdecimal() and int(version) >= 12 and cc.parent == Path('/usr/bin')
    and (Path('/usr/libexec/gcc') / triple / version / 'collect2').exists()
    and Path(shutil.which('ld') or '').resolve() == Path(f'/usr/bin/{triple}-ld.bfd'),
    'link reuse requires system GCC and GNU ld.bfd')


# tests/frontend.py runs this suite with the self-hosted compiler too.
FRONT = Path(sys.argv[1]).name == 'front' if __name__ == '__main__' else False


class Relink(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = Path(tmp.name)
        (self.project / 'flint.toml').write_text('name="probe"\n')
        (self.project / 'src').mkdir()
        self.main = self.project / 'src/main.fl'
        self.main.write_text('import flint/io\npub fn main() -> Nil { io.println_int(17) }\n')
        self.build = self.project / 'build'
        self.exe = self.build / 'probe'
        self.libs = (self.build / 'libprobe.a', self.build / 'libprobe.so')

    def invoke(self, *args, env=None, status=0):
        p = subprocess.run(args, cwd=self.project, input='', capture_output=True,
                           text=True, timeout=30, env=env)
        self.assertEqual(p.returncode, status, f'{args}: {p.stdout!r} {p.stderr!r}')
        return p

    def timed(self, *flags, env=None):
        p = self.invoke(FLINT, 'build', '--timings', *flags, env=env)
        report = dict(line.split('=', 1) for line in p.stderr.splitlines() if '=' in line)
        return int(report['link_ns'])

    @system_link
    def test_executable(self):
        self.assertGreater(self.timed(), 0)
        self.assertEqual(self.timed(), 0)
        self.assertEqual(self.invoke(self.exe).stdout, '17\n')
        old = shutil.copy2(self.exe, self.project / 'old')
        self.main.write_text(self.main.read_text().replace('17', '29'))
        self.assertGreater(self.timed(), 0)
        self.assertEqual(self.invoke(self.exe).stdout, '29\n')
        self.assertEqual(self.timed(), 0)
        self.assertEqual(old.stat().st_size, self.exe.stat().st_size)
        old.replace(self.exe)
        self.assertEqual(self.invoke(FLINT, 'run').stdout, '29\n')
        self.exe.chmod(0o644)
        self.assertGreater(self.timed(), 0)
        self.assertEqual(self.invoke(self.exe).stdout, '29\n')

    @system_link
    def test_library(self):
        self.main.write_text('@export(c, "pick") pub fn pick() -> Int { 17 }')
        header = self.build / 'probe.h'
        self.assertGreater(self.timed('--lib'), 0)
        self.assertEqual(self.timed('--lib'), 0)
        self.assertFalse(header.exists())
        self.timed('--lib', '--header')
        self.assertIn('pick(void)', header.read_text())
        self.assertEqual(self.timed('--lib', '--header'), 0)
        self.main.write_text('@export(c, "next_pick") pub fn pick() -> Int { 29 }')
        self.assertGreater(self.timed('--lib'), 0)
        self.assertEqual(self.timed('--lib'), 0)
        (self.project / 'host.c').write_text(
            '#include "probe.h"\nint main(void) { return next_pick() != 29; }\n')
        for lib in self.libs:
            self.invoke('cc', '-Werror', '-Ibuild', 'host.c', lib, '-o', 'host')
            self.invoke('./host')

    @system_link
    def test_damaged_outputs(self):
        for flags, outputs in [((), (self.exe, self.build / 'program.o')), (('--lib',), self.libs)]:
            if flags:
                self.main.write_text('@export(c, "pick") pub fn pick() -> Int { 17 }')
            self.timed(*flags)
            for path in outputs:
                with self.subTest(path=path.name):
                    stat = path.stat()
                    with path.open('r+b') as f:
                        f.write(b'BAD!')
                    os.utime(path, ns=(stat.st_atime_ns, stat.st_mtime_ns))
                    self.assertGreater(self.timed(*flags), 0)
                    self.assertFalse(path.read_bytes().startswith(b'BAD!'))
                    self.assertEqual(self.timed(*flags), 0)
                    path.unlink()
                    self.assertGreater(self.timed(*flags), 0)
                    self.assertEqual(path.stat().st_size, stat.st_size)
                    self.assertEqual(self.timed(*flags), 0)

    def test_c_dependency(self):
        (self.project / 'flint.toml').write_text('name="probe"\n[c.lib]\nheaders=["api.h"]\n')
        (self.project / 'api.h').write_text('#include "nested.h"\n')
        self.main.write_text('''import c/lib
import flint/io
@native_only @no_suspend
pub fn main() -> Nil { io.println_int(unsafe { lib.convert(97) }) }
''')
        for symbol, expected in [('tolower', '97\n'), ('toupper', '65\n')]:
            (self.project / 'nested.h').write_text(f'int convert(int) __asm__("{symbol}");\n')
            self.assertGreater(self.timed(), 0)
            self.assertEqual(self.invoke(self.exe).stdout, expected)

    def test_c_adapter(self):
        (self.project / 'flint.toml').write_text('name="probe"\n[c.lib]\nheaders=["api.h"]\n')
        # A function named like a generated parameter, declared through a
        # function typedef, and a prototype hidden behind a same-name macro.
        # <fnmatch.h> resolves to the project's copy for prototypes and adapter
        # alike. A project stdint.h must not break the adapter. front still
        # compiles its C runtime from source with the same -I.
        (self.project / 'api.h').write_text('#include <fnmatch.h>\ntypedef int Fn(int);\n'
                                            'Fn p0 __asm__("abs");\n#define p1(x) 0\n')
        (self.project / 'fnmatch.h').write_text('int p1(int) __asm__("toupper");\n')
        if not FRONT:
            (self.project / 'stdint.h').write_text('#error project stdint.h\n')
        self.main.write_text('''import c/lib
import flint/io
@native_only @no_suspend
pub fn main() -> Nil { io.println_int(unsafe { lib.p0(-5) + lib.p1(97) }) }
''')
        self.assertEqual(self.invoke(FLINT, 'run').stdout, '70\n')  # 5 + 'A'

    def test_c_bit_size(self):
        # Pattern sizes allow names but not calls, so a C function can only
        # appear there as a value. The boundary must still see it, even after
        # another call registers it.
        (self.project / 'flint.toml').write_text('name="probe"\n[c.lib]\nheaders=["api.h"]\n')
        (self.project / 'api.h').write_text('int width(int) __asm__("abs");\n')
        self.main.write_text('''import c/lib
import flint/io
fn take(bits: BitArray) -> Int { case bits { <<x:size(lib.width), _:bits>> -> x _ -> 0 } }
@native_only @no_suspend
pub fn main() -> Nil { io.println_int(take(<<42, 1>>) + unsafe { lib.width(-8) }) }
''')
        self.assertIn("raw C function 'lib.width' requires a direct call in unsafe",
                      self.invoke(FLINT, 'build', status=1).stderr)

    @unittest.skipUnless(FRONT, 'only the self-hosted compiler imports C members unqualified')
    def test_c_shadowed_member(self):
        (self.project / 'flint.toml').write_text('name="probe"\n[c.lib]\nheaders=["api.h"]\n')
        (self.project / 'api.h').write_text('int convert(int) __asm__("toupper");\n')
        source = '''import c/lib.{convert}
import flint/io
fn param(convert: Int) -> Int { convert }
fn bound() -> Int { let convert = fn(x) { x + 1 } convert(1) }
fn matched(x: Result(Int, Int)) -> Int { case x { Ok(convert) -> convert Error(_) -> 0 } }
fn sized(bits: BitArray) -> Int { case bits { <<convert, x:size(convert)>> -> x _ -> 0 } }
@native_only @no_suspend
pub fn main() -> Nil {
  io.println_int(param(1) + bound() + matched(Ok(3)) + sized(<<8, 4>>) + unsafe { convert(97) })
}
'''
        self.main.write_text(source)
        self.assertEqual(self.invoke(FLINT, 'run').stdout, '75\n')  # 1 + 2 + 3 + 4 + 'A'
        self.main.write_text(source.replace('fn param(convert: Int) -> Int { convert }',
                                            'fn param(x: Int) -> Int { convert(x) }'))
        self.assertIn("raw C function 'convert' requires a direct call in unsafe",
                      self.invoke(FLINT, 'build', status=1).stderr)

    def test_custom_cc(self):
        wrapper = self.project / 'cc'
        env = dict(os.environ, PATH=f'{self.project}:{os.environ["PATH"]}')
        for flags in [(), ('--lib',)]:
            if flags:
                self.main.write_text('@export(c, "pick") pub fn pick() -> Int { 17 }')
            self.timed(*flags)
            wrapper.write_text(f'#!/bin/sh\nexec "{shutil.which("cc")}" "$@"\n')
            wrapper.chmod(0o755)
            self.assertGreater(self.timed(*flags, env=env), 0)
            self.assertGreater(self.timed(*flags, env=env), 0)
            wrapper.write_text('#!/bin/sh\nexit 1\n')
            p = self.invoke(FLINT, 'build' if flags else 'run', *flags, env=env, status=1)
            self.assertIn('LinkFailed', p.stderr)
            self.assertEqual(p.stdout, '')

    @system_link
    def test_concurrent_run(self):
        # Keep the source revision fixed. The other driver publishes a valid
        # but distinguishable executable at the same path as the normal one.
        (self.project / 'other.c').write_text('#include <stdio.h>\nint main(void) { puts("other"); }')
        self.invoke('cc', '-o', 'other', 'other.c')
        wrapper = self.project / 'cc'
        wrapper.write_text('''#!/bin/sh
while [ "$#" -gt 1 ]; do
    if [ "$1" = -o ]; then exec cp other "$2"; fi
    shift
done
exit 1
''')
        wrapper.chmod(0o755)
        env = dict(os.environ, PATH=f'{self.project}:{os.environ["PATH"]}')
        self.timed()
        self.assertEqual(self.timed(), 0)
        with ThreadPoolExecutor(max_workers=6) as pool:
            runs = [pool.submit(self.invoke, FLINT, 'run', env=driver)
                    for driver in (None, env, None) * 6]
            for i, run in enumerate(runs):
                self.assertEqual(run.result().stdout, 'other\n' if i % 3 == 1 else '17\n')
        self.assertEqual(self.invoke(FLINT, 'run').stdout, '17\n')
        self.assertEqual(self.timed(), 0)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
