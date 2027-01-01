"""Compare the Flint front end with the production Zig lexer and parser."""

import os
from pathlib import Path
import resource
import shutil
import subprocess
import sys
import tempfile
import unittest

import bootstrap


ROOT = Path(__file__).resolve().parents[1]


def run(command, project, mode, workers=2, preexec_fn=None):
    p = subprocess.run([*command, mode], cwd=project, capture_output=True,
                       env=dict(os.environ, FLINT_WORKERS=str(workers)), timeout=60,
                       preexec_fn=preexec_fn)
    return p.returncode, p.stdout, p.stderr


class FrontEnd(unittest.TestCase):
    def compare(self, project, mode, valid=True):
        expected = run([REFERENCE], project, mode)
        self.assertEqual(expected[0], 0 if valid else 1, expected[2])
        actual = run(FRONT, project, mode)
        self.assertEqual((actual[0], actual[2]), (expected[0], expected[2]))
        if actual[1] != expected[1]:
            # A self-parse can produce megabytes of output. Show the first
            # divergent record instead of diffing every subsequent line.
            i = next((i for i, (x, y) in enumerate(zip(actual[1], expected[1])) if x != y),
                     min(len(actual[1]), len(expected[1])))
            context = slice(max(0, i - 60), i + 100)
            self.fail(f'{mode} at byte {i}: Flint {actual[1][context]!r}, Zig {expected[1][context]!r}')
        return expected

    def test_projects(self):
        for project in [ROOT / 'compiler', *sorted((ROOT / 'examples').glob('*/flint.toml'))]:
            if project.is_file():
                project = project.parent
            with self.subTest(project=project.name):
                self.compare(project, '--tokens')
                self.compare(project, '--tree')
                count = len(list((project / 'src').rglob('*.fl')))
                self.assertEqual(run(FRONT, project, '--serial'), (0, f'ok={count}\n'.encode(), b''))

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = Path(tmp.name)
        self.src = self.project / 'src'
        self.src.mkdir()
        self.manifest = self.project / 'flint.toml'
        self.manifest.write_text('name="probe"\n')

    def test_comment_boundaries(self):
        # Both LF and non-ASCII must stop a scan in any lane. The emoji
        # takes four bytes but advances the diagnostic column only once.
        path = self.src / 'main.fl'
        path.write_text(''.join('a//' + 'x' * n + '🙂' + 'y' * n + '\n'
                                for n in range(14, 49)) + 'last')
        _, tokens, _ = self.compare(self.project, '--tokens')
        self.assertEqual(tokens.count(b' 1:a\n'), 35)
        self.assertIn(b'name 36 1 4:last\n', tokens)
        path.write_bytes(b'//' + b'x' * 31 + '🙂'.encode() + b'y' * 16 + b'\xff' + b'z' * 16)
        _, _, error = self.compare(self.project, '--tokens', False)
        self.assertIn(b'main.fl:1:51:', error)

    def test_symbol_spelling(self):
        # Exercise both widths of each operator and distinguish the newline
        # inside a string from the gap after a comment (src/parser.zig).
        (self.src / 'main.fl').write_text('''@(){}[],:+*% / // 🙂
- -> |> | || && . .. = == < <= <- > >= ! != "a
b" 001"é🙂"fn2"" /name
+. -. *. /. <. <=. >. >=. 1. 1._2 7.0e-2 1_000 0x_Ff 0O17 0B10_01''')
        self.compare(self.project, '--tokens')

    def test_syntax(self):
        # Include constructs the compiler sources need not use themselves.
        for text in [r'''// café 🙂
@deprecated("Use Box instead")
pub opaque type Hidden { Hidden(value: String) }
const packet = <<1:4, "Δ":utf16-little, 1.5:float-32>>
fn read(data: BitArray) {
  case data { <<n:4, x:size(n)-signed, rest:bits>> -> #(x, rest) _ -> #(0, <<>>) }
}
fn fail(x) { case x { 0 -> panic 1 -> todo _ -> panic as "unexpected" } }
fn unpack(xs) {
  let assert [first, ..]: List(String) = xs as "empty"
  assert first == "\u{1f600}" as "unexpected"
  first
}
pub type Pair(a, b) { Both(left: a, right: b) }
@export(c, "test") @no_suspend pub fn f(@borrow x: Int, @noescape k: @no_suspend fn(Int) -> Int) -> Int {
  let s = "é\n\"\\\r\t"
  case x { 0 -> 1 -2 -> -9223372036854775808 _ -> 3 - 2 - 1 * 4 / 2 % 3 }
}''', '''import flint/task
fn numbers(x) {
  let limits = #(-0x8000_0000_0000_0000, 0x7fff_ffff_ffff_ffff, 0b101, 0O7)
  case x { 0.0 -> -1.2e-3 -1.5 -> 1.0e_2 _ -> 1.2 +. x *. 1.0e-999 }
}
fn f(x) { task.all { x, x + 1 } }
fn g(xs) { xs |> task.map_limit(fn(n) { n }, concurrency: 2) }
fn logic(x) { !False || x + 1 |> sub(9, _) == 2 && !!True }
fn trace(x) { echo x + 1 as "sum" x |> echo as { "input" } |> add(2) |> echo }
fn capture(x) { let f = sub(_, x) x |> map(_, f) |> apply(sub(2, _), _) }
fn h(xs) { case xs { [x, ..rest] -> [x, x, ..rest] [] -> [] } }
fn head(xs) { case xs { [x, _, ..,] -> x [x, ..] -> x [] -> 0 } }
fn pair(p: #(Int, String)) { let #(a, b) = p case a, b {
  1, "a" <> rest as text | 2, "b" <> rest as text if a > 0 -> #(rest, text)
  _, _ -> #(b, b)
} }
fn swap(from pair: Pair(Int, Int)) {
  let Both(right:, ..) = pair
  Both(..pair, right: pair.left, left: #(0, right).1)
}
fn i() { 2\n-1 } fn j() { 2\n- 1 }''',
                     # src/parser.zig: only a qualified name starts a task group.
                     '''import flint/task.{all, try_all as x}
fn f(x) { case x { 1 -> 2 _ -> 3 } }
fn g() { let x = 1 case x { 1 -> 2 _ -> 3 } }
fn h() { all { 1 } }''',
                     'fn f() { "🙂\x00" }\r\nfn g() { use a <- f() use <- g() unsafe { a } }',
                     'fn f() { 1' + ' + 1' * 255 + ' }']:
            with self.subTest(source=text[:35]):
                (self.src / 'main.fl').write_text(text)
                self.compare(self.project, '--tokens')
                self.compare(self.project, '--tree')

    def test_callback_types(self):
        # src/frontend_reference.zig: ref emits each callback's own flags,
        # then its parameters and result in order. Keep every slot distinct.
        (self.src / 'main.fl').write_text('''type Handler(a) {
  Handler(run: @native_only fn(a, @no_suspend fn(Int) -> String) -> fn() -> Result(a, io.Error))
}
@no_suspend @export(c, "invoke") @native_only pub fn apply(
  @noescape @borrow k: fn(Bool) -> @native_only fn(Bytes) -> Int, flag: Bool
) -> @native_only fn(Bytes) -> Int { k(flag) }''')
        self.compare(self.project, '--tree')

    def test_pattern_locations(self):
        # src/parser.zig: list anchors the first cell at '[', subsequent
        # cells at their heads and the implicit empty tail at ']'.
        (self.src / 'main.fl').write_text(r'''fn read(xs) {
  case xs {
    [row.Tag("a\nb", -7),
      Some([x, ..rest]),
    ] -> x
    _ -> 0
  }
}''')
        self.compare(self.project, '--tree')

    def test_piped_use(self):
        # src/parser.zig: expression prepends the pipe input; statements
        # appends the use callback after the provider's explicit arguments.
        (self.src / 'main.fl').write_text('''import flint/task
fn run(path) {
  use @borrow db: store.Db, id: Int <- path |> store.open(42)
  task.try_all {
    fetch(db, id),
    fetch(db, id + 1),
    fallback(db),
  }
}''')
        self.compare(self.project, '--tree')

    def test_errors(self):
        for data in [b'// \xc0\x80', b'// ' + b'a' * 257 + '🙂'.encode() + b'b\0\xff',
                     b'fn f(){"\xf0\x9f"}', b'"unterminated', b'"\\z"', b'&', b'123x',
                     '"é🙂"name'.encode() + b'\xff', '"é🙂'.encode() + b'\\']:
            with self.subTest(data=data):
                (self.src / 'main.fl').write_bytes(data)
                self.compare(self.project, '--tokens', False)
                self.compare(self.project, '--tree', False)
        for text in ['import missing', 'import a/', 'fn f(){ "🙂" + }', 'fn f(){ 9223372036854775808 }',
                     'type Box(a,a) { Box(a) }', 'type Box(X) {}', 'type Empty {}', '@bad fn f(){ 1 }',
                     'fn f(@borrow @borrow x){ x }', 'fn f(){ use x <- 1 x }', 'fn f(){ let n = }',
                     'fn f(){ case 1 {} }', 'fn f(){ [1, ..x, y] }', 'fn f(){ 1 |> }', 'fn f( { !',
                     'fn f(){ [1, ..] }', 'fn f(xs){ case xs { [1, .., x] -> x } }',
                     '@ex🙂ort', 'fn f(@b&row n) { n }', 'fn f(){ use <- a & }',
                     'import flint/task fn f(){ task.all {} & }', 'fn f(){ g(_, _) }',
                     'fn f(){ x |> g(_, _) }', 'fn f(){ True && }', 'fn f(){ ! }',
                     'fn f(){ echo }', 'fn f(){ 1 |> echo as }',
                     'fn f(){ 1__0 }', 'fn f(){ 0x }', 'fn f(){ 0o8 }', 'fn f(){ 1.0e- }',
                     'fn f(){ 0x8000_0000_0000_0000 }', 'fn f(){ 1.0e999 }',
                     r'fn f(){ "\u{}" }', r'fn f(){ "é\u{D800}" }', r'fn f(){ "\u{110000}" }',
                     r'fn f(){ "\u{0000000}" }', r'fn f(){ "\u{abc" }', 'fn f(){ assert }',
                     'fn f(){ 1' + ' + 1' * 256 + ' }', 'fn f(){ ' + '(' * 257 + '1' + ')' * 257 + ' }']:
            with self.subTest(source=text[:35]):
                (self.src / 'main.fl').write_text(text)
                self.compare(self.project, '--tree', False)

    def test_first_diagnostic(self):
        # src/parser.zig: binary peeks past the number for '-' but not '+'.
        # parse calls checkDepth only after function advances past the brace.
        deep = 'fn f(){ 1' + ' + 1' * 256 + ' }'
        for text, message in [('fn f(){ 1 - 9223372036854775808 & }', b"expected '&&'"),
                              ('fn f(){ 1 + 9223372036854775808 & }', b'Int literal out of range'),
                              (deep, b'nesting too deep'), (deep + ' &', b"expected '&&'"),
                              # A float's '.' and 'e' must not fold into digits.
                              ('fn f(){ <<1:0_0.5>> }', b'expected an integer'),
                              ('fn f(){ <<1:size(1)-unit(0_0.5e1)>> }', b'expected an integer'),
                              ('fn f(){ <<1:1.5>> }', b'expected an integer')]:
            (self.src / 'main.fl').write_text(text)
            expected = run([REFERENCE], self.project, '--tree')
            self.assertEqual(expected[0], 1)
            self.assertIn(message, expected[2])
            for mode in ('--serial', '--parallel'):
                with self.subTest(source=text[-32:], mode=mode):
                    self.assertEqual(run(FRONT, self.project, mode), expected)

    @unittest.skipUnless(sys.platform == 'linux', 'requires Linux address-space limits')
    def test_early_error_memory(self):
        # src/parser.zig: identifier rejects '(' without scanning the suffix.
        # Run serially so worker stack reservations do not count against the cap.
        def limit_memory():
            resource.setrlimit(resource.RLIMIT_AS, (128 << 20, 128 << 20))

        (self.src / 'main.fl').write_text('fn ( ' + '()' * 400_000)
        expected = run([REFERENCE], self.project, '--tree')
        self.assertEqual(expected[0], 1)
        self.assertIn(b'expected a name', expected[2])
        self.assertEqual(run(FRONT, self.project, '--serial', preexec_fn=limit_memory), expected)

    def test_unrelated_filename(self):
        # src/project.zig: Snapshot.read filters regular files by byte suffix.
        (self.src / os.fsdecode(b'\xff.txt')).write_text('!')
        (self.src / 'main.fl').write_text('fn f(){ 1 }')
        self.compare(self.project, '--tree')
        for mode in ('--serial', '--parallel'):
            self.assertEqual(run(FRONT, self.project, mode), (0, b'ok=1\n', b''))

    def test_module_names(self):
        # src/project.zig validModuleName: each segment is an import name.
        for name in ('.fl', 'foo.test.fl', '0closures.fl', 'Main.fl', 'shop/_price.fl'):
            with self.subTest(name=name):
                shutil.rmtree(self.src)
                path = self.src / name
                path.parent.mkdir(parents=True)
                path.write_text('fn f(){ 1 }')
                _, _, error = self.compare(self.project, '--tree', False)
                self.assertIn(b':1:1: invalid module name', error)

    def test_manifest_comments(self):
        # A quoted hash belongs to the value. Ignore only comment bytes and
        # keep the next line's location if it contains a diagnostic.
        (self.src / 'main.fl').write_text('fn f(){ 1 }')
        manifest = b"#\xff\nname='probe'\nversion='a#b' #\xfe\n"
        self.manifest.write_bytes(manifest)
        self.compare(self.project, '--tree')
        self.manifest.write_bytes(manifest + b'bad')
        self.compare(self.project, '--tree', False)

    def test_manifest_limit(self):
        # src/project.zig readManifest uses Zig 0.17.1 Io.Dir.readFileAlloc:
        # reaching the limit already fails. src/main.zig prints the error name.
        (self.src / 'main.fl').write_text('pub fn main() -> Int { 0 }')
        limit = 1 << 20
        for size in (limit - 1, limit, limit + 1):
            self.manifest.write_bytes(b'name="probe"\n#'.ljust(size, b'x'))
            expected = run([flint], self.project, 'check')
            if size < limit:
                self.assertEqual(expected[0], 0, expected[2])
                expected = (0, b'ok=1\n', b'')
            else:
                self.assertEqual(expected, (1, b'', b'StreamTooLong\n'))
            for mode in ('--serial', '--parallel'):
                with self.subTest(size=size, mode=mode):
                    self.assertEqual(run(FRONT, self.project, mode), expected)

    def test_graph(self):
        (self.src / 'a').mkdir()
        (self.src / 'a/b.fl').write_text('import shared')
        (self.src / 'a.fl').write_text('import shared\nimport a/b')
        (self.src / 'shared.fl').write_text('')
        (self.src / 'loop').symlink_to(self.src)
        os.mkfifo(self.src / 'blocked.fl')
        self.compare(self.project, '--tree')
        (self.src / 'shared.fl').write_text('import a')
        self.compare(self.project, '--tree', False)
        (self.src / 'shared.fl').write_text('import c/math')
        self.manifest.write_text('name="probe"\n[c.math]\nheaders=["math.h"]\n')
        self.compare(self.project, '--tree')
        self.manifest.write_text('name="probe"\n[c.math]\n')
        self.compare(self.project, '--tree', False)
        (self.src / 'shared.fl').write_text('!')
        self.compare(self.project, '--tree', False)

    def test_long_block(self):
        # Verify source order and coordinates across both kinds of statement,
        # including a column beyond 16 bits and the final use continuation.
        (self.src / 'main.fl').write_text('fn run() {\n' + ' ' * 65536 +
            'let first = 1\n' + 'first\n' * 4096 + 'let last = 2\nuse x <- f(last)\nx\n}')
        self.compare(self.project, '--tree')

    def test_order(self):
        # The later path fails immediately. Sorting just directory names
        # instead of complete paths would also choose the wrong diagnostic.
        (self.src / 'a').mkdir()
        (self.src / 'a/b.fl').write_text('!')
        (self.src / 'a.fl').write_text('// 🙂\n' * 4096 + 'fn f() { 1 + }')
        expected = self.compare(self.project, '--tree', False)
        self.assertIn(b'src/a.fl:4097:', expected[2])
        for workers in (1, 2, 4):
            for mode in ('--parallel', '--serial'):
                self.assertEqual(run(FRONT, self.project, mode, workers), expected)


if __name__ == '__main__':
    flint, REFERENCE = map(lambda p: Path(p).resolve(), sys.argv[1:3])
    with tempfile.TemporaryDirectory() as tmp:
        stage = Path(tmp) / 'compiler'
        shutil.copytree(ROOT / 'compiler', stage, ignore=shutil.ignore_patterns('build'))
        (stage.parent / 'src').symlink_to(ROOT / 'src')
        # Keep debug coverage and reuse the release bootstrap for both suites.
        subprocess.run([flint, 'build'], cwd=stage, check=True, timeout=180)
        fronts = bootstrap.stages(Path(tmp), flint)
        for front in [stage / 'build/front', *fronts]:
            FRONT = [front]
            if not unittest.main(argv=[sys.argv[0]], exit=False).result.wasSuccessful():
                sys.exit(1)

        bootstrap.conformance(flint, fronts)
        subprocess.run([sys.executable, ROOT / 'tests/gleam.py', fronts[-1], '--front'], check=True)
        # Stage 2 has both packaged runtime objects and no support.c. Use
        # the same CLI fixtures as the seed, including resident sessions,
        # cache restarts, C hosts and failures that preserve prior outputs.
        for suite in ('projects', 'args', 'tasks', 'channels', 'exports', 'integration', 'identities',
                      'incremental', 'relink'):
            flags = ['--front'] if suite == 'incremental' else []
            subprocess.run([sys.executable, ROOT / f'tests/{suite}.py', fronts[1], *flags],
                           check=True, timeout=180)

        # The tree dump deliberately omits build metadata. Exercise the same
        # manifest API a code generator consumes, including linker order.
        (stage / 'src/main.fl').write_text(r'''import resolve
pub fn main() -> Nil {
  let text = "name='test-app'\n[c.z]\nlink=['z','a','z']\nheaders=['z.h','dir/a.h']\n[c.a]\nheaders=['b.h']\nlink=[]"
  case resolve.manifest(text) {
    Ok(resolve.Manifest("test-app", [
      resolve.Library("z", ["z.h", "dir/a.h"], resolve.Recipe([], [], [], ["z", "a", "z"], "", ""), Error(Nil), "", 2, _),
      resolve.Library("a", ["b.h"], resolve.Recipe([], [], [], [], "", ""), Error(Nil), "", 5, _)
    ])) -> Nil
    _ -> panic as "unexpected manifest or linker order"
  }
}''')
        subprocess.run([flint, 'run'], cwd=stage, check=True, timeout=60)
