"""Run with python3 tests/identities.py path/to/flint."""

import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


EXAMPLES = Path(__file__).resolve().parents[1] / 'examples'


class Identities(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = Path(tmp.name)
        self.src = self.project / 'src'
        self.src.mkdir()
        (self.project / 'flint.toml').write_text('name = "probe"\nversion = "0.1.0"\n')

    def invoke(self, *args, stdin='', status=0):
        p = subprocess.run(args, cwd=self.project, input=stdin, capture_output=True,
                           encoding='utf-8', timeout=60)
        self.assertEqual(p.returncode, status, p.stderr[:1000])
        return p

    def timed(self):
        lines = self.invoke(FLINT, 'build', '--timings').stderr.splitlines()
        return dict(line.split('=', 1) for line in lines if '=' in line)

    def test_unrelated_module(self):
        for example in ('sales', 'directory'):
            with self.subTest(example=example):
                shutil.copytree(EXAMPLES / example, self.project, dirs_exist_ok=True,
                                ignore=shutil.ignore_patterns('build'))
                self.timed()
                extra = self.src / 'aaa.fl'
                extra.write_text('fn unused() { 42 }\n')
                edit = self.timed()
                for key in ('checked', 'generated'):
                    self.assertEqual(edit[key], 'fl_aaa_unused')
                extra.unlink()
                shutil.rmtree(self.project / 'build')

    def test_integer_programs_skip_text_modules(self):
        # Printing and parsing integers must not check flint/string, whose
        # imports reach most of the library and once cost 15 ms per build.
        text = ('flint/string', 'flint/inspect', 'flint/float', 'flint/decimal', 'flint/unicode')
        library = Path(__file__).resolve().parents[1] / 'src'
        reached, todo = set(), ['int', 'io']
        while todo:
            name = todo.pop()
            if name not in reached:
                reached.add(name)
                lines = (library / f'{name}.fl').read_text().splitlines()
                todo += [line.split('flint/')[1].split()[0] for line in lines if line.startswith('import flint/')]
        self.assertFalse({f'flint/{name}' for name in reached} & set(text), sorted(reached))
        (self.src / 'main.fl').write_text('''import flint/int
import flint/io
pub fn main() {
  let assert Ok(n) = int.parse("41")
  io.println_int(n + 1)
}
''')
        checked = self.timed()['checked'].split(',')
        for name in text:
            prefix = 'fl_0' + name.encode().hex() + '_'
            self.assertFalse([f for f in checked if f.startswith(prefix)], name)
        self.assertEqual(self.invoke('build/probe').stdout, '42\n')

    def test_specializations_and_captures(self):
        main = self.src / 'main.fl'
        source = '''import flint/io
fn id(x) { x }
pub fn main() -> Int {
  let n = 6
  let f = fn(x) { x + n }
  [id(1)]
  io.println_int(f(4))
  0
}
'''
        main.write_text(source)
        cold = self.timed()
        earlier = 'fn earlier() { let f = fn(x) { id(x) } [f("text")] }\n'
        main.write_text(source.replace('fn id', earlier + 'fn id'))
        edit = self.timed()
        for key in ('checked', 'generated'):
            self.assertTrue(set(cold[key].split(',')).isdisjoint(edit[key].split(',')), edit)
        self.assertEqual(self.invoke('build/probe').stdout, '10\n')
        main.write_text(main.read_text().replace('x + n', 'x * n'))
        self.assertIn('0lambda', self.timed()['generated'])
        self.assertEqual(self.invoke('build/probe').stdout, '24\n')

    def test_deep_inference(self):
        main = self.src / 'main.fl'
        chain = ''.join(f'fn f{i}() {{ f{i+1}() }}\n' for i in range(19999))
        main.write_text(chain + 'fn f19999() { 0 }\npub fn main() -> Int { f0() }\n')
        failure = self.invoke(FLINT, 'build', status=1)
        self.assertIn('inference too deep', failure.stderr)
        repair = {'path': 'src/main.fl', 'text': 'pub fn main() -> Int { 0 }'}
        editor = self.invoke(FLINT, 'editor', stdin='{}\n' + json.dumps(repair) + '\n')
        bad, good = map(json.loads, editor.stdout.splitlines())
        self.assertFalse(bad['ok'])
        self.assertIn('inference too deep', bad['diagnostic'])
        self.assertTrue(good['ok'], good)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
