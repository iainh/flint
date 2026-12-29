"""ROADMAP 0.5: drive the actual raylib event loop on a private X display."""

from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
POINTS = [(92, 156), (356, 332), (708, 596)]


def x(*args):
    return sp.check_output(['xdotool', *map(str, args)], timeout=10).decode().strip()


class Tiles(unittest.TestCase):
    def check_frame(self, expected):
        # Wait for a presented frame, not a fixed number of milliseconds. Move
        # off the grid first so hover styling can't masquerade as selection.
        x('mousemove', '--window', self.window, 20, 20)
        deadline = time.monotonic() + 5
        while True:
            frame = sp.check_output(['import', '-window', self.window, '-depth', '8', 'rgb:-'], timeout=10)
            self.assertEqual(len(frame), 800 * 720 * 3)
            colours = []
            for px, py in POINTS:
                offset = 3 * (py * 800 + px - 18)
                r, g, b = frame[offset:offset + 3]
                colours.append('B' if b > r + 70 and b > g else '.' if min(r, g, b) > 200 else '?')
            if ''.join(colours) == expected or time.monotonic() > deadline:
                self.assertEqual(''.join(colours), expected)
                return
            time.sleep(0.03)

    def click(self, i):
        # raylib 5.5 rcore.c compares consecutive button samples. An instant
        # synthetic press and release can both fall between two frames.
        x('mousemove', '--window', self.window, *POINTS[i], 'mousedown', 1,
          'sleep', '0.2', 'mouseup', 1, 'sleep', '0.1')

    def test_history(self):
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp) / 'tiles'
            shutil.copytree(ROOT / 'examples/tiles', project, ignore=shutil.ignore_patterns('build'))
            main = project / 'src/main.fl'
            for collision in (False, True):
                if collision:
                    original = main.read_text()
                    self.assertIn('key.int()', original)
                    main.write_text(original.replace('key.int()', 'key.new(fn(a, b) { a == b }, fn(_) { 0 })'))
                for flags in ([], ['--release']):
                    with self.subTest(collision=collision, flags=flags):
                        sp.run([FLINT, 'build', *flags], cwd=project, check=True, timeout=30)
                        with sp.Popen([project / 'build/tiles'], cwd=project) as app:
                            try:
                                self.window = x('search', '--sync', '--onlyvisible', '--name', '^Flint [|] Tile editor$')
                                x('windowfocus', self.window)
                                self.check_frame('...')
                                self.click(0)
                                self.check_frame('B..')
                                self.click(1)
                                self.check_frame('BB.')
                                x('keydown', 'u', 'sleep', '0.2', 'keyup', 'u')
                                self.check_frame('B..')
                                self.click(2)
                                self.check_frame('B.B')
                                x('key', 'Escape')
                                self.assertEqual(app.wait(timeout=5), 0)
                            finally:
                                if app.poll() is None:
                                    app.kill()


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
