"""ROADMAP 0.22.0: python tests/windows.py path/to/front.exe [--examples]

Exercise the self-hosted compiler's project commands natively on Windows:
new, check, fmt, build, run, clean and watch, DLL exports, executable
replacement while a program runs, UTF-8 arguments and failed links. With
--examples, also run directory, lookup, clock and tiles, which need SQLite
and raylib (from vcpkg in CI) and Clang for the C hosts.
"""

import json
import os
from pathlib import Path
import queue
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
RECEIPT = (
    (b'200\n', 0, b'tax=26 total=226\n', b''),
    (b'-199\n', 0, b'tax=-25 total=-224\n', b''),
    (b'oops\n', 1, b'', b'invalid input\n'),
)
BATCH = (
    (b'200 100 -199 0\n', 0, b'taxes=26,13,-25,0\n', b''),
    (b'', 0, b'taxes=\n', b''),
    (b'100 1x 200', 1, b'', b'invalid input\n'),
)


def host_output(command):
    # C hosts print through the Microsoft C runtime's text-mode stdout,
    # which writes CR LF. Flint programs switch stdio to binary at startup.
    return subprocess.check_output(command, timeout=30).replace(b'\r\n', b'\n')


def lines(stream, out):
    # select() only works on sockets on Windows. Read pipes on a thread.
    for line in iter(stream.readline, ''):
        out.put(line)
    out.put(None)


class Commands(unittest.TestCase):
    def copy(self, example=None):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve()
        if example is None:
            return root
        project = root / Path(example).name
        shutil.copytree(ROOT / example, project, ignore=shutil.ignore_patterns('build'))
        return project

    def front(self, cwd, *args, stdin=b'', status=0, env=None):
        p = subprocess.run([FRONT, *args], cwd=cwd, input=stdin, capture_output=True, timeout=180, env=env)
        self.assertEqual(p.returncode, status, (args, p.stdout, p.stderr))
        return p

    def program(self, project, name, cases):
        exe = project / 'build' / f'{name}.exe'
        self.assertEqual(exe.read_bytes()[:2], b'MZ')
        for stdin, status, stdout, stderr in cases:
            with self.subTest(name=name, stdin=stdin):
                p = subprocess.run([exe], input=stdin, capture_output=True, timeout=30)
                # Binary stdio: Linux and Windows print the same bytes.
                self.assertEqual((p.returncode, p.stdout, p.stderr), (status, stdout, stderr))

    def test_examples(self):
        for name, cases in (('receipt', RECEIPT), ('batch', BATCH)):
            for flags in ([], ['--release']):
                project = self.copy('examples/' + name)
                self.front(project, 'check')
                self.front(project, 'build', *flags)
                self.program(project, name, cases)
                stdin, status, stdout, stderr = cases[0]
                p = self.front(project, 'run', *flags, stdin=stdin, status=status)
                self.assertEqual((p.stdout, p.stderr), (stdout, stderr))

    def test_new_fmt_run_clean(self):
        root = self.copy()
        self.front(root, 'new', 'demo', '--vcs', 'none')
        project = root / 'demo'
        self.assertEqual((project / '.gitignore').read_bytes(), b'/build/\n')
        self.assertEqual(self.front(project, 'run').stdout, b'Hello, world!\n')
        main = project / 'src/main.fl'
        main.write_bytes(b'import flint/io\npub fn main()->Nil{io.println("x")}\n')
        self.assertEqual(self.front(project, 'fmt', '--check', status=1).returncode, 1)
        self.assertIn(b'src/main.fl', self.front(project, 'fmt').stdout)
        self.front(project, 'fmt', '--check')
        # fmt keeps LF line endings on Windows.
        self.assertNotIn(b'\r', main.read_bytes())
        self.front(project, 'build')
        self.assertTrue((project / 'build/demo.exe').is_file())
        self.assertTrue((project / 'build/program.obj').is_file())
        self.front(project, 'clean')
        self.assertEqual(sorted(p.name for p in (project / 'build').iterdir()), ['.lock'])
        # Nested parents, a backslash path and an inferred name.
        self.front(root, 'init', str(root / 'a' / 'b' / 'inner'), '--vcs', 'none')
        self.assertEqual((root / 'a/b/inner/flint.toml').read_text(), 'name = "inner"\nversion = "0.1.0"\n')
        self.assertIn(b'flint.toml not found', self.front(root, 'check', status=1).stderr)
        self.assertIn(b'flint.toml not found', self.front(root, 'lint', status=1).stderr)

    def test_arguments_and_unicode_paths(self):
        root = self.copy()
        project = root / 'café probe'
        self.front(root, 'new', str(project), '--name', 'probe', '--vcs', 'none')
        (project / 'src/main.fl').write_text('''import flint/args
import flint/io
import flint/list
@native_only pub fn main() -> Nil {
  case args.all() {
    Ok(xs) -> list.each(xs, fn(x) { io.println("[" <> x <> "]") })
    Error(e) -> io.println_error(e)
  }
}
''', encoding='utf-8')
        argv = ['', 'two words', 'quote"inside', 'trailing\\', 'é€😀']
        p = self.front(project, 'run', '--', *argv)
        self.assertEqual(p.stdout.decode('utf-8'), ''.join(f'[{a}]\n' for a in argv))

    def test_library(self):
        root = self.copy()
        self.front(root, 'new', 'adder', '--lib', '--vcs', 'none')
        project = root / 'adder'
        self.front(project, 'check', '--lib')
        self.front(project, 'build', '--lib', '--header')
        build = project / 'build'
        for name in ('adder.dll', 'adder.dll.lib', 'adder.h'):
            self.assertTrue((build / name).is_file(), name)
        exports = subprocess.check_output(['llvm-readobj', '--coff-exports', build / 'adder.dll'], text=True)
        self.assertEqual([l.split()[-1] for l in exports.splitlines() if l.strip().startswith('Name:')], ['flint_add'])
        (project / 'host.c').write_text(r'''#include <stdio.h>
#include "adder.h"
int main(int argc, char **argv) {
    if (argc > 1) {
        puts("ready");
        fflush(stdout);
        if (getchar() == EOF) return 1;
    }
    printf("%lld\n", (long long)flint_add(2, 40));
    return 0;
}
''')
        subprocess.run(['clang', '--target=x86_64-pc-windows-msvc', '-Ibuild', 'host.c', 'build/adder.dll.lib',
                        '-o', 'build/host.exe'], cwd=project, check=True, timeout=60)
        self.assertEqual(host_output([build / 'host.exe']), b'42\n')
        # Wait for the loader, then keep the old image mapped across publication.
        with subprocess.Popen([build / 'host.exe', 'wait'], cwd=build, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True) as host:
            output = queue.Queue()
            threading.Thread(target=lines, args=(host.stdout, output), daemon=True).start()
            try:
                self.assertEqual(output.get(timeout=30), 'ready\n')
                api = project / 'src/api.fl'
                api.write_text(api.read_text().replace('a + b', 'a - b'))
                self.front(project, 'build', '--lib', '--header')
                self.assertEqual(host_output([build / 'host.exe']), b'-38\n')
                host.stdin.write('\n')
                host.stdin.flush()
                self.assertEqual(output.get(timeout=30), '42\n')
                self.assertEqual(host.wait(timeout=30), 0)
            finally:
                if host.poll() is None:
                    host.kill()
        self.front(project, 'clean')
        self.assertEqual(sorted(p.name for p in build.iterdir()), ['.lock', 'host.exe'])

    def test_replace_running_executable(self):
        project = self.copy('examples/receipt')
        self.front(project, 'build')
        exe = project / 'build/receipt.exe'
        with subprocess.Popen([exe], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as running:
            pricing = project / 'src/pricing.fl'
            pricing.write_text(pricing.read_text().replace('13', '14'))
            self.front(project, 'build')
            old = list((project / 'build').glob('.flint-old-*.exe'))
            self.assertEqual(len(old), 1)
            # The running process keeps its original image.
            out, _ = running.communicate(b'100\n', timeout=30)
            self.assertEqual(out, b'tax=13 total=113\n')
        self.assertEqual(subprocess.run([exe], input=b'100\n', capture_output=True).stdout, b'tax=14 total=114\n')
        # The next publication deletes images no process maps any more.
        self.front(project, 'build')
        self.assertEqual(list((project / 'build').glob('.flint-old-*')), [])

    def test_failed_link_preserves_output(self):
        project = self.copy('examples/receipt')
        build = project / 'build'
        build.mkdir()
        exe = build / 'receipt.exe'
        exe.write_bytes(b'previous executable')
        self.front(project, 'check')
        env = {'PATH': str(build), 'SYSTEMROOT': os.environ.get('SYSTEMROOT', r'C:\Windows')}
        p = self.front(project, 'build', status=1, env=env)
        self.assertIn(b'clang', p.stderr)
        self.assertEqual(exe.read_bytes(), b'previous executable')

    def test_watch(self):
        project = self.copy('examples/receipt')
        pricing = project / 'src/pricing.fl'
        original = pricing.read_text()
        with subprocess.Popen([FRONT, 'watch', '--stdio'], cwd=project, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True) as p:
            reports = queue.Queue()
            threading.Thread(target=lines, args=(p.stdout, reports), daemon=True).start()
            try:
                for source, ok in ((original, True), (original.replace('amount', 'amout', 1), False), (original, True)):
                    pricing.write_text(source)
                    p.stdin.write('\n')
                    p.stdin.flush()
                    report = json.loads(reports.get(timeout=120))
                    self.assertEqual(report['ok'], ok, report)
                    self.assertTrue((project / 'build/receipt.exe').is_file())
            finally:
                p.stdin.close()
                p.wait(timeout=30)
        self.program(project, 'receipt', RECEIPT[:1])


class Examples(unittest.TestCase):
    def copy(self, name):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        project = Path(tmp.name).resolve() / name
        shutil.copytree(ROOT / 'examples' / name, project, ignore=shutil.ignore_patterns('build'))
        return project

    def front(self, cwd, *args, stdin=b'', status=0, **env):
        p = subprocess.run([FRONT, *args], cwd=cwd, input=stdin, capture_output=True, timeout=180,
                           env={**os.environ, **env})
        self.assertEqual(p.returncode, status, (args, p.stdout, p.stderr))
        return p

    def test_directory(self):
        project = self.copy('directory')
        for flags in ([], ['--release']):
            self.assertEqual(self.front(project, 'run', *flags, stdin=b'7\n').stdout, b'Ada\n')
            self.assertEqual(self.front(project, 'run', *flags, stdin=b'8\n').stdout, b'not found\n')
        # sqlite_shim.c removes its temporary database on Windows too.
        self.assertEqual(list(Path(tempfile.gettempdir()).glob('flint-*.db')), [])

    def test_lookup(self):
        project = self.copy('lookup')
        for flags in ([], ['--release']):
            for workers in ('1', '4'):
                p = self.front(project, 'run', *flags, '--', '--self-test', FLINT_WORKERS=workers)
                self.assertEqual(p.stdout, b'ok=9 cancelled=1 live_statements=0\n')

    def test_clock(self):
        project = self.copy('clock')
        for flags in ([], ['--release']):
            self.front(project, 'build', '--lib', '--header', *flags)
            subprocess.run(['pwsh', '-NoProfile', '-File', 'build.ps1'], cwd=project, check=True, timeout=120)
            self.assertEqual(host_output([project / 'build/host.exe']), b'hours=9,17,17 destroyed=3\n')
            # SQLITE_ABORT on refused entry, wrong threads and runtimes.
            cc = ['clang', '--target=x86_64-pc-windows-msvc', '-std=c11', '-Ibuild', '-I.', f'-I{ROOT / "src"}',
                  *os.environ.get('CPPFLAGS', '').split(), str(ROOT / 'tests/clock.c'), 'build/clock.dll.lib',
                  *os.environ.get('LDFLAGS', '').split(), '-lsqlite3']
            subprocess.run([*cc, '-o', 'build/check.exe'], cwd=project, check=True, timeout=120)
            subprocess.run([project / 'build/check.exe'], cwd=project, check=True, timeout=60)
            # FreeLibrary must really unload clock.dll along with the plugin.
            # A DLL exports only what it names, unlike an ELF shared object.
            subprocess.run([*cc, '-shared', '-Dmain=check_clock', '-Wl,/EXPORT:check_clock', '-o', 'build/check.dll'], cwd=project, check=True, timeout=120)
            (project / 'load.c').write_text('''#include <assert.h>
#include <windows.h>
int main(void) {
    for (int i = 0; i < 2; i++) {
        HMODULE plugin = LoadLibraryA("check.dll");
        assert(plugin && GetModuleHandleA("clock.dll"));
        int (*check)(void) = (int (*)(void))GetProcAddress(plugin, "check_clock");
        assert(check && check() == 0);
        assert(FreeLibrary(plugin));
        assert(!GetModuleHandleA("clock.dll"));
    }
    return 0;
}
''')
            subprocess.run(['clang', '--target=x86_64-pc-windows-msvc', 'load.c', '-o', 'build/load.exe'], cwd=project, check=True, timeout=60)
            subprocess.run([project / 'build/load.exe'], cwd=project / 'build', check=True, timeout=60)

    def test_tiles(self):
        project = self.copy('tiles')
        for flags in ([], ['--release']):
            self.front(project, 'build', *flags)
            self.assertEqual((project / 'build/tiles.exe').read_bytes()[:2], b'MZ')
        # windows-latest has a desktop session. Close the window after a few
        # frames; the program must exit cleanly rather than crash in raylib.
        with subprocess.Popen([project / 'build/tiles.exe'], cwd=project) as app:
            time.sleep(3)
            self.assertIsNone(app.poll(), 'tiles exited before its first frames')
            subprocess.run(['taskkill', '/PID', str(app.pid)], capture_output=True)
            app.wait(timeout=30)


if __name__ == '__main__':
    FRONT = Path(sys.argv.pop(1)).resolve()
    examples = '--examples' in sys.argv
    if examples:
        sys.argv.remove('--examples')
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(Examples if examples else Commands)
    sys.exit(not unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful())
