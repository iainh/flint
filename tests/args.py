"""Check flint run and direct executable arguments on both native backends."""

from pathlib import Path
import select
import subprocess
import sys
import tempfile
import unittest


class Args(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = Path(tmp.name)
        (self.project / 'flint.toml').write_text('name = "probe"\nversion = "0.1.0"\n')
        self.main = self.project / 'src/main.fl'
        self.main.parent.mkdir()
        self.main.write_text('''import flint/args
import flint/process
@native_only @no_suspend
pub fn main() {
  let status = case args.matches("--release") {
    True -> 11
    False -> case args.matches("") {
      True -> 12
      False -> case args.matches("café * $HOME") { True -> 13 False -> 14 }
    }
  }
  process.set_exit_status(status)
}
''')

    def check(self, command, status, diagnostic=''):
        with self.subTest(command=command):
            p = subprocess.run(command, cwd=self.project, capture_output=True,
                               text=True, timeout=30)
            self.assertEqual((p.returncode, p.stdout), (status, ''), p.stderr)
            if diagnostic:
                self.assertTrue(p.stderr.startswith(diagnostic), p.stderr)
            else:
                self.assertEqual(p.stderr, '')

    def test_argv(self):
        # proc_pid_cmdline(5): read the NUL-separated argv after exec while
        # the program waits on stdin. matches alone can't prove argument order.
        self.main.write_text('''import flint/io
import flint/process
pub fn main() {
  io.println("ready")
  process.set_exit_status(case io.read_line() { Ok(_) -> 1 Error(_) -> 0 })
}
''')
        args = ['one two', '', '--', '--release', 'last']
        for flags in ([], ['--release']):
            with self.subTest(flags=flags), subprocess.Popen(
                    [FLINT, 'run', *flags, '--', *args], cwd=self.project,
                    stdin=subprocess.PIPE, stdout=subprocess.PIPE) as p:
                self.assertTrue(select.select([p.stdout], [], [], 30)[0])
                self.assertEqual(p.stdout.readline(), b'ready\n')
                self.assertEqual(Path(f'/proc/{p.pid}/cmdline').read_bytes(),
                                 '\0'.join(['probe', *args, '']).encode())
                p.communicate(timeout=5)
                self.assertEqual(p.returncode, 0)

    def test_matches(self):
        for flags in ([], ['--release']):
            run = [FLINT, 'run', *flags]
            self.check(run, 14)
            for args, status in [([], 14), (['--release'], 11), ([''], 12),
                                 (['café * $HOME'], 13), (['--releaseX'], 14),
                                 (['--release', ''], 14), (['--', '--release'], 14)]:
                self.check([*run, '--', *args], status)
                self.check([self.project / 'build/probe', *args], status)

    def test_non_utf8_argument(self):
        self.main.write_text('''import flint/args
import flint/process
@native_only pub fn main() {
  process.set_exit_status(case args.all() { Ok(_) -> 0 Error(_) -> 17 })
}
''')
        for flags in ([], ['--release']):
            self.check([FLINT, 'build', *flags], 0)
            self.check([self.project / 'build/probe', b'\xff', 'valid'], 17)

    def test_options(self):
        for args in (['run', 'x'], ['run', '--release', '--release'],
                     ['build', '--'], ['interpret', '--', 'x']):
            self.check([FLINT, *args], 2, 'usage:')
        self.check([FLINT, 'interpret', '--format', 'compact'], 1, 'ForeignCallRequiresNativeBuild')


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
