"""ROADMAP 0.17.0: python3 tests/bootstrap.py /path/to/flint /path/to/front"""

from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
RECEIPT = (
    (b'200\n', 0, b'tax=26 total=226\n', b''),
    (b'-199\n', 0, b'tax=-25 total=-224\n', b''),
    (b'oops\n', 1, b'', b'invalid input\n'),
)


class Bootstrap(unittest.TestCase):
    def project(self, path=None):
        # Both compilers publish build/<name>. Never let one run the other's
        # binary or overwrite the front executable supplied on the command line.
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        if path:
            shutil.copy(ROOT / path / 'flint.toml', root)
            shutil.copytree(ROOT / path / 'src', root / 'src')
        else:
            (root / 'flint.toml').write_text('name = "probe"\n')
            (root / 'src').mkdir()
        return root

    def invoke(self, project, *command, stdin=b'', status=0):
        p = subprocess.run(command, cwd=project, input=stdin, capture_output=True, timeout=120)
        self.assertEqual(p.returncode, status, (command, p.stderr))
        return p

    def build(self, compiler, project, name, cases):
        if compiler == FLINT:
            self.invoke(project, compiler, 'check')
            self.invoke(project, compiler, 'build')
        else:
            self.invoke(project, compiler, '--check')
            ir = self.invoke(project, compiler, '--llvm').stdout
            self.assertRegex(ir, rb'(?m)^define ')
            self.invoke(project, 'clang', '-x', 'ir', '-c', '-', '-o', '/dev/null', stdin=ir)
            self.invoke(project, compiler, '--build')
        for stdin, status, stdout, stderr in cases:
            with self.subTest(stdin=stdin):
                p = self.invoke(project, project / 'build' / name, stdin=stdin, status=status)
                self.assertEqual((p.stdout, p.stderr), (stdout, stderr))

    def test_examples(self):
        # tests/batch.py: ordered joins, empty input and failure before output.
        batch = (
            (b'200 100 -199 0\n', 0, b'taxes=26,13,-25,0\n', b''),
            (b'', 0, b'taxes=\n', b''),
            (b'100 1x 200', 1, b'', b'invalid input\n'),
        )
        for name, cases in [('receipt', RECEIPT), ('batch', batch)]:
            for compiler in (FLINT, FRONT):
                with self.subTest(name=name, compiler=compiler):
                    self.build(compiler, self.project('examples/' + name), name, cases)

    def test_core(self):
        # Zig prints a CFG in execution order. Flint prints expression trees
        # in preorder. Compare the typed arithmetic in pricing, independent
        # of temporary IDs, block layout and unrelated library functions.
        project = self.project('examples/receipt')
        zig = self.invoke(project, FLINT, 'core').stdout
        front = self.invoke(project, FRONT, '--core').stdout
        zig_fn = zig.split(b'fn @fl_pricing_calculate_tax -> ')[1].split(b'\nfn ')[0]
        result = zig_fn.splitlines()[0]
        self.assertIn(b'type ' + result + b' Int\n', zig)
        typed = re.split(rb'(?m)^fn 0 0 \d+:pricing.calculate_tax\n', front)[1].split(b'\nfn ')[0]
        self.assertIn(b'type 0 0 3:Int\n', typed)
        ops = re.findall(rb'binary (\w+) ', zig_fn)
        self.assertEqual(ops, [b'mul', b'div'])
        self.assertEqual(re.findall(rb'(?m)^binary \d+ \d+ \d+:(\w+)', typed), ops[::-1])
        self.assertEqual(re.findall(rb'(?m)^constant \d+ \d+ \d+:(\d+)', typed),
                         re.findall(rb'constant (\d+)', zig_fn))

    def test_specialization(self):
        # tests/generic_types.py and src/list.fl: specialize unbox for both
        # scalar and owned payloads. Keep the captured string live across map.
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/data.fl').write_text('''pub type Box(a) { Box(a) }
type Swap(a, b) { Next(Swap(b, a)) Stop(a) }
pub fn unbox(x: Box(a)) -> a { case x { Box(v) -> v } }
''')
                (project / 'src/main.fl').write_text('''import data
import flint/io
import flint/list
import flint/string
pub fn main() -> Nil {
  let prefix = data.unbox(data.Box(string.concat("i", "=")))
  let labels = list.map(["a", "bc"], fn(s) { string.concat(prefix, s) })
  io.println(list.fold(labels, "", fn(acc, s) { string.concat(acc, s) }))
  io.println(prefix)
  io.println_int(data.unbox(data.Box(42)))
}
''')
                self.build(compiler, project, 'probe', [(b'', 0, b'i=ai=bc\ni=\n42\n', b'')])

    def test_recursion(self):
        # src/tail.zig: the recursive call needs both old arguments before
        # assigning either new value. An odd count makes the swap observable.
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/main.fl').write_text('''import flint/io
fn swap(n: Int, a: Int, b: Int) -> Int {
  case n { 0 -> a * 10 + b _ -> swap(n - 1, b, a) }
}
fn sum(n: Int) -> Int { case n { 0 -> 0 _ -> n + sum(n - 1) } }
pub fn main() -> Nil {
  io.println_int(swap(10001, 2, 7))
  io.println_int(sum(10))
}
''')
                self.build(compiler, project, 'probe', [(b'', 0, b'72\n55\n', b'')])

    def test_rejected(self):
        # src/contracts.zig: suspension propagates through private helpers;
        # native placement is a separate restriction even without suspension.
        for source, diagnostic in [
            ('fn main() -> Int { 0 }', b'pub fn main'),
            ('fn plus_one(x) { x + 1 } pub fn main() -> Int { plus_one("x") }', b'type mismatch'),
            ('pub fn main() -> Int { case True { False -> 1 } }', b'non-exhaustive'),
            ('import flint/task type Box { Box(fn(Int) -> Int) } fn id(x: Int) -> Int { x } '
             'pub fn main() -> Nil { let rows = task.map([Box(id)], fn(_) { 1 }) Nil }', b'shareable'),
            ('pub fn main() -> Int { False }', b'type mismatch'),
            ('type A(a) { A(fn() -> B(a)) } type B(b) { B(A(Result(b, b))) } '
             'pub fn main() -> Int { 0 }', b'expanding recursive type'),
            ('type Box(a) { Box(a) }\nfn bad() -> Box(Int) { Box(False) }\n'
             'pub fn main() -> Int { 0 }', b'type mismatch'),
            ('pub fn wait() -> Int { 1 }\nfn helper() { wait() }\n'
             '@no_suspend pub fn main() -> Int { helper() }', b'@no_suspend'),
            ('@native_only @no_suspend fn local() -> Int { 1 }\n'
             'pub fn main() -> Int { local() }', b'@native_only'),
        ]:
            project = self.project()
            (project / 'src/main.fl').write_text(source + '\n')
            for compiler, mode in [(FLINT, 'check'), (FRONT, '--check')]:
                with self.subTest(compiler=compiler, source=source):
                    err = self.invoke(project, compiler, mode, status=1).stderr
                    self.assertIn(b'main.fl:', err)
                    self.assertIn(diagnostic, err)

    def test_failed_link_preserves_output(self):
        project = self.project('examples/receipt')
        build = project / 'build'
        build.mkdir()
        binary = build / 'receipt'
        binary.write_bytes(b'previous executable')
        # Remove Clang from PATH after checking has succeeded. No shell or
        # compiler installed on the host should mask this failure.
        self.invoke(project, FRONT, '--check')
        p = subprocess.run([FRONT, '--build'], cwd=project, env={'PATH': str(build)},
                           capture_output=True, timeout=30)
        self.assertEqual(p.returncode, 1)
        self.assertIn(b'clang', p.stderr)
        self.assertEqual(binary.read_bytes(), b'previous executable')
        self.assertEqual(list(build.iterdir()), [binary])

    def test_self_build(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        (root / 'src').symlink_to(ROOT / 'src')
        project = root / 'compiler'
        shutil.copytree(ROOT / 'compiler', project, ignore=shutil.ignore_patterns('build'))
        self.invoke(project, FRONT, '--check')
        self.invoke(project, FRONT, '--build')
        self.build(project / 'build/front', self.project('examples/receipt'), 'receipt', RECEIPT)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    FRONT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
