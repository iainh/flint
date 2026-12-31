"""ROADMAP 0.10: clean only this project's published outputs and cache."""

import fcntl
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ARM = 'aarch64-linux-musl'


class Clean(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.manifest = self.root / 'flint.toml'
        self.manifest.write_text('name="probe"\n')
        self.build = self.root / 'build'

    def invoke(self, *args):
        p = subprocess.run([FLINT, *args], cwd=self.root, capture_output=True,
                           text=True, timeout=30)
        self.assertEqual(p.returncode, 0, p.stderr)
        return p

    def test_rebuild(self):
        self.invoke('clean')
        self.assertFalse(self.build.exists())
        (self.root / 'src').mkdir()
        (self.root / 'src/main.fl').write_text('''import flint/io
pub fn main() -> Nil { io.println_int(42) }
''')
        self.invoke('build')
        cache = self.build / '.flint-cache'
        self.assertTrue(any(cache.iterdir()))
        self.assertIn('checked=\n', self.invoke('build', '--timings').stderr)
        self.invoke('clean')
        self.invoke('clean')
        for path in ('probe', 'program.o', '.flint-cache'):
            self.assertFalse((self.build / path).exists())
        self.assertIn('fl_main', self.invoke('build', '--timings').stderr)
        self.assertEqual(subprocess.check_output([self.build / 'probe']), b'42\n')

    def test_thinlto_cache(self):
        cache = self.build / '.flint-cache'
        cache.mkdir(parents=True)
        obj = cache / ('llvmcache-' + 'A' * 40)
        stamp = cache / 'llvmcache.timestamp'
        for file in (obj, stamp):
            file.write_bytes(b'keep')
        self.invoke('clean')
        for file in (obj, stamp):
            self.assertEqual(file.read_bytes(), b'keep')
        obj.write_bytes(b'\x7fELF')
        stamp.write_bytes(b'')
        self.invoke('clean')
        self.assertFalse(cache.exists())

    def test_library(self):
        (self.root / 'src').mkdir()
        (self.root / 'src/api.fl').write_text('@export(c, "ping") pub fn ping() -> Nil { Nil }\n')
        self.invoke('build', '--lib', '--header')
        outputs = [self.build / p for p in ('libprobe.a', 'libprobe.so', 'probe.h')]
        self.assertTrue(all(p.is_file() for p in outputs))
        self.invoke('clean')
        self.assertFalse(any(p.exists() for p in outputs))
        keep = ('probe', 'program.o', 'libprobe.a', 'libprobe.so', 'probe.h', 'libother.a',
                'other', '.flint-stage/program.o', '.flint-cache/notes', '.flint-cache/' + 'a' * 64)
        for path in keep:
            p = self.build / path
            p.parent.mkdir(exist_ok=True)
            p.write_text('keep')
        self.invoke('clean')
        for path in keep:
            self.assertEqual((self.build / path).read_text(), 'keep')

    def test_cross_paths(self):
        self.build.mkdir()
        (self.build / '.lock').touch()
        for name, base in [('probe', self.build), (ARM, self.build / '.targets')]:
            self.manifest.write_text(f'name="{name}"\n')
            release = base / ARM / 'release'
            release.mkdir(parents=True)
            (release / 'other').write_text('keep')
            (release / 'program.o').write_bytes(b'\x7fELF')
            (release / name).write_bytes(b'\x7fELF')
            self.invoke('clean')
            self.assertEqual(list(release.iterdir()), [release / 'other'])

    def test_links(self):
        outside = self.root / 'outside'
        for link, leaf in [('build', 'probe'), ('build/.flint-cache', 'a' * 64),
                           (f'build/{ARM}', 'release/program.o'),
                           (f'build/{ARM}/release', 'probe'),
                           ('build/.targets', f'{ARM}/release/program.o')]:
            with self.subTest(link=link):
                if link == 'build/.targets':
                    self.manifest.write_text(f'name="{ARM}"\n')
                path = self.root / link
                path.parent.mkdir(parents=True, exist_ok=True)
                target = outside / leaf
                target.parent.mkdir(parents=True, exist_ok=True)
                if link != 'build':
                    (self.build / '.lock').touch()
                target.write_bytes(b'FLINT\x01' if 'cache' in link else b'\x7fELF')
                path.symlink_to(outside)
                self.invoke('clean')
                self.assertTrue(target.exists())
                self.assertTrue(path.is_symlink())
                path.unlink()
        self.assertFalse((outside / '.lock').exists())

    def test_linked_files(self):
        self.build.mkdir()
        (self.build / '.lock').touch()
        header = self.root / 'api.h'
        header.write_text('#pragma once\n#include <stdint.h>\n\n')
        for name in ('probe', 'probe.h', 'program.o'):
            (self.build / name).symlink_to(header)
        self.invoke('clean')
        for name in ('probe', 'probe.h', 'program.o'):
            self.assertTrue((self.build / name).is_symlink())
        lock = self.build / '.lock'
        lock.unlink()
        lock.symlink_to(self.root / 'missing')
        p = subprocess.run([FLINT, 'clean'], cwd=self.root, capture_output=True, timeout=5)
        self.assertNotEqual(p.returncode, 0)
        self.assertFalse((self.root / 'missing').exists())

    def test_publication_lock(self):
        self.build.mkdir()
        exe = self.build / 'probe'
        exe.write_bytes(b'\x7fELF')
        self.invoke('clean')
        self.assertTrue(exe.exists())
        lock = self.build / '.lock'
        with lock.open('w') as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            with subprocess.Popen([FLINT, 'clean'], cwd=self.root) as p:
                try:
                    with self.assertRaises(subprocess.TimeoutExpired):
                        p.wait(timeout=0.2)
                    self.assertTrue(exe.exists())
                finally:
                    fcntl.flock(f, fcntl.LOCK_UN)
                self.assertEqual(p.wait(timeout=5), 0)
                self.assertFalse(exe.exists())


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
