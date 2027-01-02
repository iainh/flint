"""ROADMAP 0.2. Run with python3 tests/incremental.py path/to/flint."""

from contextlib import contextmanager
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


RECEIPT = Path(__file__).resolve().parents[1] / 'examples/receipt'
TAX = 'fl_pricing_calculate_tax'
ORIGINAL = 'tax=26 total=226\n'
EDITED = 'tax=30 total=230\n'


class Incremental(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = Path(tmp.name)
        shutil.copy(RECEIPT / 'flint.toml', self.project)
        shutil.copytree(RECEIPT / 'src', self.project / 'src')
        self.main = self.project / 'src/main.fl'
        self.pricing = self.project / 'src/pricing.fl'
        self.rate13 = self.pricing.read_text()
        self.rate15 = self.rate13.replace('13', '15')
        self.build = self.project / 'build'
        self.exe = self.build / 'receipt'

    def invoke(self, *args, status=0, stdin='200\n'):
        p = subprocess.run(args, cwd=self.project, input=stdin, capture_output=True,
                           encoding='utf-8', timeout=30)
        self.assertEqual(p.returncode, status, f'{args}: {p.stdout!r} {p.stderr!r}')
        return p.stdout, p.stderr

    @contextmanager
    def clean(self):
        # Keep absolute paths identical for diagnostics, without letting the
        # reference build repair the cache for the next edit in the sequence.
        saved = self.project / 'saved'
        self.build.rename(saved)
        try:
            yield
        finally:
            if self.build.exists():
                shutil.rmtree(self.build)
            saved.rename(self.build)

    def compare(self, expected, **kwargs):
        actual = self.invoke(self.exe, **kwargs)
        with self.clean():
            self.invoke(FLINT, 'build')
            self.assertEqual(actual, self.invoke(self.exe, **kwargs))
        self.assertEqual(actual[0], expected)
        return actual[1]

    def rejected(self, reason):
        previous = self.exe.read_bytes()
        failure = self.invoke(FLINT, 'build', '--format', 'compact', status=1)
        self.assertRegex(failure[1], reason)
        with self.clean():
            self.assertEqual(failure, self.invoke(FLINT, 'build', '--format', 'compact', status=1))
        self.assertEqual(self.invoke(FLINT, 'run', '--format', 'compact', status=1), failure)
        self.assertEqual(self.exe.read_bytes(), previous)

    def timed(self, *options):
        _, stderr = self.invoke(FLINT, 'build', '--timings', *options)
        report = dict(line.split('=', 1) for line in stderr.splitlines() if '=' in line)
        for name in ('checked', 'generated'):
            report[name] = report[name].split(',') if report[name] else []
        report['link_ns'] = int(report['link_ns'])
        return report

    def rate_edit(self, report):
        self.assertEqual(report['checked'], [TAX])
        self.assertEqual(report['generated'], [TAX])
        self.assertGreater(report['link_ns'], 0)
        self.compare(EDITED)

    def test_imported_constants(self):
        self.main.write_text('import pricing.{type Rate, rate as tax}\nimport flint/io\n'
                             'pub fn main() { let n: Rate = tax io.println_int(n) }\n')
        for value in (13, 15, 13):
            self.pricing.write_text(f'pub type Rate = Int\npub const rate = base\nconst base = {value}\n')
            self.invoke(FLINT, 'build')
            self.compare(f'{value}\n')
        self.pricing.write_text('pub type Rate = Bool\npub const rate = 13\n')
        self.rejected('type mismatch')

    def test_label_only_edits(self):
        # The positional types and function body stay the same. The caller
        # must still reorder its arguments and project the new field index.
        self.main.write_text('import pricing\nimport flint/io\npub fn main() {\n'
                             '  io.println_int(pricing.diff(left: 9, right: 2))\n'
                             '  io.println_int(pricing.Pair(3, 8).left)\n}\n')
        for a, b, expected in [('left', 'right', '7\n3\n'), ('right', 'left', '-7\n8\n')]:
            self.pricing.write_text(f'pub type Pair {{ Pair({a}: Int, {b}: Int) }}\n'
                                    f'pub fn diff({a} x: Int, {b} y: Int) -> Int {{ x - y }}\n')
            self.invoke(FLINT, 'build')
            self.compare(expected)

    def test_first_library_uses(self):
        # An edit can reach a library function, or one that the compiler
        # calls itself, for the first time.
        for body, expected in [('io.println("abc")', 'abc\n'),
                               ('io.println(string.reverse("abc"))', 'cba\n'),
                               ('io.println(string.inspect([1.5]))', '[1.5]\n'),
                               ('io.println(case <<5:size(3), 1:size(5)>> { <<5:size(3), _:bits>> -> "five" _ -> "" })', 'five\n'),
                               ('io.println("abc")', 'abc\n')]:
            self.main.write_text(f'import flint/io\nimport flint/string\npub fn main() {{ {body} }}\n')
            self.invoke(FLINT, 'build')
            self.compare(expected)

    def test_restart(self):
        cold = self.timed()
        # Check the receipt and its imported functions without tying restart
        # behavior to the number of other functions in each library module.
        # The process wrapper is generated from main's signature after checking.
        if FRONT:
            # The LLVM backend emits only reachable library bodies, never
            # intrinsics.
            self.assertTrue({'fl_entry', 'fl_main', 'fl_main_receipt', 'fl_main_invalid_input', TAX}
                            <= set(cold['generated']))
            self.assertNotIn('fl_0' + b'flint/bytes'.hex() + '_get_or', cold['generated'])
        else:
            self.assertCountEqual([*cold['checked'], 'fl_entry'], cold['generated'])
        self.assertTrue({'fl_main', 'fl_main_receipt', 'fl_main_invalid_input', TAX,
                         'fl_0' + b'flint/int'.hex() + '_parse'} <= set(cold['checked']))
        self.assertGreater(cold['link_ns'], 0)
        self.compare(ORIGINAL)
        self.assertEqual(self.invoke(FLINT, 'run'), (ORIGINAL, ''))
        warm = self.timed()
        self.assertEqual(warm['checked'], [])
        self.assertEqual(warm['generated'], [])
        self.pricing.write_text(self.rate15)
        self.rate_edit(self.timed())
        self.assertEqual(self.invoke(FLINT, 'run'), (EDITED, ''))
        self.pricing.write_text(self.rate13)
        self.invoke(FLINT, 'build')
        self.compare(ORIGINAL)

    def test_switch_backends(self):
        # A release build may inline a changed rate into its caller. It can
        # reuse checked Core, but cannot replace a development fragment.
        cold = self.timed()
        release = self.timed('--release')
        self.assertEqual(release['checked'], [])
        # The receipt imports string but only calls append. Unused public
        # helpers are never compiled into the release.
        self.assertNotIn('fl_0' + b'flint/string'.hex() + '_concat', release['generated'])
        self.assertTrue({'fl_entry', 'fl_main', TAX} <= set(release['generated']))
        self.assertEqual(self.invoke(self.exe), (ORIGINAL, ''))
        self.pricing.write_text(self.rate15)
        edit = self.timed('--release')
        self.assertEqual(edit['checked'], [TAX])
        self.assertEqual(self.invoke(self.exe), (EDITED, ''))
        dev = self.timed()
        self.assertEqual(dev['checked'], [])
        self.assertEqual(dev['generated'], [TAX])
        self.assertEqual(self.invoke(self.exe), (EDITED, ''))
        self.pricing.write_text(self.rate13)
        self.assertEqual(self.invoke(FLINT, 'run', '--release'), (ORIGINAL, ''))

    def test_release_partitions(self):
        # Each literal byte takes three IR bytes. Cross the 4 MiB threshold
        # without compiling thousands of functions. Exercise the fallback too
        # on hosts without the optional LLVM tools.
        padding = 'x' * 1_400_000
        cache = self.build / '.flint-cache'
        for label, rate, expected in [('old', 13, 26), ('new', 13, 26), ('new', 15, 30)]:
            self.main.write_text(f'''import flint/io
import flint/string
import pricing
pub fn main() {{
  io.println("{label}")
  io.println_int(pricing.calculate_tax(string.byte_length("{padding}") / 7000))
}}
''')
            self.pricing.write_text(self.rate13.replace('13', str(rate)))
            self.invoke(FLINT, 'build', '--release')
            self.assertEqual(self.invoke(self.exe), (f'{label}\n{expected}\n', ''))
            if label == 'old':
                initial = set(cache.glob('llvmcache-*'))
            elif rate == 13:
                self.assertEqual(set(cache.glob('llvmcache-*')), initial)
            elif initial:
                self.assertEqual(len(set(cache.glob('llvmcache-*')) - initial), 1)

        root = FLINT.parent
        if FRONT and root.name == 'build' and root.parent.name == 'compiler':
            root = root.parent.parent
        helpers = [root / 'flint-thinlto']
        if FRONT:
            helpers.append(root / 'zig-out/bin/flint-thinlto')
        if initial and (shutil.which('flint-thinlto') or any(p.is_file() for p in helpers)):
            # Disable the split-tool fallback and require new cache entries:
            # whole-module Clang would also produce the correct output.
            self.invoke(FLINT, 'clean')
            with self.tool('llvm-extract', 'exit 1'):
                self.invoke(FLINT, 'build', '--release')
            self.assertTrue(any(cache.glob('llvmcache-*')))
            self.assertEqual(self.invoke(self.exe), ('new\n30\n', ''))

    def test_locations(self):
        self.invoke(FLINT, 'build')
        for prefix in ('', '\n\n', ''):
            self.pricing.write_text(prefix + self.rate13.replace('amount * 13 / 100', 'True'))
            self.rejected(r'pricing\.fl:\d+:\d+:')
        # Moving an unchanged expression must also move the native trap site.
        self.pricing.write_text('\n\n' + self.rate13)
        self.invoke(FLINT, 'build')
        err = self.compare('', stdin='9223372036854775807\n', status=70)
        self.assertRegex(err, r'pricing\.fl:4:10: integer overflow')

    def test_deletions_and_failed_lookups(self):
        self.invoke(FLINT, 'build')
        self.pricing.unlink()
        self.rejected('pricing')
        self.pricing.write_text(self.rate13.replace('calculate_tax', 'levy'))
        self.rejected(r'main\.fl:\d+:\d+: .*calculate_tax')
        self.pricing.write_text(self.rate15)
        self.invoke(FLINT, 'build')
        self.compare(EDITED)
        self.pricing.write_text(self.rate15.replace('pub fn', 'fn'))
        self.rejected(r'main\.fl:\d+:\d+: .*private')
        self.pricing.write_text(self.rate13)
        self.invoke(FLINT, 'build')
        self.compare(ORIGINAL)

    def test_public_variants(self):
        self.main.write_text('''import pricing
import flint/io
pub fn main() -> Nil {
  case pricing.choice() {
    pricing.Low -> io.println("low")
    pricing.High -> io.println("high")
  }
}
''')
        source = 'pub type Band { Low High }\npub fn choice() -> Band { High }\n'
        self.pricing.write_text(source)
        self.invoke(FLINT, 'build')
        self.compare('high\n')
        self.pricing.write_text(source.replace('Low High', 'Low Middle High'))
        self.rejected(r'main\.fl:4:\d+: .*exhaust')
        # Stale producer and consumer tags could agree with one another.
        self.pricing.write_text(source.replace('Low High', 'High Low'))
        report = self.timed()
        self.assertIn('fl_main', report['generated'])
        self.assertIn('fl_pricing_choice', report['generated'])
        self.compare('high\n')

    def test_return_abi(self):
        # The caller still type-checks but must drop the new owned result.
        self.main.write_text('''import pricing
import flint/io
pub fn main() -> Nil {
  let value = pricing.value()
  io.println("done")
}
''')
        self.pricing.write_text('pub fn value() -> Int { 42 }\n')
        self.invoke(FLINT, 'build')
        self.pricing.write_text('''import flint/string
pub fn value() -> String { string.append("a", "b") }
''')
        report = self.timed()
        self.assertIn('fl_main', report['checked'])
        self.assertIn('fl_main', report['generated'])
        self.compare('done\n')

    def test_cache_recovery(self):
        self.invoke(FLINT, 'build')
        cache = self.build / '.flint-cache'
        shutil.rmtree(cache)
        self.pricing.write_text(self.rate15)
        self.invoke(FLINT, 'build')
        self.compare(EDITED)
        entries = [p for p in cache.rglob('*') if p.is_file()]
        self.assertTrue(entries)
        for entry in entries:
            entry.write_bytes(b'broken')
        self.exe.unlink()
        self.invoke(FLINT, 'build')
        self.compare(EDITED)

    @contextmanager
    def resident(self, *args):
        with subprocess.Popen([FLINT, *args], cwd=self.project, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, encoding='utf-8') as p:
            def request(message=None):
                p.stdin.write(('' if message is None else json.dumps(message)) + '\n')
                p.stdin.flush()
                self.assertTrue(select.select([p.stdout], [], [], 30)[0], 'no reply')
                return json.loads(p.stdout.readline())

            try:
                yield request
                p.stdin.close()
                self.assertEqual(p.wait(timeout=10), 0)
                self.assertEqual(p.stdout.read(), '')
            finally:
                if p.poll() is None:
                    p.kill()

    def tool(self, name, script):
        wrapper = self.project / name
        wrapper.write_text(f'#!/bin/sh\nset -e\nreal={shutil.which(name)}\n{script}\n')
        wrapper.chmod(0o755)
        return patch.dict(os.environ, PATH=f'{self.project}:{os.environ["PATH"]}')

    def test_header_revision(self):
        (self.project / 'flint.toml').write_text('name="receipt"\n[c.lib]\nheaders=["api.h"]\n')
        (self.project / 'api.h').write_text('#include "nested.h"\n')
        nested = self.project / 'nested.h'
        nested.write_text('int abs(int);\n')
        with self.tool('clang', '''
case "$*" in *-ast-dump=json*) echo ast >> imports;; esac
exec "$real" "$@"'''), self.resident('editor') as check:
            self.assertTrue(check({})['ok'])
            self.assertTrue(check({})['ok'])
            self.assertEqual((self.project / 'imports').read_text(), 'ast\n')
            self.assertFalse(self.build.exists())

        # Change a transitive include after the real driver succeeds, before
        # Flint can rename any output. Check inode identity even if a rebuild
        # happens to produce byte-identical files.
        for args, outputs in [((), ['receipt', 'program.o']),
                              (('--lib', '--header'), ['libreceipt.a', 'libreceipt.so', 'receipt.h'])]:
            if args:
                self.main.write_text('@export(c, "pick") pub fn pick(n: Int) -> Int { n }')
            nested.write_text('int abs(int);\n')
            self.invoke(FLINT, 'build', *args)
            before = [(self.build / path).stat().st_ino for path in outputs]
            with self.tool('clang', '''
"$real" "$@"
case " $* " in *" -pie "*|*" -r "*) echo 'long labs(long);' > nested.h;; esac'''):
                _, err = self.invoke(FLINT, 'build', *args, status=1)
                self.assertIn('SourcesChangedDuringBuild', err)
            self.assertEqual(before, [(self.build / path).stat().st_ino for path in outputs])

    def test_watch_retries_link_without_a_save(self):
        with self.tool('cc', '''
if [ ! -f tried ]; then touch tried; exit 1; fi
exec "$real" "$@"'''), subprocess.Popen(
                [FLINT, 'watch', '--format', 'compact'], cwd=self.project, stderr=subprocess.PIPE, text=True) as p:
            try:
                for expected in ['LinkFailed', 'built:']:
                    self.assertTrue(select.select([p.stderr], [], [], 10)[0], expected)
                    self.assertIn(expected, p.stderr.readline())
                self.assertEqual(self.invoke(self.exe)[0], ORIGINAL)
            finally:
                p.terminate()

    def test_watch(self):
        with self.resident('watch', '--stdio') as build:
            self.assertIs(build()['ok'], True)
            self.compare(ORIGINAL)
            warm = build()
            self.assertIs(warm['ok'], True)
            self.assertEqual(warm['parsed'], 0)
            self.assertEqual(warm['checked'], [])
            self.assertEqual(warm['generated'], [])
            self.pricing.write_text(self.rate15)
            report = build()
            self.assertIs(report['ok'], True)
            self.assertEqual(report['parsed'], 1)
            self.rate_edit(report)
            self.pricing.write_text('')
            failure = build()
            self.assertIs(failure['ok'], False)
            with self.clean():
                _, err = self.invoke(FLINT, 'build', '--format', 'compact', status=1)
                self.assertEqual(failure['diagnostic'].rstrip(), err.rstrip())
            self.assertEqual(self.invoke(self.exe), (EDITED, ''))
            self.pricing.write_text(self.rate13)
            self.assertIs(build()['ok'], True)
            self.compare(ORIGINAL)

    def test_editor(self):
        with self.resident('editor') as check:
            for text, ok in [(self.rate15, True), ('', False), (None, True)]:
                message = {} if text is None else {'path': 'src/pricing.fl', 'text': text}
                result = check(message)
                self.assertIs(result['ok'], ok, result)
                self.assertEqual(result['generated'], [])
                self.assertEqual(result['link_ns'], 0)
                if not ok:
                    self.assertRegex(result['diagnostic'], r'main\.fl:\d+:\d+: .*calculate_tax')
                self.assertEqual(self.pricing.read_text(), self.rate13)
                if text == self.rate15:
                    self.assertIn(TAX, result['checked'])
                    self.assertEqual(check(message)['checked'], [])
                    self.assertFalse(self.build.exists())
                self.assertEqual(self.invoke(FLINT, 'run'), (ORIGINAL, ''))

            # An unsaved repair must not make broken disk sources buildable.
            self.pricing.write_text('')
            repair = check({'path': 'src/pricing.fl', 'text': self.rate15})
            self.assertIs(repair['ok'], True)
            self.rejected(r'main\.fl:\d+:\d+: .*calculate_tax')
            self.assertIs(check({})['ok'], False)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    FRONT = sys.argv[1:2] == ['--front']
    if FRONT:
        sys.argv.pop(1)
    unittest.main()
