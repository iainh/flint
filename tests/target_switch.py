"""ROADMAP 0.6. Run with python3 tests/target_switch.py path/to/flint."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from arm64 import RUNNER

TARGET = 'aarch64-linux-musl'
ARM = ('--target', TARGET)
# As in tests/directory.py:test_uppercase_import, the C name stays the same
# while Clang's assembler label selects the symbol Flint must actually call.
HEADER = '''#include <features.h>
#if defined(__aarch64__) && !defined(__GLIBC__)
int convert(int) __asm__("toupper");
#else
int convert(int) __asm__("tolower");
#endif
'''


class TargetSwitch(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = Path(tmp.name)
        self.host = self.project / 'build'
        self.arm = self.host / TARGET / 'release'
        self.manifest = self.project / 'flint.toml'
        self.manifest.write_text('name="probe"\n[c.lib]\nheaders=["api.h"]\n')
        self.header = self.project / 'api.h'
        self.header.write_text(HEADER)
        (self.project / 'src').mkdir()
        (self.project / 'src/main.fl').write_text('''import c/lib
import flint/io
@native_only @no_suspend
pub fn main() -> Nil { io.println_int(unsafe { lib.convert(97) }) }
''')

    def invoke(self, *args, status=0):
        p = subprocess.run(args, cwd=self.project, input='', capture_output=True,
                           encoding='utf-8', timeout=180, env={**os.environ, 'LC_ALL': 'C'})
        self.assertEqual(p.returncode, status, f'{args}: {p.stdout!r} {p.stderr!r}')
        return p.stdout, p.stderr

    def build(self, *flags):
        _, stderr = self.invoke(FLINT, 'build', *flags, '--timings')
        return dict(line.split('=', 1) for line in stderr.splitlines() if '=' in line)

    def check_outputs(self, directory):
        exe = directory / 'probe'
        machine = 'AArch64' if directory == self.arm or not RUNNER else 'Advanced Micro Devices X86-64'
        for path in (exe, directory / 'program.o'):
            header, _ = self.invoke('readelf', '-h', path)
            self.assertRegex(header, r'Machine:\s+' + machine)
        if directory == self.arm:
            # ELF gABI ch. 5: PT_INTERP names the loader, DT_NEEDED a dependency.
            info, _ = self.invoke('readelf', '-l', '-d', exe)
            self.assertNotIn('INTERP', info)
            self.assertNotIn('NEEDED', info)
            self.assertEqual(self.invoke(*RUNNER, exe), ('65\n', ''))
        else:
            self.assertEqual(self.invoke(exe), ('97\n', ''))

    def test_switch(self):
        cold = self.build()
        self.assertIn('fl_main', cold['checked'])
        self.assertIn('fl_main', cold['generated'])
        self.check_outputs(self.host)
        self.build('--release')
        self.check_outputs(self.host)
        self.build('--release', *ARM)
        self.check_outputs(self.arm)
        self.check_outputs(self.host)
        # DESIGN §13: release can reuse checks, but LLVM optimizes the whole
        # module. Only the native backend can reuse individual fragments.
        self.assertEqual(self.build(*ARM, '--release')['checked'], '')
        self.check_outputs(self.arm)
        warm = self.build()
        self.assertEqual(warm['checked'], '')
        self.assertEqual(warm['generated'], '')
        self.check_outputs(self.host)
        self.check_outputs(self.arm)

    def test_failed_cross_link(self):
        self.build('--release', *ARM)
        outputs = [self.arm / 'probe', self.arm / 'program.o']
        before = [(p.stat().st_ino, p.read_bytes()) for p in outputs]
        self.header.write_text(HEADER.replace('toupper', 'missing_cross_symbol'))
        _, err = self.invoke(FLINT, 'build', '--release', *ARM, status=1)
        self.assertIn('LinkFailed', err)
        for path, (inode, data) in zip(outputs, before):
            self.assertEqual(path.stat().st_ino, inode)
            self.assertEqual(path.read_bytes(), data)
        self.check_outputs(self.arm)

    def test_invalid_options(self):
        for args in [('build', '--release', '--target'),
                     ('build', '--release', '--target', 'aarch64-linux-gnu' if RUNNER else 'x86_64-linux-gnu'),
                     ('build', '--release', *ARM, *ARM),
                     ('build', *ARM), ('build', '--release', '--lib', *ARM),
                     ('run', '--release', *ARM), ('interpret', *ARM),
                     ('core', *ARM), ('owned', *ARM), ('watch', *ARM), ('editor', *ARM)]:
            with self.subTest(args=args):
                _, err = self.invoke(FLINT, *args, status=2)
                self.assertIn('--target', err)

    def test_external_library(self):
        with self.manifest.open('a') as manifest:
            manifest.write('link=["m"]\n')
        _, err = self.invoke(FLINT, 'build', '--release', *ARM, status=1)
        self.assertRegex(err, r'(?i)link|librar')
        self.assertNotIn('LinkFailed', err)
        self.assertFalse((self.arm / 'probe').exists())


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
