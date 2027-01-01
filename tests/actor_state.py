"""ROADMAP 0.23.0 §3: python3 tests/actor_state.py path/to/flint-or-front."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
EXPECTED = 'shared: 0 reused, 1000 copied; exclusive: 1000 reused, 0 copied\n'


class ActorState(unittest.TestCase):
    def exercise(self, exe, expected=''):
        for workers in ('1', '4'):
            with self.subTest(exe=exe.name, workers=workers):
                env = dict(os.environ, FLINT_WORKERS=workers, ASAN_OPTIONS='detect_leaks=1')
                p = subprocess.run([exe], cwd=exe.parent, env=env, timeout=60,
                                   text=True, capture_output=True)
                self.assertEqual((p.returncode, p.stdout, p.stderr), (0, expected, ''))
                if expected:
                    print(f'FLINT_WORKERS={workers}: {p.stdout}', end='')

    def test_actor_state(self):
        instrument = sys.platform.startswith('linux') and shutil.which('gcc')
        if instrument:
            library = subprocess.check_output(['gcc', '-print-file-name=libasan.so'], text=True)
            instrument = Path(library.strip()).is_file()
        if not instrument:
            print('Skipping reuse counts and leak detection: need Linux with GCC and libasan.')
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp)
            (project / 'flint.toml').write_text('name = "probe"\nversion = "0.1.0"\n')
            (project / 'src').mkdir()
            shutil.copyfile(ROOT / 'bench/actor_state.fl', project / 'src/main.fl')
            build = project / 'build'
            for flags in ([], ['--release']):
                with self.subTest(flags=flags):
                    subprocess.run([FLINT, 'build', *flags], cwd=project, check=True, timeout=120)
                    self.exercise(build / ('probe.exe' if os.name == 'nt' else 'probe'))
                    if instrument:
                        print('release' if flags else 'development')
                        # Link the generated handlers against the instrumented runtime.
                        # compiler/support.c adapts the self-hosted compiler's callbacks.
                        checked = build / 'checked'
                        subprocess.run([
                            'gcc', '-std=c11', '-O1', '-g', '-no-pie', '-pthread', '-Isrc',
                            '-fsanitize=address', '-Wl,--wrap=fl_entry,--wrap=fl_array_set_or_keep',
                            build / 'program.o', 'bench/actor_state.c', 'compiler/support.c',
                            'src/runtime.c', 'src/pool.c', 'src/task_map.c', 'src/task_scope.c',
                            'src/actor.c', 'src/native_owner.c', 'src/supervisor.c', 'src/channel.c', 'src/batch.c', 'src/reactor.c',
                            'src/timer_service.c', 'src/task_race.c', 'src/blocking_pool.c',
                            '-o', checked,
                        ], cwd=ROOT, check=True, timeout=120)
                        self.exercise(checked, EXPECTED)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
