"""ROADMAP 0.7: run with python3 tests/batch.py path/to/flint."""

from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

from arithmetic import MAX, MIN

ROOT = Path(__file__).resolve().parents[1]


class Batch(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.project = Path(tmp.name)
        shutil.copytree(ROOT / 'examples/batch', cls.project, dirs_exist_ok=True,
                        ignore=shutil.ignore_patterns('build'))

    def compare(self, stdin, stdout, stderr='', status=0):
        for command in [('run',), ('run', '--release')]:
            with self.subTest(command=command, sample=stdin[:40]):
                p = subprocess.run([FLINT, *command], cwd=self.project, input=stdin,
                                   capture_output=True, timeout=30)
                self.assertEqual(p.returncode, status, p.stderr)
                self.assertEqual(p.stdout, stdout.encode())
                self.assertRegex(p.stderr.decode(), rf'\A{stderr}\Z')

    def test_order(self):
        self.compare(b'200 100 -199 0\n', 'taxes=26,13,-25,0\n')
        self.compare(b'\t+008\r\n-7\v-8\f100  +8', 'taxes=1,0,-1,13,1\n')

    def test_empty(self):
        for data in (b'', b' \t\r\n\n'):
            self.compare(data, 'taxes=\n')

    def test_invalid(self):
        for token in (b'+', b'-', b'1x', b'2\x003', b'\xff', b'9' * 10000,
                      str(MAX + 1).encode(), str(MIN - 1).encode()):
            self.compare(b'100\n' + token + b' 200', '', 'invalid input\n', 1)

    def test_boundaries(self):
        # DESIGN §14: valid Int tokens can still trap during multiplication.
        limit = MAX // 13
        tax = limit * 13 // 100
        self.compare(f'{limit} -{limit}'.encode(), f'taxes={tax},-{tax}\n')
        for amount in (limit + 1, -limit - 1, MAX, MIN):
            self.compare(str(amount).encode(), '', r'.*main\.fl:\d+:\d+: integer overflow\n', 70)

    def test_large(self):
        # DESIGN §17: a long batch must retain order across admission windows.
        rows = range(-50000, 50000)
        data = ' '.join(str(i * 100) for i in rows)
        expected = ','.join(str(i * 13) for i in rows)
        self.compare(data.encode(), f'taxes={expected}\n')


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
