"""Start Flint projects outside the checkout and use the generated sources."""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class Projects(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.project = self.root / 'hello'

    def invoke(self, *args, cwd=None, status=0):
        result = subprocess.run([FLINT, *args], cwd=cwd or self.root,
                                stdin=subprocess.DEVNULL, capture_output=True,
                                text=True, timeout=30)
        self.assertEqual(result.returncode, status, f'{args}: {result.stderr}')
        return result

    def test_first_run(self):
        self.invoke('new', 'hello')
        manifest = (self.project / 'flint.toml').read_text()
        self.assertRegex(manifest, r'(?m)^name\s*=\s*"hello"$')
        self.assertRegex(manifest, r'(?m)^version\s*=\s*"0\.1\.0"$')
        self.assertTrue((self.project / 'src/main.fl').is_file())
        self.assertTrue((self.project / '.git/HEAD').is_file())
        self.assertIn('/build/', (self.project / '.gitignore').read_text().splitlines())
        self.invoke('check', cwd=self.project)
        self.assertFalse((self.project / 'build').exists())
        self.assertEqual(self.invoke('run', cwd=self.project).stdout, 'Hello, world!\n')

    def test_library(self):
        self.invoke('new', 'hello', '--lib', '--name', 'maths', '--vcs', 'none')
        self.assertFalse((self.project / '.git').exists())
        self.assertIn('/build/', (self.project / '.gitignore').read_text().splitlines())
        self.assertFalse((self.project / 'src/main.fl').exists())
        self.assertTrue((self.project / 'src/api.fl').is_file())
        self.invoke('check', '--lib', cwd=self.project)
        self.assertFalse((self.project / 'build').exists())
        self.invoke('build', '--lib', '--header', cwd=self.project)
        (self.project / 'host.c').write_text('''
#include "maths.h"
int main(void) {
    int64_t (*add)(int64_t, int64_t) = flint_add;
    return add(5000000000LL, -7) != 4999999993LL;
}
''')
        subprocess.run(['cc', '-std=c11', '-Werror', '-Ibuild', 'host.c',
                        'build/libmaths.a', '-o', 'host'], cwd=self.project, check=True)
        subprocess.run(['./host'], cwd=self.project, check=True, timeout=5)

    def test_parent_repository(self):
        subprocess.run(['git', 'init', '-q'], cwd=self.root, check=True)
        self.invoke('new', 'hello', '--bin')
        self.assertFalse((self.project / '.git').exists())
        self.assertIn('/build/', (self.project / '.gitignore').read_text().splitlines())
        (self.root / 'nested').mkdir()
        self.invoke('init', 'nested', '--lib', '--vcs', 'git')
        self.assertTrue((self.root / 'nested/.git/HEAD').is_file())
        self.assertTrue((self.root / 'nested/src/api.fl').is_file())

    def test_init_existing_sources(self):
        for source in ('main.fl', 'api.fl'):
            with self.subTest(source=source):
                project = self.root / Path(source).stem
                src = project / 'src'
                src.mkdir(parents=True)
                (src / source).write_bytes(b'// unfinished\r\n')
                (project / 'notes').write_bytes(b'keep me')
                ignore = project / '.gitignore'
                ignore.write_text('*.log')
                self.invoke('init', '--vcs', 'none', cwd=project)
                self.assertTrue((project / 'flint.toml').is_file())
                self.assertEqual(list(src.iterdir()), [src / source])
                self.assertEqual((src / source).read_bytes(), b'// unfinished\r\n')
                self.assertEqual((project / 'notes').read_bytes(), b'keep me')
                self.assertIn('*.log', ignore.read_text().splitlines())
                self.assertIn('/build/', ignore.read_text().splitlines())

    def test_ambiguous_init(self):
        src = self.project / 'src'
        src.mkdir(parents=True)
        (src / 'main.fl').write_text('// original main')
        (src / 'api.fl').write_text('// original api')
        error = self.invoke('init', 'hello', status=1).stderr
        self.assertIn('--bin', error)
        self.assertIn('--lib', error)
        self.assertEqual(list(self.project.iterdir()), [src])
        self.invoke('init', 'hello', '--bin', '--name', 'custom')
        self.assertRegex((self.project / 'flint.toml').read_text(), r'(?m)^name\s*=\s*"custom"$')
        self.assertEqual((src / 'main.fl').read_text(), '// original main')
        self.assertEqual((src / 'api.fl').read_text(), '// original api')

    def test_existing_directory_and_manifest(self):
        self.project.mkdir()
        self.invoke('new', 'hello', status=1)
        self.assertEqual(list(self.project.iterdir()), [])
        manifest = self.project / 'flint.toml'
        manifest.write_text('name = "original"\n')
        self.invoke('init', 'hello', status=1)
        self.assertEqual(list(self.project.iterdir()), [manifest])
        self.assertEqual(manifest.read_text(), 'name = "original"\n')

    def test_invalid_names_before_writes(self):
        self.invoke('new', 'bad.name', status=1)
        self.assertEqual(list(self.root.iterdir()), [])
        self.project.mkdir()
        self.invoke('init', 'hello', '--name', '_bad', status=1)
        self.assertEqual(list(self.project.iterdir()), [])

    def test_check_reports_type_errors(self):
        self.project.mkdir()
        self.invoke('init', 'hello')
        (self.project / 'src/main.fl').write_text('pub fn main() -> Int { True }\n')
        error = self.invoke('check', cwd=self.project, status=1).stderr
        self.assertIn('main.fl', error)
        self.assertFalse((self.project / 'build').exists())

    def test_help_and_version(self):
        help_text = self.invoke('--help').stdout
        for command in ('new', 'init', 'check', 'build', 'run'):
            with self.subTest(command=command):
                self.assertIn(command, help_text)
                self.assertIn(f'flint {command}', self.invoke(command, '--help').stdout)
        self.assertRegex(self.invoke('--version').stdout, r'\b\d+\.\d+\.\d+\b')

    def test_usage(self):
        for args in ('new', 'new hello --bin --lib', 'init --vcs unknown',
                     'init --name', 'check --header', 'run --lib', 'build --header'):
            with self.subTest(args=args):
                command, *flags = args.split()
                error = self.invoke(command, *flags, status=2).stderr
                self.assertIn(f'flint {command}', error)
        self.assertEqual(list(self.root.iterdir()), [])

    def test_missing_manifest(self):
        for command in ('check', 'run', 'build'):
            with self.subTest(command=command):
                error = self.invoke(command, status=1).stderr
                self.assertIn('flint.toml', error)
                self.assertIn('flint init', error)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
