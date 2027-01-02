"""ROADMAP 0.18.0: python3 tests/bootstrap.py /path/to/flint [packaged-front]

ROADMAP 0.22.0: python tests/bootstrap.py --windows path/to/front.exe runs
the conformance suite natively on Windows. The workflow has already built
and compared stages 1 to 3, and without Zig one self-hosted front serves as
both the `flint` subcommand CLI and the `--mode` CLI.
"""

from concurrent.futures import ThreadPoolExecutor, as_completed
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
EXE = '.exe' if os.name == 'nt' else ''
RECEIPT = (
    (b'200\n', 0, b'tax=26 total=226\n', b''),
    (b'-199\n', 0, b'tax=-25 total=-224\n', b''),
    (b'oops\n', 1, b'', b'invalid input\n'),
)

# A polymorphic combinator and a wrapper whose callback borrows a handle.
SQLITE = '''import sqlite
@native_only @no_suspend
fn apply(f: @native_only @no_suspend fn(@native_only @no_suspend fn(a) -> b) -> c, x: @native_only @no_suspend fn(a) -> b) -> c { f(x) }
@native_only @no_suspend
fn open(cb: @native_only @no_suspend fn(sqlite.Connection) -> Result(a, sqlite.Error)) -> Result(a, sqlite.Error) { sqlite.with_connection("x.db", cb) }
@native_only @no_suspend
'''
SQLITE_MODULE = '''@scoped
pub opaque type Connection { RawConnection(Int) }
pub type Error { NoRow }
@native_only @no_suspend
pub fn with_connection(path: String, @noescape body: @native_only @no_suspend fn(Connection) -> Result(a, Error)) -> Result(a, Error) {
  let db = RawConnection(0)
  let out = body(db)
  let _ = close(db)
  out
}
@native_only @no_suspend
pub fn exec(@borrow db: Connection, sql: String) -> Result(Nil, Error) { Ok(Nil) }
@native_only @no_suspend
fn close(db: Connection) -> Connection { db }
'''


class Bootstrap(unittest.TestCase):
    def project(self, path=None):
        # Both compilers publish build/<name>. Never let one run the other's
        # binary or overwrite a compiler under test.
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
        # Windows resolves a relative program against this process's
        # directory, not cwd, and published programs end in .exe.
        program = Path(command[0])
        if not program.is_absolute() and program.parts[0] == 'build':
            program = project / program
        if program.is_absolute() and program.is_relative_to(project):
            command = (program.with_name(program.name + EXE), *command[1:])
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
            self.invoke(project, 'clang', '-x', 'ir', '-c', '-', '-o', os.devnull, stdin=ir)
            self.invoke(project, compiler, '--build')
        for stdin, status, stdout, stderr in cases:
            with self.subTest(stdin=stdin):
                p = self.invoke(project, project / 'build' / name, stdin=stdin, status=status)
                self.assertEqual((p.stdout, p.stderr), (stdout, stderr))

    def test_editor_file_uris(self):
        # Exercise both path conventions without a network share or a second OS.
        project = self.project()
        shutil.copy(ROOT / 'compiler/src/editor_path.fl', project / 'src')
        (project / 'src/main.fl').write_text(r'''import editor_path as uri
pub fn main() -> Nil {
  assert uri.decode_on(True, "file:///c%3A/proj/src/main.fl") == Ok("C:/proj/src/main.fl")
  assert uri.decode_on(True, "file:///C:/proj/src/main.fl") == Ok("C:/proj/src/main.fl")
  assert uri.decode_on(False, "file:///c%3A/proj/src/main.fl") == Ok("/c:/proj/src/main.fl")
  assert uri.encode_on(True, "c:\\a b\\main.fl") == "file:///C:/a%20b/main.fl"
  assert uri.decode_on(True, "file:///C:/a%5Cb.fl") == Ok("C:/a/b.fl")
  assert uri.decode_on(False, "file:///a%5Cb.fl") == Ok("/a\\b.fl")
  assert uri.encode_on(True, "\\\\server\\share\\café.fl") == "file://server/share/caf%C3%A9.fl"
  assert uri.decode_on(True, "file://server/share/../caf%C3%A9.fl") == Ok("//server/share/café.fl")
  assert uri.decode_on(False, "file://server/share/a.fl") == Error(Nil)
  Nil
}
''', encoding='utf-8')
        self.build(FRONT, project, 'probe', [(b'', 0, b'', b'')])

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

    def test_standalone_interpreter(self):
        project = self.project('examples/receipt')
        for stdin, status, stdout, stderr in RECEIPT:
            p = subprocess.run([FRONT, 'interpret'], cwd=project, env=bare(''),
                               input=stdin, capture_output=True, timeout=15)
            self.assertEqual((p.returncode, p.stdout, p.stderr), (status, stdout, stderr))
        self.assertFalse((project / 'build').exists())

    def test_formatted_receipt(self):
        for compiler, command in [(FLINT, 'fmt'), (FRONT, '--fmt')]:
            with self.subTest(compiler=compiler):
                project = self.project('examples/receipt')
                pricing = project / 'src/pricing.fl'
                pricing.write_text('pub fn calculate_tax(amount:Int)->Int{amount*13/100}')
                self.assertIn(b'src/pricing.fl', self.invoke(project, compiler, command).stdout)
                self.invoke(project, FLINT, 'fmt', '--check')
                self.invoke(project, FRONT, '--fmt', '--check')
                self.build(compiler, project, 'receipt', RECEIPT)

    def test_core(self):
        # Zig prints a CFG in execution order. Flint prints expression trees
        # in preorder. Compare the typed arithmetic in pricing, independent
        # of temporary IDs, block layout and unrelated library functions.
        if str(FLINT) == str(FRONT):
            self.skipTest('--windows has no Zig compiler to compare with')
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
fn double(n: Int) -> Int { n * 2 }
pub fn main() -> Nil {
  let prefix = data.unbox(data.Box(string.append("i", "=")))
  let labels = list.map(["a", "bc", "d", "ef", "g", "hi", "j"], fn(s) {
    io.println(s)
    string.append(prefix, s)
  })
  io.println(list.fold(labels, "", fn(acc, s) { string.append(acc, s) }))
  io.println(prefix)
  io.println_int(data.unbox(data.Box(42)))
  let add = fn(n) { n + 1 }
  let values = list.map(list.map([1, 3], add), double)
  io.println_int(list.fold(values, add(4), fn(a, b) { a + b }))
  let suffix = string.append("!", "?")
  let label = fn(s) { string.append(s, suffix) }
  io.println(list.map_reduce(["a", "bc"], "", label, string.append))
  // The inner call consumes the binding before the outer call starts.
  io.println(label(label("z")))
}
''')
                expected = b'a\nbc\nd\nef\ng\nhi\nj\ni=ai=bci=di=efi=gi=hii=j\ni=\n42\n17\na!?bc!?\nz!?!?\n'
                self.build(compiler, project, 'probe', [(b'', 0, expected, b'')])

    def test_fold_order(self):
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/data.fl').write_text('pub fn digit(a: Int, x: Int) { a * 10 + x }\n')
                (project / 'src/main.fl').write_text('''import data
import flint/io
import flint/list
import flint/string
fn trace(x: Int) { io.println_int(x) x }
fn dynamic(xs: List(Int), step: fn(Int, Int) -> Int) { list.fold(xs, 3, step) }
fn digits(xs: List(Int), limit: Int) {
  xs |> list.map(fn(x) { x % 10 }) |> list.filter(fn(x) { x >= limit })
     |> list.fold(7, fn(a, x) { data.digit(a, trace(x)) + limit })
}
pub fn main() {
  io.println_int(digits([], 2))
  io.println_int(digits([-3, 11], 2))
  io.println_int(digits([12, 11, 23], 2))
  let xs = [1, 2]
  io.println_int(dynamic(xs, data.digit))
  let suffix = string.append("!", "?")
  io.println(list.fold(["a", "b"], "", fn(a, x) { a <> x <> suffix }))
  let offset = 10
  io.println_int(xs |> list.map(fn(x) { trace(x) })
    |> list.filter(fn(x) { trace(x + 20) > 0 })
    |> list.fold(trace(5), fn(a, x) { a + trace(x + offset) }))
  io.println_int(list.map_reduce(xs, 5, fn(x) { let offset = x trace(offset) },
    fn(a, x) { a + trace(x + offset) }))
  io.println_int(list.fold(list.map(xs, fn(x) { x / 2 }), 4, data.digit))
  // The second map overflows before the first reducer can panic.
  [0, 9223372036854775807] |> list.map(fn(x) { x + 1 })
    |> list.fold(0, fn(a, x) { panic as "reducer ran early" })
}
''')
                self.build(compiler, project, 'probe', [])
                p = self.invoke(project, project / 'build/probe', status=70)
                self.assertTrue(p.stderr.endswith(b': integer overflow\n'), p.stderr)
                self.assertEqual(p.stdout, b'7\n7\n2\n3\n745\n312\na!?b!?\n'
                                 b'1\n2\n21\n22\n5\n11\n12\n28\n1\n11\n2\n12\n28\n401\n')

    def test_producer_order_and_shared_tails(self):
        project = self.project()
        (project / 'src/main.fl').write_text('''import flint/io
import flint/int
import flint/list
fn trace(x: Int) { io.println_int(x) x }
fn noisy(n: Int, xs: List(Int)) -> List(Int) {
  case n { 0 -> xs _ -> noisy(n - 1, [trace(n), ..xs]) }
}
fn quiet(n: Int, xs: List(Int)) -> List(Int) {
  case n { 0 -> xs _ -> quiet(n - 1, [(n - 1) % 7, ..xs]) }
}
pub fn main() {
  let assert Ok(line) = io.read_line()
  let assert Ok(n) = int.parse(line)
  io.println_int(list.fold(quiet(n, []), 3, fn(a, x) { (a * 13 + x + n) % 997 }))
  io.println_int(list.fold(noisy(n, []), trace(0), fn(a, x) { a + trace(x) }))
  let tail = list.map([1, 2, 3], fn(i) { line <> int.to_string(trace(i)) })
  assert list.reverse([line, ..tail]) == [line <> "3", line <> "2", line <> "1", line]
  let kept = list.filter([line, ..tail], fn(x) { x != line <> "2" })
  assert kept == [line, line <> "1", line <> "3"]
  assert list.filter(kept, fn(x) { x == "" }) == []
  assert tail == [line <> "1", line <> "2", line <> "3"]
}
''')
        cases = []
        for n in (0, 1, 15, 16, 17, 511, 512, 513):
            a = 3
            for i in range(n):
                a = (a * 13 + i % 7 + n) % 997
            trace = [a, *range(n, 0, -1), 0, *range(1, n + 1), n * (n + 1) // 2, 1, 2, 3]
            cases.append((f'{n}\n'.encode(), 0, b''.join(b'%d\n' % x for x in trace), b''))
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                self.build(compiler, project, 'probe', cases)
                p = self.invoke(project, project / 'build/probe', stdin=b'-9223372036854775808\n', status=70)
                self.assertEqual(p.stdout, b'')
                self.assertTrue(p.stderr.endswith(b': integer overflow\n'), p.stderr)

    def test_variant_chains(self):
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/main.fl').write_text('''import flint/io
import flint/result as r
import flint/option as o
fn trace(s: String) { io.println(s) s }
fn mapped(x: Result(String, String), suffix: String) {
  x |> r.map(fn(s) { trace(s <> suffix) })
    |> r.map_error(fn(s) { trace(s <> "!") })
    |> r.map(fn(s) { s <> suffix })
    |> r.lazy_unwrap(fn() { trace("fallback") })
}
fn keep(x: o.Option(String), suffix: String) {
  x |> o.map(fn(s) { s <> suffix }) |> o.map(trace)
}
fn change(x: Result(String, Int)) -> Result(Bool, Int) {
  x |> r.map(fn(s) { s == "yes" }) |> r.try(fn(b) { Error(42) })
}
fn stop(x: String) -> Result(String, String) { panic as x }
fn skip(x: String) -> o.Option(String) { panic as x }
pub fn main() {
  let suffix = "a" <> "b"
  io.println(mapped(Ok("x"), suffix))
  io.println(mapped(Error("bad"), suffix))
  let saved = keep(o.Some("z"), suffix)
  assert saved == o.Some("zab")
  assert keep(o.None, suffix) == o.None
  assert change(Ok("yes")) == Error(42)
  assert change(Error(7)) == Error(7)
  assert o.then(o.map(o.None, trace), skip) == o.None
  assert r.try(r.map(Error(trace("early")), trace), stop) == Error("early")
  assert r.try_recover(r.map_error(Error("e"), trace), fn(e) { Ok(e) }) == Ok("e")
  assert r.unwrap(r.map(Ok("ok"), trace), trace("eager")) == "ok"
  assert o.unwrap(o.map(o.Some(trace("source")), trace), suffix) == "source"
  io.println(suffix)
}
''')
                expected = b'xab\nxabab\nbad!\nfallback\nfallback\nzab\nearly\ne\nok\neager\nsource\nsource\nab\n'
                self.build(compiler, project, 'probe', [(b'', 0, expected, b'')])

    def test_standalone_result_callbacks(self):
        # The callback's captures stay in the caller's scope: each must still
        # be live after the call, released once on the arm that skips it, and
        # survive in a closure the callback returns.
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/result.fl').write_text('''import flint/result
pub fn try(x: Result(a, e), f: fn(a) -> Result(b, e)) -> Result(b, e) {
  let first = result.try(x, f)
  case first { Ok(_) -> result.try(x, f) Error(_) -> first }
}
''')
                (project / 'src/main.fl').write_text('''import flint/io
import flint/int
import flint/option as o
import flint/result as r
import result
fn trace(s: String) { io.println(s) s }
fn source(s: String) -> Result(String, String) {
  case trace(s) { "bad" -> Error(s <> "!") _ -> Ok(s <> "?") }
}
fn join(s: String, suffix: String) -> Result(Int, String) {
  use x <- r.try(source(s))
  use suffix <- r.try(Ok(trace(x <> suffix)))
  case suffix == "panic?ab" { True -> panic as "callback" False -> Ok(1) }
}
fn later(s: String, suffix: String) -> Result(fn(String) -> String, String) {
  use x <- r.try(source(s))
  Ok(fn(y) { x <> suffix <> y })
}
fn factory(suffix: String) -> fn(String) -> Result(String, String) {
  let _ = trace("factory")
  fn(x) { Ok(x <> suffix) }
}
fn count(n: Int, acc: Int, suffix: String) -> Int {
  case n {
    0 -> acc
    _ -> count(n - 1, acc + r.unwrap(r.try(int.parse("3"), fn(x) { case suffix { "ab" -> Ok(x + n) _ -> Error(Nil) } }), 0), suffix)
  }
}
pub fn main() {
  let suffix = "a" <> "b"
  assert join("x", suffix) == Ok(1)
  assert join("bad", suffix) == Error("bad!")
  let assert Ok(f) = later("z", suffix)
  io.println(f("1") <> f("2"))
  assert r.try(source("bad"), factory(suffix)) == Error("bad!")
  assert result.try(Ok(1), fn(x) { trace(suffix) |> Ok }) == Ok("ab")
  assert o.then(o.Some(suffix), fn(x) { o.Some(x <> suffix) }) == o.Some("abab")
  assert o.then(o.None, fn(x) { o.Some(x + 1) }) == o.None
  assert r.try_recover(source("bad"), fn(e) { Ok(e <> suffix) }) == Ok("bad!ab")
  assert r.map(Ok(suffix), fn(x) { #(x, suffix) }) == Ok(#("ab", "ab"))
  assert r.map_error(Ok(suffix), fn(x) { x + 1 }) == Ok("ab")
  assert r.lazy_unwrap(source("bad"), fn() { trace(suffix) }) == "ab"
  io.println_int(count(100000, 0, suffix))
  assert join("panic", suffix) == Ok(0)
}
''')
                expected = b'x\nx?ab\nbad\nz\nz?ab1z?ab2\nbad\nfactory\nab\nab\nbad\nbad\nab\n5000350000\npanic\npanic?ab\n'
                self.invoke(project, compiler, 'build')
                p = self.invoke(project, project / 'build/probe', status=70)
                self.assertEqual(p.stdout, expected)
                self.assertIn(b'callback', p.stderr)

    def test_branches_pass_fields(self):
        # A branch can hand its fields straight to the code that takes them
        # apart. Names bound on the way mustn't hide that code's own, an
        # ignored field still runs, and each path releases what it skips.
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/main.fl').write_text('''import flint/io
import flint/int
import flint/result
import flint/string
type Parsed { Parsed(String, Int) }
type Shape { Dot Line(Int) Box(String, String) }
fn trace(s: String) { io.println(s) s }
fn loud(n: Int) { io.println_int(n) n }
fn order(flag: Int, name: String) -> String {
  let #(name2, _, size) = case flag {
    0 -> #(trace(name <> "0"), loud(10), loud(11))
    1 -> { let name = trace("inner") #(name <> "1", loud(20), loud(21)) }
    _ -> made(name)
  }
  name <> "/" <> name2 <> "/" <> int.to_string(size)
}
fn made(name: String) -> #(String, Int, Int) { let t = #(name <> "!", 30, 31) io.println(t.0) t }
fn nested(a: Int, b: Int, keep: String) -> String {
  let shape = case a {
    0 -> Dot
    1 -> case b { 0 -> Line(b - 5) _ -> Box(keep, trace(keep <> "b")) }
    _ -> case Line(a) { Line(keep) -> Line(keep * 2) other -> other }
  }
  case case shape { Line(n) if n > 9 -> Box("big", keep) other -> other } {
    Dot -> keep
    Line(n) -> keep <> int.to_string(n)
    Box(x, y) -> x <> "," <> y <> "," <> keep
  }
}
fn head(s: String) -> Result(Parsed, String) {
  case s {
    "a" <> rest -> Ok(Parsed(rest, string.byte_length(rest)))
    "b" -> Ok(Parsed(trace("b"), 1))
    _ -> Error(s <> "?")
  }
}
fn read(s: String, rest: String) -> Result(String, String) {
  use parsed <- result.try(head(s))
  case parsed { Parsed(name, n) -> Ok(name <> rest <> int.to_string(n)) }
}
fn peek(s: String, i: Int) -> Result(Int, String) { case i < string.byte_length(s) { True -> Ok(loud(i)) False -> Error(s) } }
fn sign(s: String, i: Int) -> String {
  case peek(s, i) { Ok(1) | Ok(3) -> "odd" Error("kv") -> "end" Ok(n) -> int.to_string(n) Error(e) -> e <> "?" }
}
fn suffix(s: String, k: Int) -> String {
  case case k { 0 -> Error(k) 9 -> Error(k + 1) _ -> Ok(s <> int.to_string(k)) } {
    Error(0) -> "zero"
    Ok("kv1") -> s
    Ok("kv2" <> rest) -> rest <> "."
    Ok(t) -> t <> s
    _ -> "other"
  }
}
fn lines(s: String, k: Int) -> String {
  let shape = case k { 0 -> Dot 1 | 2 | 3 -> Line(k) _ -> Box(s, int.to_string(k)) }
  case shape {
    Line(1) -> "one"
    Box("kv", "4") -> "four"
    Line(2) -> "two"
    Box(x, "5") -> x <> "five"
    Dot -> s
    Line(n) -> int.to_string(n * 2)
    Box(x, y) -> y <> x
  }
}
fn limit(s: String, k: Int) -> Result(Int, String) {
  let r = case k { 0 -> Error(s) _ -> Ok(k) }
  case r {
    Ok(1) -> Ok(10)
    other -> {
      let most = 20
      case other { Ok(n) -> Ok(n - most) Error(e) -> Error(e <> "!") }
    }
  }
}
fn pairs(s: String, a: Int, b: Int) -> String {
  case peek(s, a), peek(s, b) {
    Ok(0), Ok(1) -> "01"
    Ok(0), Error(e) -> "0" <> e
    Error(_), Ok(n) -> "e" <> int.to_string(n)
    Ok(m), Ok(n) -> int.to_string(m * 10 + n)
    _, _ -> "none"
  }
}
fn whole(s: String) -> Result(#(Parsed, Int), String) {
  use parsed <- result.try(head(s))
  case parsed { Parsed(_, n) -> Ok(#(parsed, n)) }
}
fn saved(flag: Bool, s: String) -> fn(String) -> String {
  let #(a, b) = case flag { True -> #(s <> "1", s) False -> #(s, s <> "2") }
  fn(c) { a <> b <> c <> s }
}
fn loop(n: Int, acc: Int, s: String) -> Int {
  case n {
    0 -> acc
    _ -> {
      let #(a, t) = case n % 3 { 0 -> #(n, s) 1 -> #(1, "x" <> s) _ -> #(2, s <> "y") }
      loop(n - 1, acc + a + string.byte_length(t), s)
    }
  }
}
fn trap(flag: Bool, n: Int) -> Int {
  let #(a, _) = case flag { True -> #(loud(n), n + 1) False -> #(0, 0) }
  a
}
pub fn main() {
  let s = "k" <> "v"
  io.println(order(0, s))
  io.println(order(1, s))
  io.println(order(2, s))
  assert string.join([sign("abcdef", 1), sign("abcdef", 2), sign("kv", 2), sign("kv", 1), sign("z", 1)], ",") == "odd,2,end,odd,z?"
  assert string.join([suffix(s, 0), suffix(s, 1), suffix(s, 2), suffix(s, 27), suffix(s, 3), suffix(s, 9)], ",") == "zero,kv,.,7.,kv3kv,other"
  assert string.join([lines(s, 0), lines(s, 1), lines(s, 2), lines(s, 3), lines(s, 4), lines("x", 4), lines(s, 5), lines(s, 6)], ",") == "kv,one,two,6,four,4x,kvfive,6kv"
  assert string.join([pairs(s, 0, 1), pairs(s, 0, 7), pairs(s, 7, 1), pairs(s, 1, 0), pairs(s, 7, 8)], ",") == "01,0kv,e1,10,none"
  assert #(limit(s, 0), limit(s, 1), limit(s, 7)) == #(Error("kv!"), Ok(10), Ok(-13))
  assert nested(0, 0, s) == "kv"
  assert nested(1, 0, s) == "kv-5"
  assert nested(1, 1, s) == "kv,kvb,kv"
  assert nested(3, 1, s) == "kv6"
  assert nested(7, 1, s) == "big,kv,kv"
  assert read("a" <> s, s) == Ok("kvkv2")
  assert read("b", s) == Ok("bkv1")
  assert read(s, s) == Error("kv?")
  assert whole("a" <> s) == Ok(#(Parsed("kv", 2), 2))
  io.println(saved(True, s)("-") <> saved(False, s)("-"))
  io.println_int(loop(300000, 0, s))
  assert trap(False, 9223372036854775807) == 0
  io.println_int(trap(True, 9223372036854775807))
}
''')
                total = sum({0: n, 1: 1, 2: 2}[n % 3] + {0: 2, 1: 3, 2: 3}[n % 3] for n in range(1, 300001))
                expected = (b'kv0\n10\n11\nkv/kv0/11\ninner\n20\n21\nkv/inner1/21\nkv!\nkv/kv!/31\n1\n2\n1\n0\n1\n0\n1\n1\n0\nkvb\nb\n'
                            b'kv1kv-kvkvkv2-kv\n%d\n9223372036854775807\n' % total)
                for release in ((), ('--release',)):
                    self.invoke(project, compiler, 'build', *release)
                    p = self.invoke(project, project / 'build/probe', status=70)
                    self.assertEqual(p.stdout, expected)
                    self.assertTrue(p.stderr.endswith(b': integer overflow\n'), p.stderr)

    def test_recursive_state_passes_fields(self):
        # A loop can take a record's fields as arguments. Each step still
        # evaluates every field in order, a record used whole survives, and
        # long loops run in bounded stack.
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/main.fl').write_text('''import flint/int
import flint/io
import flint/list
import flint/string
type Stats { Stats(Int, Int) }
type Scan { Scan(text: String, left: Int, seen: String) }
type Outer { Outer(Stats, String) }
type Wide { Wide(Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, Int, String) }
fn loud(n: Int) { io.println_int(n) n }
fn stats(n: Int, s: Stats) -> Int {
  case s { Stats(a, b) -> case n { 0 -> a - b _ -> stats(n - 1, Stats(a + n, b + 3)) } }
}
fn swap(n: Int, s: Stats) -> Int {
  case s { Stats(a, b) -> case n { 0 -> a * 10 + b _ -> swap(n - 1, Stats(b, a)) } }
}
fn order(n: Int, s: Stats) -> Int {
  case s { Stats(a, _) -> case n { 0 -> a _ -> order(n - 1, Stats(loud(a + 1), loud(a * 10))) } }
}
fn scan(s: Scan) -> String {
  case s {
    Scan(_, 0, seen) -> seen
    Scan("stop", _, _) -> "stopped"
    Scan(text, left, seen) if left % 2 == 0 -> scan(Scan(text, left - 1, seen <> text))
    Scan(text, left, _) -> scan(Scan(text, left - 1, text <> int.to_string(left)))
  }
}
fn same(n: Int, s: Scan) -> Int {
  case n {
    0 -> string.byte_length(s.seen) + s.left
    _ -> case n % 3 { 0 -> same(n - 1, s) _ -> same(n - 1, Scan(s.seen, s.left + 1, s.text)) }
  }
}
fn saved(n: Int, s: Stats, all: List(Stats)) -> List(Stats) {
  case s { Stats(a, b) -> case n { 0 -> all _ -> saved(n - 1, Stats(a + 1, b * 2), [s, ..all]) } }
}
fn nested(n: Int, o: Outer) -> String {
  case o { Outer(Stats(a, b), t) -> case n {
    0 -> t <> int.to_string(a) <> int.to_string(b)
    _ -> nested(n - 1, Outer(Stats(b, a + 1), t <> "."))
  } }
}
fn wide(n: Int, w: Wide) -> Int {
  case w { Wide(a, b, c, d, e, f, g, h, i, j, k, s) -> case n {
    0 -> a + b * 2 + c * 3 + d * 4 + e * 5 + f * 6 + g * 7 + h * 8 + i * 9 + j * 10 + k * 11 + string.byte_length(s)
    _ -> wide(n - 1, Wide(k, a, b, c, d, e, f, g, h, i, j, s))
  } }
}
fn sum(n: Int, s: Stats) -> Int {
  case s { Stats(a, b) -> case n { 0 -> a + b _ -> n + sum(n - 1, Stats(b, a)) } }
}
fn ignored(n: Int, s: Stats) -> Int {
  case s { Stats(a, _) -> case n { 0 -> a _ -> ignored(n - 1, Stats(a, 9223372036854775807 + n)) } }
}
pub fn main() {
  let start = Stats(11, 2)
  let text = "a" <> "b"
  let state = Scan(text, 5, "")
  assert stats(1000000, start) == 500000500000 + 11 - 2 - 3000000
  assert swap(1000001, start) == 31
  assert swap(0, start) == 112
  io.println_int(order(2, start))
  assert scan(state) == "ab1"
  assert scan(Scan(text, 2, "x")) == "ab1"
  assert scan(Scan("st" <> "op", 9, text)) == "stopped"
  assert scan(Scan("st" <> "op", 0, text)) == "ab"
  assert same(1000000, Scan(text, 5, "xyz")) == 666667 + 5 + 3 - 1
  assert state == Scan("ab", 5, "")
  assert saved(3, start, []) == [Stats(13, 8), Stats(12, 4), start]
  assert nested(3, Outer(start, text)) == "ab...313"
  assert wide(12, Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, text)) == wide(1, Wide(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, text))
  assert wide(0, Wide(1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, text)) == 25
  assert sum(100, start) == 5050 + 13
  io.println_int(ignored(1, start))
}
''')
                for release in ((), ('--release',)):
                    self.invoke(project, compiler, 'build', *release)
                    p = self.invoke(project, project / 'build/probe', status=70)
                    self.assertEqual(p.stdout, b'12\n110\n13\n120\n13\n')
                    self.assertTrue(p.stderr.endswith(b': integer overflow\n'), p.stderr)

    def test_match_moves_owned_fields(self):
        # A match can take over the references in a box it discards. The box
        # may be shared, two slots may hold one child, and a failed guard or
        # a nested test must leave everything for the next arm.
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/main.fl').write_text('''import flint/int
import flint/io
import flint/list
type Front { Front(s: String, i: Int, j: Int) }
type Back { Back(i: Int, j: Int, s: String) }
type Three { Three(String, Int, List(String), Int, String) }
type Nest { Nest(Front, String, String) Leaf(String) }
fn front(x: Front) -> #(String, Int) { case x { Front(s, i, j) -> #(s, i * 10 + j) } }
fn back(x: Back) -> #(String, Int) { case x { Back(i, j, s) -> #(s, i * 10 + j) } }
fn three(x: Three) -> #(String, List(String), String, Int) {
  case x { Three(a, i, b, j, c) -> #(c, b, a, i - j) }
}
fn some(x: Three) -> #(String, Int) { case x { Three(_, i, _, j, c) -> #(c, i + j) } }
fn nest(x: Nest) -> List(String) {
  case x {
    Nest(Front("skip", _, _), a, b) -> [b, a]
    Nest(Front(s, n, _), a, b) if n > 5 -> [s, a, b]
    Nest(Front(s, _, _) as whole, a, _) -> [s, a, whole.s, int.to_string(whole.j)]
    Leaf(s) -> [s, s]
  }
}
fn twice(f: fn(String) -> String, s: String) -> String { f(f(s)) }
fn many(n: Int, keep: Three, size: Int) -> Int {
  case n {
    0 -> size
    _ -> {
      let #(a, b, c, d) = three(case n % 2 { 0 -> keep _ -> Three("x" <> int.to_string(n), 9, ["y"], 4, "z") })
      many(n - 1, keep, size + list.length([a, c, ..b]) + d)
    }
  }
}
pub fn main() {
  let s = "k" <> "v"
  let f = Front(s, 1, 2)
  let b = Back(3, 4, s)
  let t = Three(s, 7, [s, "q"], 5, s)
  assert front(f) == #("kv", 12)
  assert front(f) == #("kv", 12)
  assert front(Front(s <> "1", 5, 6)) == #("kv1", 56)
  assert back(b) == #("kv", 34)
  assert back(Back(5, 6, s <> "2")) == #("kv2", 56)
  assert b == Back(3, 4, "kv")
  assert three(t) == #("kv", ["kv", "q"], "kv", 2)
  assert three(Three(s, 1, [], 2, s)) == #("kv", [], "kv", -1)
  assert some(t) == #("kv", 12)
  assert some(Three(s <> "3", 1, [s], 2, s <> "4")) == #("kv4", 3)
  assert t == Three("kv", 7, ["kv", "q"], 5, "kv")
  let skip = Nest(Front("sk" <> "ip", 9, 9), s, s <> "5")
  assert nest(skip) == ["kv5", "kv"]
  assert nest(skip) == ["kv5", "kv"]
  assert nest(Nest(Front(s, 6, 0), s, s)) == ["kv", "kv", "kv"]
  assert nest(Nest(f, s <> "6", s)) == ["kv", "kv6", "kv", "2"]
  assert nest(Nest(Front(s <> "7", 1, 8), s <> "6", s)) == ["kv7", "kv6", "kv7", "8"]
  assert nest(Leaf(s <> "8")) == ["kv8", "kv8"]
  let end = s <> "!"
  let add = fn(x) { x <> end <> s }
  assert twice(add, twice(add, "")) == "kv!kvkv!kvkv!kvkv!kv"
  assert end == "kv!"
  io.println_int(many(200000, t, 0))
  io.println(s)
}
''')
                for release in ((), ('--release',)):
                    self.invoke(project, compiler, 'build', *release)
                    p = self.invoke(project, project / 'build/probe')
                    # Shared steps add 4 items and 2, exclusive ones 3 and 5.
                    self.assertEqual(p.stdout, b'1400000\nkv\n')

    def test_calls_borrow_what_the_caller_keeps(self):
        # A call can read a value that its caller still needs without taking
        # a reference. The caller must release it exactly once, never before
        # the read ends, and long recursion must not wait to release anything.
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                source = '''import flint/bytes
import flint/int
import flint/io
import flint/list
import flint/string
type Token { Token(kind: Int, text: String) }
type Cursor { Cursor(Token, rest: List(String), at: Int) Done }
fn text(c: Cursor) -> String { case c { Cursor(Token(_, t), _, _) -> t Done -> "end" } }
fn at(c: Cursor) -> Int { case c { Cursor(_, _, n) -> n Done -> -1 } }
fn label(c: Cursor) -> String { text(c) <> int.to_string(at(c)) }
fn next(c: Cursor) -> Cursor {
  case c { Cursor(_, [t, ..rest], n) -> Cursor(Token(1, t), rest, n + 1) _ -> Done }
}
fn read(d: bytes.Bytes, i: Int) -> Int { bytes.get_or(d, i, -1) }
fn sum(d: bytes.Bytes, i: Int, acc: Int) -> Int { case i { 0 -> acc _ -> sum(d, i - 1, acc + read(d, i - 1)) } }
fn both(a: Cursor, b: Cursor) -> String { text(a) <> "+" <> text(b) }
fn store(c: Cursor, all: List(Cursor), keep: Bool) -> List(Cursor) { case keep { True -> [c, ..all] False -> [Done, ..all] } }
fn lend_and_give(read: Cursor, all: List(Cursor)) -> String { text(read) <> int.to_string(list.length(all)) }
fn pair(a: String, b: Cursor) -> #(String, Int) { #(a, at(b)) }
fn walk(keep: Cursor, moving: Cursor, n: Int, size: Int) -> Int {
  case n {
    0 -> size + string.byte_length(text(keep))
    _ -> walk(keep, case n % 3 { 0 -> next(moving) _ -> Cursor(Token(n, int.to_string(n)), ["a", "b"], n) }, n - 1, size + string.byte_length(text(moving)))
  }
}
fn even(c: Cursor, x: String, n: Int) -> String { case n { 0 -> text(c) <> x _ -> odd(c, int.to_string(n), n - 1) } }
fn odd(c: Cursor, x: String, n: Int) -> String { case n { 0 -> x <> text(c) _ -> even(c, x <> "", n - 1) } }
fn same(s: String, t: String, n: Int) -> Int { case s == t { True -> n False -> string.byte_length(s) } }
fn apply(f: fn(Cursor) -> String, c: Cursor) -> String { f(c) <> f(c) }
pub fn main() {
  let word = "w" <> int.to_string(1)
  let c = Cursor(Token(0, word), ["x" <> word, "y"], 5)
  assert label(c) == "w15"
  assert label(next(c)) == "xw16"
  assert label(next(next(next(c)))) == "end-1"
  assert both(c, c) == "w1+w1"
  assert both(next(c), c) == "xw1+w1"
  assert lend_and_give(c, [c, Done]) == "w12"
  assert lend_and_give(c, store(c, store(c, [], False), True)) == "w12"
  assert list.map(store(c, [], True), text) == ["w1"]
  assert pair(text(c), c) == #("w1", 5)
  assert pair(text(next(c)), next(c)) == #("xw1", 6)
  let data = bytes.from_string("abc" <> word)
  assert sum(data, bytes.length(data), 0) == 97 + 98 + 99 + 119 + 49
  assert read(data, bytes.length(data) - 1) == 49
  assert read(bytes.from_string("z" <> word), 0) == 122
  assert same(word, word, 9) == 9
  assert same(word <> "", text(c) <> "2", 9) == 2
  assert even(c, "", 100001) == "1w1"
  assert even(c, "", 100000) == "w12"
  assert apply(fn(x) { text(x) <> word }, c) == "w1w1w1w1"
  io.println_int(walk(c, next(c), 300000, 0))
  assert c == Cursor(Token(0, "w1"), ["xw1", "y"], 5)
  io.println(label(c))
}
'''
                # Each step measures the value that the step before it made.
                made = [3] + [1 if n % 3 == 0 else len(str(n)) for n in range(300000, 1, -1)]
                expected = b'%d\nw15\n' % (sum(made) + 2)
                # Only release builds turn calls between two functions into jumps.
                for release, depth in (((), 1000), (('--release',), 100000)):
                    text = source.replace('100001', str(depth + 1)).replace('100000)', f'{depth})')
                    (project / 'src/main.fl').write_text(text)
                    self.invoke(project, compiler, 'build', *release)
                    p = self.invoke(project, project / 'build/probe')
                    self.assertEqual(p.stdout, expected)

    def test_last_use_updates_in_place(self):
        # run keeps the closure between its two calls, but each call is the
        # last use of an entry. Lending the entry too would make every append
        # copy the whole log, which takes far longer than invoke allows.
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/main.fl').write_text('''import flint/int
import flint/io
import flint/string
import flint/writer
type Log { Log(text: writer.Writer, lines: Int) }
type Entry { Entry(Log, String) }
fn write(log: Log, line: String) -> Log { let Log(w, n) = log Log(writer.write(w, line), n + 1) }
fn step(log: Log, n: Int) -> Entry {
  case n % 3 { 0 -> Entry(write(log, "a"), int.to_string(n)) 1 -> Entry(log, "b") _ -> step(write(log, "c"), n - 1) }
}
fn run(n: Int, log: Log, loud: Bool) -> Log {
  let finish = fn(entry) {
    let Entry(log, text) = entry
    case loud { True -> write(log, text <> "!") False -> log }
  }
  case n { 0 -> log _ -> {
    let first = finish(step(log, n))
    run(n - 1, finish(step(first, n + 1)), loud)
  } }
}
pub fn main() {
  let Log(w, n) = run(400000, Log(writer.new(), 0), string.byte_length(int.to_string(7)) == 1)
  io.println_int(n)
  io.println_int(string.byte_length(writer.finish(w)))
}
''')
                for release in ((), ('--release',)):
                    self.invoke(project, compiler, 'build', *release)
                    p = self.invoke(project, project / 'build/probe')
                    self.assertEqual(p.stdout, b'1333333\n3392593\n')

    def test_fields_stay_with_a_live_parent(self):
        # A field needs no reference while the value it came from stays live.
        # Each path decides that alone: another operand, a new binding of the
        # same name, a failed guard or a capture can end the parent first.
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/main.fl').write_text('''import flint/bytes
import flint/int
import flint/io
import flint/list
import flint/string
type Token { Token(text: String, at: Int) }
type Cursor { Cursor(token: Token, rest: List(Token), data: bytes.Bytes) }
type Tree { Tree(left: Tree, name: String) Leaf }
fn make(s: String, n: Int) -> Cursor {
  let t = s <> int.to_string(n)
  Cursor(Token(t, n), [Token(t <> "'", n + 1)], bytes.from_string("<" <> t))
}
fn eat(c: Cursor) -> Int { let Cursor(t, rest, d) = c t.at + list.length(rest) + bytes.length(d) }
fn join(a: String, b: String) -> String { a <> "/" <> b }
fn show(c: Cursor, s: String) -> String { s <> int.to_string(eat(c)) }
fn scan(c: Cursor, i: Int, acc: Int) -> Int {
  case i { 0 -> acc _ -> case c { Cursor(_, _, d) -> scan(c, i - 1, acc + bytes.get_or(d, i - 1, -9)) } }
}
fn together(c: Cursor) -> String { case c { Cursor(Token(s, _), _, _) -> show(c, s) } }
fn given(c: Cursor) -> String { case c { Cursor(Token(s, _), _, _) -> join(int.to_string(eat(c)), s) } }
fn either(c: Cursor, keep: Bool) -> #(String, Int) {
  case c { Cursor(Token(s, n), _, _) -> case keep {
    True -> #("kept", eat(c) + string.byte_length(s))
    False -> #(s, n)
  } }
}
fn guarded(c: Cursor, want: String) -> String {
  case c {
    Cursor(Token(s, _), _, _) if s == want -> s <> "!"
    Cursor(_, [Token(s, _), ..], _) if s == want -> show(c, s)
    Cursor(Token("z" <> s, _) as t, _, _) -> t.text <> s
    Cursor(t, _, _) -> case t { Token(".", n) -> int.to_string(n) Token(s, _) -> s <> int.to_string(eat(c)) }
  }
}
fn hidden(c: Cursor) -> String {
  case c { Cursor(Token(s, _), rest, _) -> {
    let n = eat(c)
    let c = make("new", n)
    let before = s <> c.token.text
    case rest { [c, ..] -> before <> c.text <> s [] -> before }
  } }
}
fn renamed(c: Cursor) -> String { case c { Cursor(c, rest, _) -> c.text <> int.to_string(list.length(rest)) } }
fn captured(c: Cursor) -> fn(String) -> String {
  case c { Cursor(Token(s, _), _, _) -> { let n = eat(c) fn(x) { x <> s <> int.to_string(n) } } }
}
fn chosen(a: Cursor, b: Cursor, left: Bool) -> String {
  let t = case left { True -> a.token False -> case b { Cursor(t, _, _) -> t } }
  let n = eat(a) - eat(b)
  t.text <> int.to_string(n)
}
fn first(t: Tree, n: Int) -> String {
  case t {
    Tree(Tree(_, s) as l, name) -> case n { 0 -> name <> s _ -> first(l, n - 1) }
    Tree(Leaf, name) -> name
    Leaf -> "leaf"
  }
}
fn same(t: Tree) -> Bool { case t { Tree(l, _) -> l == t Leaf -> True } }
fn stored(c: Cursor, all: List(String), n: Int) -> List(String) {
  case n { 0 -> all _ -> case c { Cursor(Token(s, _), _, _) -> stored(make(s, 0), [s, ..all], n - 1) } }
}
fn repeat(n: Int, keep: Cursor, acc: Int) -> Int {
  case n {
    0 -> acc
    _ -> {
      let c = case n % 2 { 0 -> keep _ -> make("r", n % 10) }
      let #(s, k) = either(c, n % 3 == 0)
      repeat(n - 1, keep, acc + k + string.byte_length(s <> hidden(c) <> guarded(c, "r1'")) - scan(c, 1, 60))
    }
  }
}
pub fn main() {
  let c = make("a", 1)
  assert scan(c, 3, 0) == 60 + 97 + 49
  assert scan(c, 4, 0) == 60 + 97 + 49 - 9
  assert together(c) == "a15"
  assert together(make("b", 2)) == "b26"
  assert given(make("b", 2)) == "6/b2"
  assert either(make("k", 3), True) == #("kept", 9)
  assert either(make("k", 3), False) == #("k3", 3)
  assert guarded(make("g", 1), "g1") == "g1!"
  assert guarded(make("g", 1), "g1'") == "g1'5"
  assert guarded(make("z", 1), "") == "z11"
  assert guarded(make("g", 1), "") == "g15"
  assert guarded(Cursor(Token("." <> "", 4), [], bytes.from_string("")), "") == "4"
  assert hidden(make("h", 2)) == "h2new6h2'h2"
  assert renamed(make("n", 2)) == "n21"
  let f = captured(make("f", 2))
  assert f("x") <> f("y") == "xf26yf26"
  assert chosen(make("l", 1), make("rr", 5), True) == "l1-5"
  assert chosen(make("l", 1), make("rr", 5), False) == "rr5-5"
  let tree = Tree(Tree(Tree(Leaf, "x" <> c.token.text), "y"), "z")
  assert first(tree, 0) == "zy"
  assert first(tree, 1) == "yxa1"
  assert first(tree, 2) == "xa1"
  assert !same(tree)
  assert stored(make("s", 1), [], 3) == ["s100", "s10", "s1"]
  io.println_int(repeat(3000, c, 0))
  assert c == make("a", 1)
}
''')
                for release in ((), ('--release',)):
                    self.invoke(project, compiler, 'build', *release)
                    p = self.invoke(project, project / 'build/probe')
                    self.assertEqual(p.stdout, b'-293500\n')

    def test_match_fallthrough_and_projected_fields(self):
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/main.fl').write_text('''import flint/io
type Pair { Pair(left: String, right: String) }
type Item { Text(String) Empty }
fn trace(s: String) { io.println(s) s }
fn pick(s: String, early: Bool) {
  case s {
    _ if early -> "early"
    "π" if early -> "bad"
    "π" -> "exact"
    "π" <> tail as whole if tail == "ok" -> whole
    "é" <> rest -> rest
    "π" <> tail -> tail
    _ -> "miss"
  }
}
fn nested(item: Item) {
  case item {
    Text("π" <> a) as whole if a == "ok" -> whole
    Text("π" <> b) -> Text(b)
    _ -> Empty
  }
}
fn keep(p: Pair) { p }
fn stop() -> String { panic as "unused field" }
fn suffix(xs: List(String)) {
  case xs {
    [_, a, _, ..rest] if a == "never" -> rest
    [_, _, ..rest] as all -> #(all, rest).1
    _ -> []
  }
}
pub fn main() {
  let assert Ok(s) = io.read_line()
  let xs = [s, s <> "!", s <> "?"]
  let tail = suffix(xs)
  assert xs == [s, s <> "!", s <> "?"]
  assert tail == [s <> "?"]
  let #(s, old, _) = #(trace("new"), trace(s), trace("discard"))
  let p = Pair(trace(old <> "!"), trace(s))
  let read = fn() { p.left }
  let escaped = Pair(p.right, p.left)
  io.println(keep(escaped).left <> read() <> p.left)
  io.println(pick(old, True))
  io.println(pick(old, False))
  io.println(case nested(Text(old)) { Text(x) -> x Empty -> "empty" })
  assert nested(Empty) == Empty
  case old {
    "stop" -> io.println(#(trace("first"), stop(), trace("last")).0)
    _ -> Nil
  }
}
''')
                cases = []
                for text, answer, nested in [('π', 'exact', ''), ('πok', 'πok', 'πok'),
                                             ('π🌲', '🌲', '🌲'), ('éa', 'a', 'empty'),
                                             ('', 'miss', 'empty'), ('stop', 'miss', 'empty')]:
                    out = f'new\n{text}\ndiscard\n{text}!\nnew\nnew{text}!{text}!\nearly\n{answer}\n{nested}\n'
                    fail = text == 'stop'
                    cases.append(((text + '\n').encode(), 70 if fail else 0,
                                  (out + ('first\n' if fail else '')).encode(),
                                  b'src/main.fl:24: panic: unused field\n' if fail else b''))
                self.build(compiler, project, 'probe', cases)

    def test_box_arguments(self):
        # The four-field constructor fits in registers, the fifth field
        # switches to an array. Keep aliases alive across both calls.
        project = self.project()
        (project / 'src/main.fl').write_text('''import flint/io
import flint/string
type Packet { Small(Int, String, Int, String) Large(String, Int, String, Int, String) }
fn show(p: Packet) -> Nil {
  case p {
    Small(a, b, c, d) -> { io.println_int(a - c) io.println(string.append(b, d)) }
    Large(a, b, c, d, e) -> { io.println_int(b - d) io.println(string.append(a, string.append(c, e))) }
  }
}
pub fn main() -> Nil {
  let s = string.append("a", "b")
  show(Small(7, s, 2, "!"))
  show(Large(s, 3, ":", 11, s))
}
''')
        for command in ((FLINT, 'build', '--release'), (FRONT, '--build')):
            with self.subTest(compiler=command[0]):
                self.invoke(project, *command)
                self.assertEqual(self.invoke(project, 'build/probe').stdout, b'5\nab!\n-8\nab:ab\n')

    def test_project_header_named_like_libc(self):
        # Only C import adapters search the project for headers. A local
        # string.h must not replace libc's in the C runtime,
        # which front compiles from source without build/front-runtime.o.
        project = self.project()
        (project / 'flint.toml').write_text('name = "probe"\n[c.sqlite]\nheaders = ["sqlite3.h"]\nlink = ["sqlite3"]\n')
        (project / 'string.h').write_text('#error "project string.h replaced libc"\n')
        (project / 'src/main.fl').write_text('''import c/sqlite as c
import flint/io
@native_only @no_suspend
pub fn main() -> Nil { io.println_int(unsafe { c.sqlite3_libversion_number() } / 1000000) }
''')
        for command in ((FLINT, 'build'), (FRONT, '--build')):
            with self.subTest(compiler=command[0]):
                self.invoke(project, *command)
                self.assertEqual(self.invoke(project, 'build/probe').stdout, b'3\n')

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

    def test_checked_recursive_workers(self):
        # A nonnegative counter says nothing about the accumulator. A trap
        # inside an inlined child must still identify the original operator.
        project = self.project()
        source = '''import flint/io
import flint/int
fn count(n: Int, acc: Int) -> Int {
  case n { 0 -> acc _ -> count(n - 1, acc + n % 7) }
}
fn tree(n: Int, seed: Int) -> Int {
  case n < 2 { True -> seed + n False -> tree(n - 1, seed) - tree(n - 2, seed) }
}
pub fn main() {
  let assert Ok(line) = io.read_line()
  let assert Ok(n) = int.parse(line)
  case n {
    1 -> io.println_int(count(n, 9223372036854775807))
    2 -> io.println_int(tree(n, 9223372036854775807))
    _ -> { io.println_int(count(n, -5)) io.println_int(tree(8, 3)) }
  }
}
'''
        (project / 'src/main.fl').write_text(source)
        for command in ((FLINT, 'build', '--release'), (FRONT, '--build')):
            self.invoke(project, *command)
            for n, total in [(0, -5), (10, 22)]:
                p = self.invoke(project, 'build/probe', stdin=f'{n}\n'.encode())
                self.assertEqual(p.stdout, f'{total}\n1\n'.encode())
            for n, line, op in [(-2**63, 4, '-'), (1, 4, '+'), (2, 7, '+')]:
                col = source.splitlines()[line - 1].index(f' {op} ') + 2
                p = self.invoke(project, 'build/probe', stdin=f'{n}\n'.encode(), status=70)
                self.assertEqual(p.stderr, f'src/main.fl:{line}:{col}: integer overflow\n'.encode())

    def test_array_read_matches(self):
        project = self.project()
        (project / 'src/main.fl').write_text('''import flint/array
import flint/io
fn index(i: Int) { io.println_int(i) i }
fn read(a: Array(Int), i: Int) {
  case array.get(a, index(i)) { Ok(n) -> n Error(_) -> -1 }
}
pub fn main() {
  let a = array.set_or_keep(array.new(2, 11), 1, 42)
  assert read(a, -1) == -1
  assert read(a, 2) == -1
  assert read(a, 1) == 42
  let assert Ok(n) = array.get(a, index(0))
  assert n == 11
  let assert Ok(s) = array.get(array.new(1, "held"), 0)
  io.println(s)
}
''')
        for command in ((FLINT, 'run', '--release'), (FLINT, 'interpret'), (FRONT, '--build')):
            p = self.invoke(project, *command)
            if command[0] == FRONT:
                p = self.invoke(project, 'build/probe')
            self.assertEqual(p.stdout, b'-1\n2\n1\n0\nheld\n')

    def test_inferred_equality(self):
        # src/specialize.zig: the caller picks the type of an inferred operand.
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/main.fl').write_text('''import flint/io
fn same(x, y) { x == y }
fn unused(x, y) { x != y }
pub fn main() -> Nil {
  io.println(case same(1, 2) { True -> "yes" False -> "no" })
  io.println(case same("a", "a") { True -> "yes" False -> "no" })
}
''')
                self.build(compiler, project, 'probe', [(b'', 0, b'no\nyes\n', b'')])

    def test_static_proofs(self):
        project = self.project()
        main = project / 'src/main.fl'
        for compiler, command in [(FLINT, 'check'), (FRONT, '--check')]:
            for expr in [
                'assert False', 'assert !(2 + 3 * 4 == 14)',
                'let n = -7 let saved = n / 3 let n = 4 assert saved >= n',
                'assert -7 % 3 == 2', 'assert 8 / 0 != 0',
                'assert -9223372036854775808 % -1 != 0',
                'assert "é" != "\\u{e9}"', 'assert False && panic',
            ]:
                with self.subTest(compiler=compiler, expr=expr):
                    main.write_text('pub fn main() {\n  ' + expr + '\n}\n')
                    err = self.invoke(project, compiler, command, status=1).stderr
                    self.assertIn(b'src/main.fl:2:', err)
                    self.assertIn(b'assertion is always false', err)
            for expr in [
                'let assert [x, y] = [1]', 'let assert [] = [1] Nil',
                'let assert #(1, [2]) = #(1, [3]) Nil',
                'let assert #(1, _): #(Int, Int) = #(2, 3) Nil',
                'let assert "id:" <> rest = "user:7" rest',
                'let assert False = True',
            ]:
                with self.subTest(compiler=compiler, expr=expr):
                    main.write_text('pub fn main() {\n  ' + expr + '\n}\n')
                    err = self.invoke(project, compiler, command, '--format', 'compact', status=1).stderr
                    self.assertIn(b'src/main.fl:2:3: assertion pattern can never match', err)
            main.write_text('pub fn main() { let n = 3 case 7 { x if n < 3 -> x _ -> 0 } }')
            err = self.invoke(project, compiler, command, status=1).stderr
            self.assertIn(b'case guard is always false', err)

            # An unknown result or a trapping intermediate is not a proof.
            # The wrong compiler evaluation could itself overflow here.
            main.write_text('''pub fn main() {
  let n = 3
  let saved = n
  let n = 5
  assert saved == 3 && n == 5
  let f = fn(n) { assert n == 7 }
  f(7)
  case 8 { n -> { assert n == 8 } }
  assert True || panic
  assert 9223372036854775807 + 1 - 1 == 0
  assert -9223372036854775808 / -1 == 0
  assert -9223372036854775808 * -1 == 0
}''')
            self.invoke(project, compiler, command)

    def test_helper_and_branch_proofs(self):
        project = self.project()
        main = project / 'src/main.fl'
        (project / 'src/sample.fl').write_text('''pub type State { Idle Busy(Int) }
fn offset(x) { let y = x - 2 y * 3 }
pub fn score(x: Int) -> Int { offset(x) + 1 }
pub fn state() { Busy(2) }
''')
        prefix = 'import sample.{score as points}\n'
        for compiler, command in [(FLINT, 'check'), (FRONT, '--check')]:
            for body, reason in [
                ('assert points(5) == 9', 'assertion is always false'),
                ('let a = Ok(4) let b = a let assert Error(_) = b', 'assertion pattern can never match'),
                ('let assert sample.Idle = sample.state()', 'assertion pattern can never match'),
                ('assert sample.Idle == sample.Busy(1)', 'assertion is always false'),
                ('case s { sample.Busy(_) as b -> { let assert sample.Idle = b Nil } _ -> Nil }',
                 'assertion pattern can never match'),
                ('case s { sample.Idle -> { let assert sample.Busy(_) = s Nil } _ -> Nil }',
                 'assertion pattern can never match'),
                ('case n { x if x > 5 && x <= 5 -> Nil _ -> Nil }', 'case guard is always false'),
                ('case n { x if 2 <= x && x < 8 -> { assert x + 3 < 5 } _ -> Nil }',
                 'assertion is always false'),
                ('assert n >= 0 assert n < 0', 'assertion is always false'),
                ('assert n < 4 let assert 4 = n', 'assertion pattern can never match'),
                ('assert n > 9223372036854775807', 'assertion is always false'),
                ('assert n < -9223372036854775808', 'assertion is always false'),
            ]:
                with self.subTest(compiler=compiler, body=body):
                    main.write_text(prefix + 'fn probe(n: Int, s: sample.State) {\n  ' + body +
                                    '\n}\npub fn main() { Nil }\n')
                    err = self.invoke(project, compiler, command, status=1).stderr
                    self.assertIn(b'src/main.fl:3:', err)
                    self.assertIn(reason.encode(), err)

            # Neither a shadowed function nor a disjunction implies a bound.
            # A possibly overflowing shift cannot justify a rejection either.
            main.write_text(prefix + '''fn loop(x: Int) -> Int { loop(x) }
fn probe(n: Int, s: sample.State) {
  let points = fn(x) { x }
  assert points(5) == 5
  assert loop(1) == 0
  case s { sample.Idle | sample.Busy(_) -> { let assert sample.Idle = s Nil } }
  case n { x if x < 0 || x > 5 -> { assert x == 6 } _ -> Nil }
  assert n >= 0
  assert n + 1 < 0
  let n = -1
  assert n < 0
}
pub fn main() { Nil }
''')
            self.invoke(project, compiler, command)

    def test_guarded_failure(self):
        # Only the unconditional binding proves the second arm unreachable.
        # The presence of a panic alone says nothing about which input arrives.
        project = self.project()
        main = project / 'src/main.fl'
        source = '''import flint/io
pub fn main() {
  case io.read_line() {
    value if value == Ok("yes") -> Nil
    _ -> panic as "expected yes"
  }
}
'''
        for compiler, command in [(FLINT, 'check'), (FRONT, '--check')]:
            with self.subTest(compiler=compiler):
                main.write_text(source.replace(' if value == Ok("yes")', ''))
                err = self.invoke(project, compiler, command, '--format', 'compact', status=1).stderr
                self.assertIn(b'src/main.fl:5:5: unreachable case arm', err)
                main.write_text(source)
                self.build(compiler, project, 'probe', [
                    (b'yes\n', 0, b'', b''),
                    (b'no\n', 70, b'', b'src/main.fl:5: panic: expected yes\n'),
                ])

    def test_panic_and_todo(self):
        project = self.project()
        main = project / 'src/main.fl'
        main.write_text('''import flint/io
fn message() { io.println("reason") "not finished" }
pub fn main() -> Int {
  case io.read_line() {
    Ok("panic") -> panic
    Ok("todo") -> todo as message()
    Ok("empty") -> panic as ""
    _ -> 17
  }
}
''')
        cases = [(b'', 0, b'', b''),
                 (b'panic\n', 70, b'', b'src/main.fl:5: panic: `panic` expression evaluated.\n'),
                 (b'todo\n', 70, b'reason\n', b'src/main.fl:6: todo: not finished\n'),
                 (b'empty\n', 70, b'', b'src/main.fl:7: panic\n')]
        for compiler, command in [(FLINT, 'check'), (FRONT, '--check')]:
            with self.subTest(compiler=compiler):
                warnings = self.invoke(project, compiler, command, '--format', 'compact').stderr
                self.assertIn(b'src/main.fl:6:', warnings)
                self.assertEqual(warnings.count(b'warning:'), 1, warnings)
                self.build(compiler, project, 'probe', cases)
        for stdin, status, stdout, stderr in cases:
            p = self.invoke(project, FLINT, 'interpret', '--format', 'compact', stdin=stdin, status=status)
            self.assertEqual(p.stdout, stdout)
            self.assertEqual(b''.join(line for line in p.stderr.splitlines(True) if b'warning:' not in line), stderr)
        main.write_text('pub fn main() { todo }')
        for compiler in (FLINT, FRONT):
            self.build(compiler, project, 'probe', [(b'', 70, b'',
                b'src/main.fl:1: todo: `todo` expression evaluated. This code has not yet been implemented.\n')])

    def test_producers_open_across_modules(self):
        # bytes.get and the helpers build a Result that a case takes apart.
        # The bytes, the order of effects and a saved Result must survive
        # opening them in the caller, and a trap must name its own module.
        cases = [(b'0\n', 0, b'2\n0\n255\n65\n2\n9\n', b''), (b'1\n', 70, b'', 3), (b'2\n', 70, b'', 4)]
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/other.fl').write_text('''pub fn pick(_: String, n: Int) -> Result(Int, String) { case n { 0 -> Error("none") _ -> Ok(n) } }
pub fn keep(s: String, n: Int) -> Result(String, Nil) { case n { 0 -> Error(Nil) _ -> Ok(s) } }
pub fn bump(n: Int) -> Result(Int, Nil) { case n { 0 -> Error(Nil) _ -> Ok(n + 1) } }
pub fn adder(n: Int) -> Result(fn(Int) -> Int, Nil) { case n { 0 -> Error(Nil) _ -> Ok(fn(x) { x + n }) } }
''')
                (project / 'src/main.fl').write_text('''import flint/bytes
import flint/io
import flint/list
import other
const top = 9223372036854775807
fn at(d: bytes.Bytes, i: Int) -> Int { case bytes.get(d, i) { Ok(b) -> b Error(_) -> -1 } }
fn helper(d: bytes.Bytes, i: Int) -> Result(Int, Nil) { bytes.get(d, i) }
fn noisy(i: Int) -> Int { io.println_int(i) i }
fn bump(n: Int) -> Int { case other.bump(n) { Ok(x) -> x Error(_) -> 0 } }
fn adder(n: Int) -> Int { case other.adder(n) { Ok(f) -> f(top) Error(_) -> 0 } }
fn word(s: String, n: Int) -> String {
  case other.pick(s, n) { Ok(_) -> case other.keep(s, n) { Ok(t) -> t <> s Error(_) -> "" } Error(e) -> e <> s }
}
pub fn main() {
  case io.read_line() {
    Ok("1") -> io.println_int(bump(top))
    Ok("2") -> io.println_int(adder(1))
    _ -> {
      let assert Ok(d) = bytes.from_list([0, 65, 255])
      io.println_int(case bytes.get(d, noisy(2)) { Ok(255) -> 0 _ -> 1 })
      io.println_int(at(d, 2))
      io.println_int(at(d, 1))
      assert at(d, 0) == 0
      assert list.map([-9223372036854775807 - 1, -1, 3, top], fn(i) { at(d, i) }) == [-1, -1, -1, -1]
      let saved = [bytes.get(d, 0), helper(d, 2), helper(d, 3)]
      assert saved == [Ok(0), Ok(255), Error(Nil)]
      assert case helper(d, 1) { Ok(b) -> b Error(_) -> 0 } == 65
      let s = "a" <> "b"
      assert word(s, 0) == "noneab"
      assert word(s, 1) == "abab"
      assert s == "ab"
      io.println_int(bump(1))
      io.println_int(case other.adder(4) { Ok(f) -> f(5) Error(_) -> 0 })
    }
  }
}
''')
                for release in ((), ('--release',)):
                    self.invoke(project, compiler, 'build', *release)
                    for stdin, status, stdout, stderr in cases:
                        p = self.invoke(project, project / 'build/probe', stdin=stdin, status=status)
                        self.assertEqual(p.stdout, stdout)
                        if stderr:
                            self.assertRegex(p.stderr, rf'^src/other\.fl:{stderr}:\d+: integer overflow\n$'.encode())

    def test_helpers_call_visible_callbacks(self):
        # A helper can call the code it is given directly. Each call must
        # still use its own captures, in the original order, and a callback
        # that is stored, rebound or changed on recursion must stay a value.
        cases = [(b'0\n', 0, b'1\n2\n3\n10\n20\n9\n', b''), (b'1\n', 70, b'1\n', 9)]
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/other.fl').write_text('''pub fn each(xs: List(a), f: fn(a) -> Result(b, e), acc: List(b)) -> Result(List(b), e) {
  case xs { [] -> Ok(acc) [x, ..rest] -> case f(x) { Ok(y) -> each(rest, f, [y, ..acc]) Error(e) -> Error(e) } }
}
pub fn wrap(xs: List(a), f: fn(a) -> Result(b, e)) -> Result(List(b), e) { each(xs, f, []) }
pub fn both(x: Int, f: fn(Int) -> Int, g: fn(Int) -> Int) -> Int { f(x) * 100 + g(x) }
''')
                (project / 'src/main.fl').write_text('''import flint/int
import flint/io
import flint/list
import flint/string
import other
type Box { Box(fn(Int) -> Int) }
const top = 9223372036854775807
fn fail(n: Int) -> Int { list.fold([n], 1, fn(acc, x) {
  acc + x }) }
fn show(n: Int) -> Int { io.println_int(n) n }
fn times(n: Int, f: fn(Int) -> Int, acc: Int) -> Int { case n { 0 -> acc _ -> times(n - 1, f, f(acc)) } }
fn grow(n: Int, f: fn(Int) -> Int) -> Int { case n { 0 -> f(0) _ -> grow(n - 1, fn(x) { f(x + 1) }) } }
fn store(f: fn(Int) -> Int) -> Box { Box(f) }
fn late(f: fn(Int) -> Int, keep: Bool) -> fn(Int) -> Int { case keep { True -> f False -> fn(x) { x } } }
fn rebound(f: fn(Int) -> Int, n: Int) -> Int { let g = fn(f: fn(Int) -> Int) { f(n) } f(n) * 1000 + g(fn(x) { x + 7 }) }
fn hidden(f: fn(Int) -> Int, n: Int) -> Int { let a = f(n) let f = fn(x) { x - 1 } a * 10 + f(n) }
fn even(n: Int, f: fn(Int) -> Int) -> Int { case n { 0 -> f(0) _ -> odd(n - 1, f) } }
fn odd(n: Int, f: fn(Int) -> Int) -> Int { case n { 0 -> f(1) _ -> even(n - 1, f) } }
fn adders(s: String, n: Int) -> Int {
  let f = fn(k: Int) { fn(x: Int) { x * k + string.byte_length(s) } }
  other.both(n, f(2), f(3))
}
fn named(s: String, n: Int) -> String {
  let add = fn(t) { t <> s <> int.to_string(n) }
  let more = fn(x) { x + n }
  case n { 0 -> add("z") _ -> { let t = add("a") add(t) <> int.to_string(times(n, more, more(1))) } }
}
fn moved(s: String, n: Int) -> String {
  let add = fn(t) { t <> s }
  let first = add("a")
  let s = case n { 0 -> "none" _ -> "new" <> s }
  first <> add(s) <> case [s] { [n] -> n <> add("b") _ -> "" }
}
fn twice(s: String) -> String {
  let f = fn(t) { t <> s }
  let g = f("a")
  let f = fn(t) { f(t) <> "!" }
  g <> f("b")
}
fn captures(s: String, n: Int) -> String {
  let t = list.fold(["x", "y"], s, fn(acc, x) { acc <> x <> s })
  let u = times(n, fn(x) { x + string.byte_length(s) + string.byte_length(t) }, 0)
  t <> int.to_string(u) <> s
}
pub fn main() {
  let arg = case io.read_line() { Ok(x) -> x Error(_) -> "" }
  case arg {
    "1" -> { show(1) io.println_int(fail(top)) }
    _ -> {
      let s = "s" <> arg
      let kept = other.wrap([show(1), show(2), show(3)], fn(x) { case x { 9 -> Error(s) _ -> Ok(s <> int.to_string(x)) } })
      assert kept == Ok(["s03", "s02", "s01"])
      assert other.wrap([10, 20, 9, 30], fn(x) { case show(x) { 9 -> Error(s) _ -> Ok(x) } }) == Error("s0")
      assert other.wrap([], fn(x) { Ok(show(x)) }) == Ok([])
      let Box(f) = store(fn(x) { x + string.byte_length(s) })
      assert f(5) == 7
      assert late(fn(x) { x * string.byte_length(s) }, True)(4) == 8
      assert late(fn(x) { x * 9 }, False)(4) == 4
      assert grow(3, fn(x) { x * string.byte_length(s) }) == 6
      assert rebound(fn(x) { x * 2 }, 4) == 8011
      assert hidden(fn(x) { x * 2 }, 4) == 83
      assert even(5, fn(x) { x + 40 }) == 41
      assert even(4, fn(x) { x + 40 }) == 40
      assert other.both(3, fn(x) { x + 1 }, fn(x) { x + 2 }) == 405
      assert other.both(3, fn(x) { x + 2 }, fn(x) { x + 1 }) == 504
      assert adders(s, 5) == 1217
      assert captures(s, 2) == "s0xs0ys020s0"
      assert named(s, 2) == "as02s027"
      assert named(s, 0) == "zs00"
      assert moved(s, 1) == "as0news0s0news0bs0"
      assert twice(s) == "as0bs0!"
      assert times(1000000, fn(x) { x + string.byte_length(s) }, 0) == 2000000
      assert s == "s0"
    }
  }
}
''')
                for release in ((), ('--release',)):
                    self.invoke(project, compiler, 'build', *release)
                    for stdin, status, stdout, line in cases:
                        p = self.invoke(project, project / 'build/probe', stdin=stdin, status=status)
                        self.assertEqual(p.stdout, stdout)
                        if line:
                            self.assertRegex(p.stderr, rf'^src/main\.fl:{line}:\d+: integer overflow\n$'.encode())

    def test_closures_lend_or_give_captures(self):
        # The last call may move the captures out. An earlier one may not,
        # even though nothing else refers to them, and what a callback
        # returns or stores must outlive the closure.
        many = range(63)
        wide = f'''fn wide(s: String) -> fn(String) -> String {{
{''.join(f'  let x{i} = s <> "{i % 10}"' + chr(10) for i in many)}  fn(t) {{ t <> {' <> '.join(f'x{i}' for i in many)} }}
}}
'''
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/main.fl').write_text(wide + '''import flint/bytes
import flint/int
import flint/io
import flint/list
import flint/string
type Job { Job(run: fn(String) -> List(String), name: String) }
fn pick(kind: Int, a: bytes.Bytes, b: bytes.Bytes) -> fn(Int) -> Int {
  case kind { 0 -> fn(i) { i } 1 -> fn(i) { bytes.get_or(a, i, -1) } _ -> fn(i) { bytes.get_or(a, i, -1) + bytes.get_or(b, i, -1) } }
}
fn sum(f: fn(Int) -> Int, n: Int, acc: Int) -> Int { case n { 0 -> acc _ -> sum(f, n - 1, acc + f(n - 1)) } }
fn text(kind: Int, s: String, t: String) -> fn(String) -> List(String) {
  case kind {
    0 -> fn(_) { [s] }
    1 -> fn(x) { case string.byte_length(s) > string.byte_length(x) { True -> [t, x] False -> [x] } }
    2 -> fn(x) { case s == x { True -> [] False -> [int.to_string(string.byte_length(s) + string.byte_length(x))] } }
    3 -> fn(_) { ["none"] }
    _ -> { let inner = text(kind - 4, t, s) fn(x) { list.append(inner(x), [s, s]) } }
  }
}
fn size(s: String, x: String) -> Int { string.byte_length(s) * 10 + string.byte_length(x) }
fn sizes(kind: Int, s: String) -> fn(String) -> Int { case kind { 0 -> fn(x) { size(s, x) } _ -> fn(x) { size(x, s) } } }
fn again(f: fn(String) -> List(String), n: Int, acc: List(String)) -> List(String) {
  case n { 0 -> list.append(f("last"), acc) _ -> again(f, n - 1, list.append(f(int.to_string(n)), acc)) }
}
fn nested(kind: Int, s: String) -> fn(String) -> fn(String) -> String { case kind { 0 -> fn(a) { fn(b) { s <> a <> b } } _ -> fn(a) { fn(_) { a } } } }
pub fn main() {
  let assert Ok(line) = io.read_line()
  let s = "s" <> line
  let t = "t" <> line
  let a = bytes.from_string(string.repeat(s, 2000))
  let b = bytes.from_string("b" <> line)
  assert list.map([0, 1, 2], fn(k) { sum(pick(k, a, b), 4000, 0) }) == [7998000, 326000, 322148]
  assert list.map([0, 1, 2, 3, 4, 5, 6, 7], fn(k) { string.join(again(text(k, s, t), 1, []), ",") })
    == ["s0,s0", "last,t0,1", "6,3", "none,none", "t0,s0,s0,t0,s0,s0", "last,s0,s0,s0,1,s0,s0", "6,s0,s0,3,s0,s0", "none,s0,s0,none,s0,s0"]
  assert text(1, s, t)("") == ["t0", ""]
  let f = sizes(string.byte_length(line) - 1, s)
  let g = sizes(string.byte_length(line), s)
  assert [f("abc"), f("abcd" <> line), g("abc"), g(s)] == [23, 25, 32, 22]
  let Job(run, name) = Job(text(1, s <> "long", t), "job" <> line)
  assert #(run(name), name) == #(["t0", "job0"], "job0")
  let h = nested(string.byte_length(line) - 1, s)
  let k = h("a" <> line)
  assert k("b") <> k("c") <> h("d")("e") == "s0a0bs0a0cs0de"
  assert nested(7, s)("only" <> line)("x") == "only0"
  let w = wide(s)
  assert string.byte_length(w("")) == 189
  assert string.byte_length(w(s)) == 191
  io.println(s <> t)
}
''')
                for release in ((), ('--release',)):
                    self.invoke(project, compiler, 'build', *release)
                    p = self.invoke(project, project / 'build/probe', stdin=b'0\n')
                    self.assertEqual(p.stdout, b's0t0\n')

    def test_path_rules(self):
        # Run both platforms' rules everywhere by replacing the one platform
        # check in a copy of the library, then the library itself for this host.
        common = [
            ('join', '', 'a', 'a'), ('join', 'a', '', 'a'), ('join', '', '', ''), ('join', 'a', 'b', 'a/b'),
            ('join', 'a/', '../b', 'a/../b'), ('join', 'a', '/b', '/b'), ('join', 'a\0b', 'c', 'a\0b/c'),
            ('basename', '', '.'), ('basename', '///', '/'), ('basename', 'a//b\0c/', 'b\0c'), ('basename', 'é/ß🌲', 'ß🌲'),
            ('dirname', '', '.'), ('dirname', '/a/', '/'), ('dirname', '/', '/'), ('dirname', 'a', '.'),
            ('dirname', 'a/b///c//', 'a/b'), ('dirname', 'é/ß', 'é'), ('basename', 'a/' + 'y' * 5000, 'y' * 5000)]
        posix = [
            ('join', 'C:', 'b', 'C:/b'), ('join', 'a', 'D:b', 'a/D:b'), ('join', 'a\\', 'b', 'a\\/b'), ('join', 'a', '\\b', 'a/\\b'),
            ('basename', 'a\\b', 'a\\b'), ('dirname', 'C:/', '.'), ('dirname', '//server/share/file', '//server/share'), ('dirname', '///', '/')]
        windows = [
            ('join', 'C:/a', 'b', 'C:/a/b'), ('join', 'C:\\a\\', 'b', 'C:\\a\\b'), ('join', 'C:/a', 'D:/b', 'D:/b'),
            ('join', 'a', 'D:b', 'D:b'), ('join', 'C:/a', '\\b', '\\b'), ('join', 'C:', 'b', 'C:b'), ('join', '1:', 'b', '1:/b'),
            ('join', '//server/share', 'b', '//server/share/b'), ('join', '\\\\server\\share', 'b', '\\\\server\\share/b')]
        for path, parent, name in [
                ('C:/proj/src/main.fl', 'C:/proj/src', 'main.fl'), ('C:\\proj\\src\\', 'C:\\proj', 'src'), ('C:/', 'C:/', 'C:/'),
                ('C:\\', 'C:\\', 'C:\\'), ('C:', 'C:', 'C:'), ('C:name', 'C:', 'name'), ('z:x/y', 'z:x', 'y'),
                ('//server/share/dir/x', '//server/share/dir', 'x'), ('\\\\server\\share\\x', '\\\\server\\share\\', 'x'),
                ('//server/share/', '//server/share/', '//server/share/'), ('//server/share/file', '//server/share/', 'file'),
                ('//server', '//server', '//server'), ('//', '//', '//'), ('///', '/', '/'), ('a\\b', 'a', 'b')]:
            windows += [('dirname', path, parent), ('basename', path, name)]
        check = 'fn windows() -> Bool { string.ends_with(process.host_target(), "-windows-msvc") }'
        library = (ROOT / 'src/path.fl').read_text(encoding='utf-8')
        self.assertEqual(library.count(check), 1)
        escapes = {'\\': '\\\\', '\0': '\\u{0}'}
        quote = lambda text: '"' + ''.join(escapes.get(c, c) for c in text) + '"'
        for compiler in (FLINT, FRONT):
            for module, flag, cases in [('rules', 'False', common + posix), ('rules', 'True', common + windows),
                                        ('flint/path', None, common + (windows if os.name == 'nt' else posix))]:
                with self.subTest(compiler=compiler, flag=flag):
                    project = self.project()
                    if flag:
                        text = library.replace(check, f'fn windows() -> Bool {{ {flag} }}').replace('import flint/process\n', '')
                        (project / 'src/rules.fl').write_text(text, encoding='utf-8')
                    asserts = '\n'.join(f'  assert rules.{op}({", ".join(map(quote, args))}) == {quote(want)}' for op, *args, want in cases)
                    (project / 'src/main.fl').write_text(f'''import flint/list
import {module} as rules
fn top(path: String) -> String {{ case rules.dirname(path) {{ up if up == path -> up up -> top(up) }} }}
pub fn main() {{
{asserts}
  assert list.map(["a/b", "x"], rules.basename) == ["b", "x"]
  assert top("/a/b//c") == "/"
  assert top("a/b") == "."
}}
''', encoding='utf-8')
                    self.invoke(project, compiler, 'interpret')
                    for release in ((), ('--release',)):
                        self.invoke(project, compiler, 'build', *release)
                        self.invoke(project, project / 'build/probe')

    def test_concat_chain(self):
        project = self.project()
        (project / 'src/main.fl').write_text(r'''import flint/io
import flint/string as s
fn mark(x: String) { io.println(x) x }
fn stop() -> String { panic as "stop" }
pub fn main() {
  let assert Ok(x) = io.read_line()
  let shared = mark(x) <> "!"
  let y = s.append(mark("a"), shared) <> (mark("π") <> "\u{0}" <> shared) <> "" <> x
  io.println(y)
  io.println(shared)
  case x {
    "fail" -> io.println(mark("first") <> stop() <> mark("last"))
    _ -> Nil
  }
}
''')
        cases = [(b'xy\n', 0, 'xy\na\nπ\naxy!π\0xy!xy\nxy!\n'.encode(), b''),
                 (b'fail\n', 70, 'fail\na\nπ\nafail!π\0fail!fail\nfail!\nfirst\n'.encode(),
                  b'src/main.fl:4: panic: stop\n')]
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                self.build(compiler, project, 'probe', cases)
        self.assertEqual(self.invoke(project, FLINT, 'interpret', stdin=cases[0][0]).stdout, cases[0][2])

    def test_length_ownership(self):
        project = self.project()
        (project / 'src/main.fl').write_text('''import flint/array
import flint/bytes
import flint/io
import flint/string
type Packet { Packet(text: String, raw: bytes.Bytes, items: Array(String)) }
fn inspect(p: Packet) {
  let n = string.byte_length(p.text) + bytes.length(p.raw) + array.length(p.items)
  io.println_int(n)
  io.println(p.text)
  let assert Ok(last) = array.get(p.items, 1)
  io.println(last)
  io.println_int(bytes.get_or(p.raw, n % 4, -1))
  // Evaluating the fallback consumes the packet before the byte read.
  io.println_int(bytes.get_or(p.raw, 3, bytes.length(p.raw)))
}
pub fn main() {
  let assert Ok(line) = io.read_line()
  let raw = bytes.from_string(line <> "!")
  io.println_int(bytes.length(raw))
  inspect(Packet(line, raw, array.new(2, line <> "?")))
}
''')
        for command in ((FLINT, 'build'), (FLINT, 'build', '--release'), (FRONT, '--build')):
            with self.subTest(command=command):
                self.invoke(project, *command)
                p = self.invoke(project, 'build/probe', stdin='πx\n'.encode())
                self.assertEqual(p.stdout, '4\n9\nπx\nπx?\n128\n33\n'.encode())

    def test_length_read_before_release(self):
        # LLVM 21 moved a length read into the branch that uses it, past the
        # drop. The row then takes the array's memory and overwrites it.
        project = self.project()
        (project / 'src/main.fl').write_text('''import flint/array
import flint/io
import flint/string
type Row { Row(Int, Int, Int, Int, Int) }
fn sum(r: Row) -> Int { let Row(a, b, c, d, e) = r a + b + c + d + e }
fn measure(items: Array(Int), n: Int, show: Bool) -> Int {
  let count = array.length(items)
  let row = Row(n, n, n, n, n)
  case show { True -> count * 1000 + sum(row) False -> sum(row) }
}
pub fn main() {
  let assert Ok(line) = io.read_line()
  let n = string.byte_length(line)
  io.println_int(measure(array.new(n, 1), n + 90, n > 1))
}
''')
        for command in ((FLINT, 'build', '--release'), (FRONT, '--build')):
            with self.subTest(command=command):
                self.invoke(project, *command)
                self.assertEqual(self.invoke(project, 'build/probe', stdin=b'abcd\n').stdout, b'4470\n')

    def test_results_return_without_a_box(self):
        # A caller that takes a Result apart can get its tag and field alone.
        # Each path must release what it skips, a failed guard or nested test
        # must leave the field for the next arm, and a Result that is kept,
        # shared or returned whole must still be one. A long chain of
        # tail calls must not use more stack.
        cases = [(b'0\n', 0, b'1\n2\nok\n', b'')]
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/main.fl').write_text('''import flint/bytes
import flint/dict
import flint/int
import flint/io
import flint/list
import flint/result
import flint/string
type Name { Name(String, Int) }
fn bump(n: Int) -> Result(Int, String) {
  case n { 0 -> Error("zero") _ -> Ok(n + 1) } }
fn both(n: Int, s: String) -> Result(String, String) { case n { 0 -> Error(s <> "!") 1 -> Ok(s) _ -> Ok(s <> int.to_string(n)) } }
fn left(n: Int, s: String) -> Result(String, Int) { case n { 0 -> Error(n - 1) _ -> Ok(s <> "l") } }
fn right(n: Int, s: String) -> Result(Int, String) { case n { 0 -> Error(s <> "r") _ -> Ok(n) } }
fn named(n: Int, s: String) -> Result(Name, String) { case n { 0 -> Error(s) _ -> Ok(Name(s <> "n", n)) } }
fn stored(n: Int, old: Result(String, String), s: String) -> Result(String, String) { case n { 0 -> old _ -> Ok(s <> "new") } }
fn found(d: Dict(String, String), k: String) -> Result(String, Nil) { case k { "" -> Ok(k <> "empty") _ -> dict.get(d, k) } }
fn pass(f: fn(Int) -> Result(String, String), n: Int, s: String) -> Result(String, String) { case n { 0 -> Error(s) _ -> f(n) } }
fn digits(d: bytes.Bytes, i: Int, n: Int) -> Result(Int, Nil) {
  case bytes.get(d, i) { Error(_) -> Ok(n) Ok(c) if c < 48 -> Error(Nil) Ok(c) -> digits(d, i + 1, { n * 10 + c - 48 } % 1000003) }
}
fn even(n: Int, s: String) -> Result(String, String) { case n { 0 -> Ok(s <> "even") _ -> odd(n - 1, s) } }
fn odd(n: Int, s: String) -> Result(String, String) { case n { 0 -> Error(s <> "odd") _ -> even(n - 1, s) } }
fn nest(n: Int, s: String) -> Result(String, String) {
  case n { 0 -> Ok(s <> "0") _ -> case nest(n - 1, s) { Ok(t) -> Ok(t <> int.to_string(n)) Error(e) -> Error(e) } }
}
fn guards(n: Int, s: String) -> String {
  case both(n, s) { Ok(t) if n > 5 -> t <> ">5" Ok("ab") -> "same" Ok(t) if t == "ab3" -> "three" Ok(_) -> "other" Error(e) -> e }
}
fn fields(n: Int, s: String) -> String {
  case named(n, s) { Ok(Name(t, 1)) -> t Ok(Name(_, 2)) -> "two" Ok(Name(t, k)) -> t <> int.to_string(k) Error(e) -> e <> "?" }
}
fn skip(n: Int, s: String) -> Int {
  let a = case both(n, s) { Ok(_) -> 1 _ -> 2 }
  let b = case left(n, s) { Error(k) -> k _ -> 3 }
  let c = case right(n, s) { Ok(k) -> k _ -> 4 }
  let d = case left(n, s) { Ok(t) -> string.byte_length(t) _ -> 5 }
  a * 1000 + b * 100 + c * 10 + d
}
fn twice(n: Int, s: String) -> String { case both(n, s) { Ok(t) -> t <> t Error(e) -> e <> e } }
fn get(r: Result(String, String)) -> String { case r { Ok(t) -> t Error(e) -> "E" <> e } }
pub fn main() {
  let assert Ok(line) = io.read_line()
  case bump(int.to_string(1) |> string.byte_length) { Ok(n) -> io.println_int(n - 1) Error(e) -> io.println(e) }
  case line { "1" -> case bump(9223372036854775807) { Ok(n) -> io.println_int(n) Error(e) -> io.println(e) } _ -> io.println_int(2) }
  let s = "a" <> "b"
  assert list.map([0, 1, 2, 3, 7], fn(n) { guards(n, s) }) == ["ab!", "same", "other", "three", "ab7>5"]
  assert list.map([0, 1, 2, 3], fn(n) { fields(n, s) }) == ["ab?", "abn", "two", "abn3"]
  assert list.map([0, 1], fn(n) { skip(n, s) }) == [1945, 1313]
  assert list.map([0, 1], fn(n) { twice(n, s) }) == ["ab!ab!", "abab"]
  let old = Ok(s <> "old")
  assert case stored(0, old, s) { Ok(t) -> t Error(_) -> "" } == "abold"
  assert case stored(1, old, s) { Ok(t) -> t Error(_) -> "" } == "abnew"
  assert get(old) == "abold"
  let d = dict.insert(dict.new(), "k", s <> "v")
  assert case found(d, "k") { Ok(t) -> t Error(_) -> "none" } == "abv"
  assert case found(d, "x") { Ok(t) -> t Error(_) -> "none" } == "none"
  assert dict.get(d, "k") == Ok("abv")
  assert case pass(fn(n) { both(n, s) }, 2, s) { Ok(t) -> t Error(e) -> e } == "ab2"
  assert case digits(bytes.from_string(string.repeat("7", 1000000)), 0, 0) { Ok(n) -> n >= 0 Error(_) -> False }
  assert case digits(bytes.from_string("12 "), 0, 0) { Ok(_) -> False Error(_) -> True }
  assert case even(1000, s) { Ok(t) -> t Error(e) -> e } == "abeven"
  assert case even(1001, s) { Ok(t) -> t Error(e) -> e } == "abodd"
  assert case nest(3, s) { Ok(t) -> t Error(e) -> e } == "ab0123"
  let all = [both(0, s), both(1, s)]
  assert all == [Error("ab!"), Ok("ab")]
  assert [left(0, s), left(1, s)] == [Error(-1), Ok("abl")]
  assert [right(0, s), right(1, s)] == [Error("abr"), Ok(1)]
  assert s == "ab"
  io.println("ok")
}
''')
                self.build(compiler, project, 'probe', cases)
                p = self.invoke(project, 'build/probe', stdin=b'1\n', status=70)
                self.assertEqual(p.stdout, b'1\n')
                self.assertIn(b'main.fl:10:', p.stderr)
                if compiler == FLINT:
                    self.invoke(project, compiler, 'build', '--release')
                    self.assertEqual(self.invoke(project, 'build/probe', stdin=b'0\n').stdout, cases[0][2])

    def test_rows_match_without_a_tuple(self):
        # case a, b tests the values themselves, and a small function can take
        # the fields of a fresh tuple. An arm must take, keep or release each
        # value once, including one that is matched twice, that a later operand
        # consumes or that a failed guard leaves for the next arm. A record
        # whose type has other constructors can't be taken apart up front.
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/main.fl').write_text('''import flint/int
import flint/io
import flint/list
import flint/string
type Shape { Dot Line(String, Int) Box(List(String), String) }
fn word(n: Int) -> String { "w" <> int.to_string(n) }
fn merge(a: List(String), b: List(String), acc: List(String)) -> List(String) {
  case a, b {
    [], _ -> list.append(list.reverse(acc), b)
    _, [] -> list.append(list.reverse(acc), a)
    [x, ..xs], [y, ..ys] -> case string.byte_length(x) > string.byte_length(y) {
      True -> merge(a, ys, [y, ..acc])
      False -> merge(xs, b, [x, ..acc])
    }
  }
}
fn twice(a: List(String)) -> List(String) { case a, a { [x, ..], [_, ..ys] -> [x, "+", ..ys] _, _ -> ["none"] } }
fn guarded(a: Shape, b: Shape, n: Int) -> String {
  case a, b {
    Line(s, k), Line(t, _) if k > n -> s <> t
    Line(s, _), Line(t, k) if k > n -> t <> s
    Box([h, ..], s), _ -> h <> s
    _, Box(_, s) as whole -> s <> case whole == b { True -> "=" False -> "!" }
    Line("pre" <> rest, _), Dot -> rest
    Dot, Dot -> "dots"
    x, _ -> case x { Line(s, _) -> s <> "?" _ -> "?" }
  }
}
fn nested(a: List(List(String)), b: String) -> List(String) {
  case a, b { [[x, ..rest], ..], "k" -> [x, ..rest] [[_, ..rest], [y, ..], ..], _ -> [y, ..rest] _, z -> [z] }
}
fn count(xs: List(String)) -> Int { list.length(of: ["a", ..xs]) }
fn later(xs: List(String)) -> String { case xs, count(xs) { [x, ..], 3 -> x _, n -> int.to_string(n) <> string.concat(xs) } }
fn mixed(p: #(List(String), Int)) -> #(List(String), Int) { case p { #([x, ..xs], n) if n > 2 -> #(xs, n + string.byte_length(x)) #(xs, n) -> #(["z", ..xs], n) } }
fn through(xs: List(String), n: Int) -> String { let #(ys, k) = mixed(#(xs, n)) string.concat(ys) <> int.to_string(k) }
fn whole(p: #(List(String), Int), all: Bool) -> #(List(String), Int) { case p { #(_, n) -> case all { True -> p False -> #([], n) } } }
fn first(p: #(Int, Int)) -> Int { case p { #(x, _) -> x } }
fn replaced(n: Int, r: Result(Int, String)) -> Int { case n { 0 -> 7 _ -> replaced(n - 1, Ok(n)) } }
fn carried(n: Int, r: Result(Int, String)) -> Int { case n { 0 -> case r { Ok(k) -> k Error(e) -> string.byte_length(e) } _ -> carried(n - 1, r) } }
pub fn main() {
  let a = [word(1), word(2)]
  assert merge([word(1), word(22)], ["b", "ccc"], []) == ["b", "w1", "w22", "ccc"]
  assert merge(a, a, []) == ["w1", "w2", "w1", "w2"]
  assert twice(a) == ["w1", "+", "w2"]
  assert twice([word(3), word(4)]) == ["w3", "+", "w4"]
  assert twice([]) == ["none"]
  let line = Line(word(5), 5)
  let box = Box(a, word(6))
  assert guarded(line, Line("t", 9), 4) == "w5t"
  assert guarded(line, Line("t", 9), 7) == "tw5"
  assert guarded(line, Line("t", 9), 9) == "w5?"
  assert guarded(box, line, 0) == "w1w6"
  assert guarded(line, box, 0) == "w6="
  assert guarded(Line("pre" <> word(7), 0), Dot, 0) == "w7"
  assert guarded(Dot, Dot, 0) == "dots"
  assert guarded(Box([], "e"), Dot, 0) == "?"
  assert nested([[word(1), word(2)], a], "k") == a
  assert nested([a, [word(8)]], "j") == ["w8", "w2"]
  assert nested([a], word(9)) == ["w9"]
  assert later(a) == "w1" && later([word(1)]) == "2w1"
  assert through(a, 1) == "zw1w21" && through(a, 9) == "w211"
  assert mixed(#(a, 9)) == #(["w2"], 11)
  assert whole(#(a, 3), True) == #(a, 3) && whole(#([word(1)], 3), False) == #([], 3)
  assert list.fold([1, 2, 3], 0, fn(acc, n) { acc + first(#(n, n + 7)) }) == 6
  assert replaced(3, Error(word(1))) == 7
  assert carried(3, Ok(4)) == 4 && carried(3, Error(word(1))) == 2
  assert a == ["w1", "w2"] && box == Box(a, "w6")
  io.println("ok")
  case io.read_line() { Ok(s) -> { let n = string.byte_length(s) + 9223372036854775800 io.println_int(first(#(n, n + 7))) } _ -> Nil }
}
''')
                # The unused field still traps.
                self.build(compiler, project, 'probe', [(b'', 0, b'ok\n', b''), (b'x\n', 70, b'ok\n', b'src/main.fl:69:116: integer overflow\n')])
                if compiler == FRONT:
                    # merge only builds lists, whose constructor is 1.
                    ir = self.invoke(project, compiler, '--llvm').stdout.decode()
                    merge = ir.split('@"fl.main.merge"(i64 noundef', 1)[1]
                    self.assertNotIn('@fl_make2(i64 0,', merge.split('\n}', 1)[0])
                if compiler == FLINT:
                    self.invoke(project, compiler, 'build', '--release')
                    self.assertEqual(self.invoke(project, 'build/probe', stdin=b'').stdout, b'ok\n')

    def test_small_consumers_open_in_their_callers(self):
        # A Result bound for the next match, or given to result.unwrap, needs
        # no box. The producer still runs once, before the arms and after the
        # arguments on its left, and a fallback with an effect runs after it.
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/main.fl').write_text('''import flint/bytes
import flint/dict
import flint/int
import flint/io
import flint/result
import flint/string
fn say(s: String) -> String { io.println(s) s <> "." }
fn parse(s: String) -> Result(String, String) { case say(s) { "a" <> rest -> Ok(rest) other -> Error(other) } }
fn pick(before: String, r: Result(String, String), after: String) -> String { case r { Ok(x) -> before <> x <> after Error(e) -> e <> after <> before } }
fn bound(s: String, n: Int) -> String { let r = parse(s) case r { Ok(x) if n > 2 -> x <> "+" Ok(x) -> x Error(e) -> e <> s } }
fn kept(s: String) -> String { let r = parse(s) let x = case r { Ok(x) -> x Error(_) -> "no" } case r == Ok(x) { True -> x <> "=" False -> x } }
fn hidden(r: String) -> String { let x = parse(r) let r = case x { Ok(x) -> x Error(r) -> r <> "!" } r <> r }
fn step(x: Result(Int, String), k: Int) -> Result(Int, String) { case x { Ok(n) -> Ok(n + k) Error(e) -> Error(e <> "!") } }
// Nothing can reach the last arm, the only one that reads z.
fn ruled_out(k: Int) -> String { let z = "z" <> int.to_string(k) case step(case k > 9 { True -> Ok(1) False -> Ok(2) }, k) { Ok(x) -> int.to_string(x) Error(e) -> z <> e } }
fn sum(d: bytes.Bytes, n: Int, acc: Int) -> Int {
  case n {
    0 -> acc
    _ -> {
      let r = { use a <- result.try(bytes.get(d, n % 9)) use b <- result.try(case a % 2 { 0 -> Ok(a + n) _ -> Error(Nil) }) Ok(a + b) }
      let add = result.unwrap(r, 1)
      sum(d, n - 1, acc + add)
    }
  }
}
pub fn main() {
  assert pick(say("l"), parse("ab"), say("r")) == "l.b.r."
  assert pick("<", parse("b"), ">") == "b.><"
  assert bound("ax", 3) == "x.+" && bound("ay", 2) == "y." && bound("z", 3) == "z.z"
  assert kept("aq") == "q.=" && kept("q") == "no"
  assert hidden("aw") == "w.w." && hidden("w") == "w.!w.!"
  assert ruled_out(4) == "6" && ruled_out(10) == "11"
  assert result.unwrap(step(Error("e"), 1), 7) == 7
  let names = dict.insert(dict.new(), "k", "v" <> int.to_string(1))
  assert result.unwrap(dict.get(names, "k"), "none") <> result.unwrap(dict.get(names, "j"), "none") == "v1none"
  assert dict.get(names, "k") == Ok("v1")
  io.println_int(sum(bytes.from_string("abcdefgh"), 20, 0))
}
''')
                data = b'abcdefgh'
                total = sum(2 * data[n % 9] + n if n % 9 < 8 and data[n % 9] % 2 == 0 else 1 for n in range(1, 21))
                out = b'l\nab\nr\nb\nax\nay\nz\naq\nq\naw\nw\n%d\n' % total
                self.build(compiler, project, 'probe', [(b'', 0, out, b'')])
                if compiler == FRONT:
                    ir = self.invoke(project, compiler, '--llvm').stdout.decode()
                    body = ir.split('@"fl.main.sum"(i64 noundef', 1)[1].split('\n}', 1)[0]
                    self.assertNotIn('@fl_make1(', body)
                if compiler == FLINT:
                    self.invoke(project, compiler, 'build', '--release')
                    self.assertEqual(self.invoke(project, 'build/probe', stdin=b'').stdout, out)

    def test_text_scans(self):
        # Search, order and line scans against Python's bytes, which also order
        # UTF-8 by scalar. Cover empty and overlapping needles, a needle at the
        # very end, one longer than the text, prefixes, NUL and every byte value.
        texts = ['', 'a', 'aa', 'aaab', 'aab', 'ab', 'abab', 'b\0a', 'b\0', 'b', '\u00e9', 'z\u00e9', '\uffff', '\U0001f600', 'x' * 40 + '\n', 'x' * 40]
        quoted = '[' + ', '.join('"' + ''.join('\\u{%x}' % ord(c) for c in t) + '"' for t in texts) + ']'
        raw = [t.encode() for t in texts]
        scans = [-9223372036854775808, -1, 0, 9, 10, 11, 127, 128, 255, 256, 9223372036854775807]
        def stop(i):
            return i if not 0 <= i < 128 else 10 if i <= 10 else 128
        want = ''.join('%d %d\n' % (a.find(b), (a > b) - (a < b)) for a in raw for b in raw) + ''.join('%d\n' % stop(i) for i in scans)
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/main.fl').write_text('''import flint/bytes
import flint/int
import flint/io
import flint/list
import flint/order
import flint/string
fn all(n: Int, out: List(Int)) -> List(Int) { case n { -1 -> out _ -> all(n - 1, [n, ..out]) } }
pub fn main() {
  let texts = TEXTS
  list.each(texts, fn(a) { list.each(texts, fn(b) {
    let at = case string.find(a, b) { Ok(i) -> i Error(_) -> -1 }
    io.println(int.to_string(at) <> " " <> int.to_string(order.to_int(string.compare(a, b))))
  }) })
  let assert Ok(data) = bytes.from_list(all(255, []))
  list.each(SCANS, fn(i) { io.println_int(bytes.skip_ascii_line(data, i)) })
  assert string.split("a::b::::", on: "::") == ["a", "b", "", ""]
  assert string.split("aaa", on: "aa") == ["", "a"]
}
'''.replace('TEXTS', quoted).replace('SCANS', str(scans)))
                self.build(compiler, project, 'probe', [(b'', 0, want.encode(), b'')])

    def test_printed_integers(self):
        # Every length and both limits. println_int has no body in flint/io,
        # so reach it directly, as a value, through an alias and beside tasks.
        numbers = sorted({sign * (10 ** k + d) for k in range(19) for d in (-1, 0, 1) for sign in (1, -1)} | {-2 ** 63, 2 ** 63 - 1})
        for compiler in (FLINT, FRONT):
            for task in ('', 'import flint/task\n'):
                with self.subTest(compiler=compiler, task=task):
                    project = self.project()
                    (project / 'src/main.fl').write_text(task + '''import flint/int
import flint/io.{println_int as show}
import flint/io as out
import flint/list
@native_only pub fn main() {
  let all = NUMBERS
  list.each(all, out.println_int)
  list.each(all, fn(n) { show(n) })
  list.each(all, fn(n) { out.println(int.to_string(n)) })
}
'''.replace('NUMBERS', str(numbers)))
                    want = ''.join('%d\n' % n for n in numbers).encode() * 3
                    self.build(compiler, project, 'probe', [(b'', 0, want, b'')])
                    if compiler == FLINT:
                        self.invoke(project, compiler, 'build', '--release')
                        self.assertEqual(self.invoke(project, 'build/probe', stdin=b'').stdout, want)

    def test_line_ownership_and_byte_reads(self):
        project = self.project()
        (project / 'src/main.fl').write_text('''import flint/io
import flint/bytes
fn line() { case io.read_line() { Ok(s) -> s Error(e) -> e } }
@native_only pub fn main() {
  let first = bytes.from_string(line())
  let saved = io.read_line()
  let assert Ok(raw) = bytes.read_stdin(2)
  io.println_int(bytes.get_or(raw, 0, -1))
  io.println_int(bytes.get_or(raw, 1, -1))
  io.println(line())
  io.println(line())
  io.println(line())
  io.println(line())
  let assert Ok(second) = saved
  io.println(second)
  io.println_int(bytes.skip_ascii_word(first, -1))
  io.println_int(bytes.skip_ascii_word(first, 0))
  io.println_int(bytes.get_or(first, -1, 700))
  io.println_int(bytes.get_or(first, bytes.length(first), 701))
  io.println_int(bytes.get_or(first, 4, 702))
}''')
        long_line = b'a' * 70000
        data = b'a_B9\xc3\xa9\r\nsaved\x00line\n\xff\x00\xff\n' + long_line + b'\r\nlast'
        expected = (b'255\n0\ninvalid UTF-8\n' + long_line +
                    b'\nlast\nend of input\nsaved\x00line\n-1\n4\n700\n701\n195\n')
        for command in [(FLINT, 'build', '--release'), (FRONT, '--build')]:
            with self.subTest(command=command):
                self.invoke(project, *command)
                self.assertEqual(self.invoke(project, 'build/probe', stdin=data).stdout, expected)

    def test_bit_arrays(self):
        project = self.project()
        shutil.copy(ROOT / 'tests/bit_arrays.fl', project / 'src/main.fl')
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                self.build(compiler, project, 'probe', [(b'', 0, b'', b'')])
        self.invoke(project, FLINT, 'interpret')

    def test_dicts_match_a_list_of_bindings(self):
        project = self.project()
        shutil.copy(ROOT / 'tests/dicts.fl', project / 'src/main.fl')
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                self.build(compiler, project, 'probe', [(b'', 0, b'', b'')])

    def test_implicit_library_dependencies(self):
        project = self.project()
        (project / 'src/main.fl').write_text('''import flint/io
pub fn main() {
  let assert <<n, 9>> = <<7, 9>>
  io.println_int(n)
  io.println("a" <> "b")
}''')
        for compiler in (FLINT, FRONT):
            self.build(compiler, project, 'probe', [(b'', 0, b'7\nab\n', b'')])
        (project / 'src/main.fl').write_text('''fn keep(x: BitArray, y: UtfCodepoint) { #(x, y) }
pub fn main() { Nil }''')
        self.invoke(project, FRONT, '--check')

    def test_main_result(self):
        project = self.project()
        for source, status in [
            ('pub fn main() { 97 }', 0),
            ('pub fn main() { [] } fn typed() -> List(Int) { main() }', 0),
            ('pub fn main() { fn(x) { x } }', 0),
            ('import flint/process pub fn main() { '
             'process.set_exit_status(3) process.set_exit_status(269) '
             'Ok(["a" <> "b"]) }', 13),
        ]:
            (project / 'src/main.fl').write_text(source)
            for compiler in (FLINT, FRONT):
                with self.subTest(compiler=compiler, source=source):
                    self.build(compiler, project, 'probe', [(b'', status, b'', b'')])
            self.invoke(project, FLINT, 'interpret', status=status)

    def test_language_semantics(self):
        project = self.project()
        for name in ('calls', 'patterns'):
            shutil.copy(ROOT / f'tests/semantics_{name}.fl', project / 'src/main.fl')
            for compiler in (FLINT, FRONT):
                with self.subTest(compiler=compiler, name=name):
                    self.build(compiler, project, 'probe', [(b'', 0, b'', b'')])
            if name == 'patterns':
                self.invoke(project, FLINT, 'interpret')
                # The release backend inlines string tests. Exercise it with
                # the same guarded prefixes and embedded zeros as front.
                self.invoke(project, FLINT, 'build', '--release')
                self.invoke(project, project / 'build/probe')

    def test_portable_library(self):
        # Build one client so every module sees the same import graph and
        # the full set of specializations must coexist in a single binary.
        project = self.project()
        modules = ['functional', 'list', 'numeric', 'binary', 'text', 'dynamic', 'uri']
        for name in modules:
            shutil.copy(ROOT / f'tests/stdlib_{name}.fl', project / f'src/test_{name}.fl')
        imports = ''.join(f'import test_{name}\n' for name in modules)
        calls = ''.join(f'  test_{name}.main()\n' for name in modules)
        (project / 'src/main.fl').write_text(imports + 'pub fn main() {\n' + calls + '}\n')
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                self.build(compiler, project, 'probe', [(b'', 0, b'', b'onetwo\n')])
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                self.assertEqual(self.invoke(project, compiler, 'interpret').stderr, b'onetwo\n')
        self.invoke(project, FLINT, 'build', '--release')
        self.assertEqual(self.invoke(project, project / 'build/probe').stderr, b'onetwo\n')

    def test_truncate_overflow(self):
        project = self.project()
        # Even an unused conversion must trap. The upper endpoint rounds
        # to 2^63, and unordered comparisons must reject NaN too.
        for value in ('9223372036854775808.0', '1.0e308 *. 2.0 -. 1.0e308 *. 2.0'):
            (project / 'src/main.fl').write_text(
                'import flint/float\npub fn main() { float.truncate(' + value + ') Nil }\n')
            for compiler in (FLINT, FRONT):
                with self.subTest(compiler=compiler, value=value):
                    self.invoke(project, compiler, 'build', '--release')
                    p = self.invoke(project, project / 'build/probe', status=70)
                    self.assertEqual(p.stderr, b'float.truncate:0:0: integer overflow\n')

    def test_collection_equality(self):
        project = self.project()
        (project / 'src/main.fl').write_text('''import flint/dict.{type Dict}
import flint/set.{type Set as Members}
type Tree { Node(dict.Dict(Int, Tree)) Leaf(String) }
pub fn main() -> Nil {
  // These distinct tuple keys collide under the runtime's word-wise FNV mix.
  let x = #(0, 0)
  let y = #(1, 1099511628211)
  let a: Dict(#(Int, Int), Int) = dict.from_list([#(x, 1), #(y, 2)])
  let b = dict.from_list([#(y, 2), #(x, 1)])
  assert a == b
  assert a != dict.insert(b, x, 2)
  assert a != dict.delete(b, y)
  assert dict.get(dict.insert(dict.new(), a, 42), b) == Ok(42)
  // Demote a collision chain into a child, then promote it on deletion.
  let z = #(0, 1)
  let mixed = dict.insert(a, z, 3)
  assert dict.delete(mixed, z) == b
  assert dict.delete(mixed, x) == dict.from_list([#(z, 3), #(y, 2)])
  assert dict.get(mixed, x) == Ok(1)
  assert dict.get(mixed, y) == Ok(2)
  // A key and its value can own separate references to the same list.
  // Edit a shared branch, then consume the new branch in a replacement.
  let key = [7, 8]
  let original = dict.from_list([#(key, key), #([2], [3])])
  let edited = original |> dict.insert([4], [5]) |> dict.insert([2], [6])
  assert dict.get(original, [2]) == Ok([3])
  assert dict.get(edited, [2]) == Ok([6])
  assert dict.get(edited, [7, 8]) == Ok([7, 8])
  let deep = dict.from_list([#(1, [4]), #(257, [5, 6]), #(2, [7])])
  assert dict.get(deep, 513) == Error(Nil)
  let escaped = dict.get(deep, 257)
  assert escaped == Ok([5, 6])
  assert dict.get(dict.from_list([#(0.0, 1), #(1.0, 9)]), -0.0) == Ok(1)
  let left: Members(#(Int, Int)) = set.new() |> set.insert(x) |> set.insert(y)
  let right: set.Set(#(Int, Int)) = set.new() |> set.insert(y) |> set.insert(x)
  assert left == right
  assert set.contains(set.insert(set.new(), left), right)
  // Interleaved children and inline keys retain low-bit-first fold order.
  let full = set.from_list([0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15])
  let split = full |> set.insert(16) |> set.insert(17)
  assert set.to_list(split) == [15, 7, 11, 3, 13, 5, 9, 17, 1, 14, 6, 10, 2, 12, 4, 8, 16, 0]
  assert set.delete(set.delete(split, 17), 16) == full
  assert dict.get(dict.insert(dict.new(), split, 42), set.from_list(set.to_list(split))) == Ok(42)
  let t = Node(dict.from_list([#(1, Leaf("a")), #(2, Leaf("b"))]))
  let u = Node(dict.from_list([#(2, Leaf("b")), #(1, Leaf("a"))]))
  assert t == u
  assert dict.get(dict.insert(dict.new(), t, 9), u) == Ok(9)
}
''')
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                self.build(compiler, project, 'probe', [(b'', 0, b'', b'')])
                self.invoke(project, compiler, 'interpret')

    def test_dictionary_operations(self):
        project = self.project()
        (project / 'src/main.fl').write_text('''import flint/dict
import flint/io
import flint/option
pub fn main() -> Nil {
  let a = dict.from_list([#(2, 3), #(5, 7), #(2, 11)])
  let b = dict.from_list([#(2, 4), #(1, 8)])
  let c = dict.combine(a, b, with: fn(left, right) { left - right })
  assert dict.size(c) == 3
  assert dict.get(c, 2) == Ok(7)
  assert dict.get(dict.merge(into: a, from: b), 2) == Ok(4)
  assert dict.get(a, 2) == Ok(11)
  assert dict.fold(over: c, from: 10, with: fn(acc, k, v) { acc + k * v }) == 67
  let scaled = dict.map_values(in: c, with: fn(k, v) { k * v })
  let large = dict.filter(in: scaled, keeping: fn(k, v) { v > 10 && k != 2 })
  assert dict.keys(large) == [5]
  assert dict.values(large) == [35]
  dict.each(large, fn(k, v) { io.println_int(v - k) })
  let one = dict.take(from: c, keeping: [1, 9, 1])
  assert dict.to_list(one) == [#(1, 8)]
  assert dict.is_empty(dict.drop(from: one, drop: [1]))
  let inc = fn(x) { case x { option.None -> 1 option.Some(n) -> n + 1 } }
  let more = dict.upsert(in: one, update: 3, with: inc)
  assert dict.has_key(more, 3)
  assert dict.get(dict.upsert(more, 3, inc), 3) == Ok(2)
  let grouped = dict.group(fn(x) { x % 2 }, [1, 2, 3])
  assert dict.get(grouped, 1) == Ok([3, 1])
}
''')
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                self.build(compiler, project, 'probe', [(b'', 0, b'30\n', b'')])
        self.assertEqual(self.invoke(project, FLINT, 'interpret').stdout, b'30\n')

    def test_assertions(self):
        project = self.project()
        (project / 'src/main.fl').write_text(r'''import flint/io
fn reason() { io.println("message") "expected \u{1f600}" }
fn subject(x) { io.println("subject") x }
fn first(xs: List(a)) -> a {
  let assert [x, ..] = subject(xs) as reason()
  x
}
pub fn main() -> Nil {
  let assert value = first(["😀"]) as reason()
  assert value == "\u{1F600}" as reason()
  case io.read_line() {
    Ok("empty") -> io.println(first([]))
    Ok("wrong") -> { assert subject(2) == 3 as reason() }
    Ok("capture") -> io.println_int(add(subject(7), _)(first([])))
    _ -> { let assert [n] = [42] io.println_int(n) }
  }
}
fn add(x, y) { x + y }
''')
        cases = [(b'', 0, b'subject\n42\n', b''),
                 # Failing input stops before the capture body prints a third time.
                 (b'capture\n', 70, b'subject\nsubject\nmessage\n',
                  'src/main.fl:5: assertion failed: [x, ..] = subject(xs): expected 😀\n'.encode()),
                 (b'empty\n', 70, b'subject\nsubject\nmessage\n',
                  'src/main.fl:5: assertion failed: [x, ..] = subject(xs): expected 😀\n'.encode()),
                 (b'wrong\n', 70, b'subject\nsubject\nmessage\n',
                  'src/main.fl:13: assertion failed: subject(2) == 3: expected 😀\n'.encode())]
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                self.build(compiler, project, 'probe', cases)
        for stdin, status, stdout, stderr in cases:
            p = self.invoke(project, FLINT, 'interpret', stdin=stdin, status=status)
            self.assertEqual((p.stdout, p.stderr), (stdout, stderr))

    def test_opaque_and_deprecated(self):
        project = self.project()
        (project / 'src/box.fl').write_text('''pub opaque type Box(a) { Wrap(value: a) }
pub fn new(x) { Wrap(x) }
@deprecated("Use new instead") pub fn old(x) { new(x) }
pub fn read(box: Box(a)) -> a { box.value }
pub type Color { @deprecated("Use Green") Red Green }
''')
        main = project / 'src/main.fl'
        for compiler, command in [(FLINT, 'check'), (FRONT, '--check')]:
            with self.subTest(compiler=compiler):
                main.write_text('''import box.{type Box, old as wrap}
pub fn main() -> Int {
  let b: Box(Int) = wrap(7)
  let wrap = box.new
  assert b == wrap(7)
  assert case box.Red { box.Red -> True box.Green -> False }
  assert box.read(b) == 7
  0
}
''')
                warning = self.invoke(project, compiler, command).stderr
                self.assertIn(b'src/main.fl:3:', warning)
                self.assertEqual(warning.count(b'Use new instead'), 1, warning)
                self.assertEqual(warning.count(b'Use Green'), 2, warning)
                self.build(compiler, project, 'probe', [(b'', 0, b'', b'')])
            for expr in ('box.Wrap(2)', 'b.value', 'box.Wrap(..b, value: 2)',
                         'case b { box.Wrap(x) -> x }'):
                with self.subTest(compiler=compiler, expr=expr):
                    main.write_text('import box\npub fn main() { let b = box.new(1) let _ = ' + expr + ' 0 }')
                    self.invoke(project, compiler, command, status=1)

    def test_numbers_and_structural_equality(self):
        project = self.project()
        (project / 'src/main.fl').write_text('''import flint/float
import flint/io
type Chain { Done(String) Deeper(next: Chain, n: Int) }
fn chain(n: Int, acc: Chain) -> Chain {
  case n { 0 -> acc _ -> chain(n - 1, Deeper(acc, n)) }
}
fn same(x: a, y: a) -> Bool { x == y }
const offset = -1.2e-3
pub fn main() -> Nil {
  let a = chain(10000, Done("a" <> "b"))
  let b = chain(10_000, Done("ab"))
  let x = [#(a, -0.0)]
  let y = [#(b, 0.0)]
  io.println(case same(x, y) && x != [] && a != Done("ab") && b != chain(10000, Done("ac")) {
    True -> "equal" False -> "wrong"
  })
  io.println_int(0x_FF + 0O17 + 0b10_01)
  io.println(case offset {
    -0.0012 if 1.0 +. 3.0 *. 2.0 >=. 7.0 && 2.0 /. -0.0 == 0.0 -> "matched"
    _ -> "wrong"
  })
  io.println(case float.ceiling(-2.6) == -2.0 && float.max(1.1, 1.2) <. 1.3 && 0.1 +. 0.2 != 0.3 {
    True -> "rounded" False -> "wrong"
  })
}
''')
        expected = b'equal\n279\nmatched\nrounded\n'
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                self.build(compiler, project, 'probe', [(b'', 0, expected, b'')])
        self.assertEqual(self.invoke(project, FLINT, 'interpret').stdout, expected)

    def test_string_comparison_ownership(self):
        # The last y moves. The block consumes the outer x before returning
        # the inner one, so the left x needs its own reference too.
        # The boxed path must not reuse the raw diagnostic path's storage.
        project = self.project()
        (project / 'src/main.fl').write_text('''import flint/io
import flint/int
fn show(b: Bool) -> Nil { io.println(case b { True -> "yes" False -> "no" }) }
fn compare(x: String, y: String) -> Nil {
  show(x == y)
  show("7" != x)
  show(y == y)
  show(x != { io.println(x) let x = int.to_string(9) x })
}
pub fn main() -> Nil {
  compare(int.to_string(7), int.to_string(8))
  io.println("src/main.fl")
}
''')
        self.build(FRONT, project, 'probe', [(b'', 0, b'no\nno\nyes\n7\nyes\nsrc/main.fl\n', b'')])

    def test_records_and_labels(self):
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/shop.fl').write_text('''pub type Item(a) { Item(name: String, value: a) }
pub fn price(base: Int, add extra: Int, times count: Int) { base * count + extra }
pub const sample = Item(value: 5, name: "tea")
pub const original = Item(..sample, value: 7)
''')
                (project / 'src/main.fl').write_text('''import shop.{Item, price as total, sample as example}
import flint/io
type Choice { Fixed(name: String, cost: Int) Free(name: String) }
fn mark(n) { io.println_int(n) n }
fn show(c: Choice) {
  io.println(c.name)
  case c { Fixed(..) -> io.println_int(c.cost) Free(..) -> Nil }
}
pub fn main() {
  let times = 3
  io.println_int(total(4, times: mark(2), add: mark(1)))
  io.println_int(5 |> total(5, times:, add: _))
  let old = shop.original
  let updated = Item(..{ io.println("base") old }, value: #("tag", #(0, mark(8))))
  let Item(name:, ..) = updated
  show(Fixed(cost: updated.value.1.1, name:))
  echo old
  io.println_int(old.value)
  let Item(n, name: text) = Item(11, name: "milk")
  io.println(text)
  io.println_int(n)
  io.println_int(example.value)
}
''')
                expected = b'1\n2\n9\n20\nbase\n8\ntea\n8\n7\nmilk\n11\n5\n'
                self.build(compiler, project, 'probe', [(b'', 0, expected, b'src/main.fl:17\nItem(name: "tea", value: 7)\n')])

    def test_imports_aliases_and_constants(self):
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/shop').mkdir()
                (project / 'src/shop/prices.fl').write_text('''pub type Price(a) { Price(a) }
pub type Row(a) = #(Price(a), String)
pub const row: Row(Int) = #(Price(amount), "a" <> suffix)
const suffix = "b"
const amount = 41
pub const rows = [row, ..more]
const more = [row]
pub const make = Price
pub fn add(n) { n + 1 }
''')
                (project / 'src/main.fl').write_text('''import shop/prices.{type Row as Pair, Price as Cost, add as inc, row as item} as p
import flint/io.{println, println_int as print_number} as _
type Line = Pair(Int)
const local: Line = item
const next = inc
fn read() { println("once") local }
fn final() { let #(Cost(_), _): Pair(_) = read() }
pub fn main() {
  let #(Cost(n), label): p.Row(Int) = final()
  let Cost(answer): p.Price(Int) = p.make(next(n))
  println(label)
  print_number(p.add(answer))
  let inc = fn(x) { x - 1 }
  print_number(inc(n))
  case p.rows { [_, #(Cost(x), _)] -> print_number(x) _ -> println("bad") }
}
''')
                self.build(compiler, project, 'probe', [(b'', 0, b'once\nab\n43\n40\n41\n', b'')])

    def test_invalid_declarations(self):
        project = self.project()
        (project / 'src/lib.fl').write_text('pub const answer = 42\nconst secret = 1\ntype Hidden = Int\n')
        for source in [
            'import lib.{secret}', 'import lib.{type Hidden}', 'import lib.{missing}',
            'import lib.{answer} const answer = 2', 'import lib as _ fn f() { lib.answer }',
            'import lib as a import flint/io as a', 'type Loop = Other type Other = Loop',
            'type Pair(a) = #(a, a) fn f(x: Pair(Int, String)) { x }',
            'fn f() { let _: Int = False }', 'fn f() { let #(x, _): #(Int, Int) = #(1, True) x }',
            'const a = b const b = a', 'const x: Bool = 1', 'fn f() { 2 } const x = f()',
            'fn f(a x, a y) { x }', 'fn f(x) { x } fn g() { f(x: 1) }',
            'fn f(a x, b y) { x } fn g() { f(b: 1, 2) }',
            'fn f(a x, b y) { x } fn g() { f(a: 1, a: 2) }',
            'type T { T(x: Int, x: Int) }', 'type T { T(x: Int) } fn f(t: T) { t.y }',
            'type T { A(x: Int) B } fn f(t: T) { t.x }',
            'type T { A(x: Int) B } fn f(t: T) { A(..t, x: 2) }',
            'type T(a) { T(x: a, y: a) } fn f(t: T(Int)) { T(..t, x: True) }',
            'type T { T(x: Int) } fn f(t: T) { let T(x:, ..) = t x }',
            'fn f() { #(1, 2).2 }', 'fn f(t: Int) { t.0 }',
        ]:
            (project / 'src/main.fl').write_text(source + '\npub fn main() { 0 }\n')
            for compiler, mode in [(FLINT, 'check'), (FRONT, '--check')]:
                with self.subTest(compiler=compiler, source=source):
                    err = self.invoke(project, compiler, mode, status=1).stderr
                    self.assertIn(b'main.fl:', err)

    # Original Flint probes based on gleam-lang/gleam v1.20.0, compiler-core/src.
    def test_gleam_parser(self):
        # parse/tests.rs: nested_tuples_no_block, with_let_binding3_and_annotation,
        # list spreads, Unicode escapes, no_eq_after_binding and triple_equals.
        # Formatting parses without requiring names or types to resolve.
        for body, diagnostic in [
            ('let pair = #(8, #("label", 4)) pair.1.0', None),
            ('let assert [head, ..tail]: List(Int) = rows head', None),
            ('[9, ..rest]', None),
            (r'"\u{1F37A}"', None),
            (r'"\u{110000}"', b'invalid Unicode escape'),
            ('let amount 42', b"expected '='"),
            ('[9, ..]', b'expected an expression'),
            ('[9, ..rest, 7]', b"expected ']'"),
            ('0b1002', b'unexpected character after integer'),
            ('0o778', b'unexpected character after integer'),
            ('1 === 2', b'expected an expression'),
        ]:
            for compiler, mode in [(FLINT, 'fmt'), (FRONT, '--fmt')]:
                with self.subTest(compiler=compiler, body=body):
                    project = self.project()
                    (project / 'src/main.fl').write_text('pub fn main() { ' + body + ' }\n')
                    p = self.invoke(project, compiler, mode, status=1 if diagnostic else 0)
                    if diagnostic:
                        self.assertIn(b'main.fl:1:', p.stderr)
                        self.assertIn(diagnostic, p.stderr)

    def test_gleam_type_checker(self):
        # type_/tests/{functions,pipes,guards}.rs: out_of_order_generalisation,
        # pipe_rewrite_with_missing_argument, callback arguments and guard fields.
        for source, diagnostic in [
            # The tour leaves these counterexamples commented out. Check each
            # independently so one rejection cannot hide another.
            ('import flint/io\npub fn main() { io.println(4) }', b'type mismatch'),
            ('pub fn main() { let _score = 1000 echo _score }', b'unknown name'),
            ('pub fn main() { let f = { let degrees = 64 degrees } echo degrees }', b'unknown name'),
            ('pub fn main() { let ints = [1, 2, 3] echo ["zero", ..ints] }', b'type mismatch'),
            ('pub fn main() -> String { run(fn() { "ready" }) }\nfn run(f) { f() }', None),
            ('pub fn main() -> Int { let f = fn(x, y) { fn(z) { x * y + z } }\n'
             '  let g = 2 |> f(3)\n  g(7) }', None),
            ('type Gate { Gate(open: Bool) }\ntype Room { Room(gate: Gate) }\n'
             'pub fn main() -> Int { case Room(Gate(True)) { r if r.gate.open -> 9 _ -> 1 } }', None),
            ('fn repeat(f: fn(Int) -> Int) { f(4) }\n'
             'pub fn main() { repeat(fn(s) { s <> "!" }) }', b'type mismatch'),
            ('pub fn main() { case "abc" { s if s.open -> 9 _ -> 1 } }', b'unknown field'),
            ('const limit = "10"\npub fn main() { case 4 { n if n > limit -> True _ -> False } }',
             b'type mismatch'),
        ]:
            project = self.project()
            (project / 'src/main.fl').write_text(source + '\n')
            for compiler, mode in [(FLINT, 'check'), (FRONT, '--check')]:
                with self.subTest(compiler=compiler, source=source):
                    p = self.invoke(project, compiler, mode, status=1 if diagnostic else 0)
                    if diagnostic:
                        self.assertIn(b'main.fl:', p.stderr)
                        self.assertIn(diagnostic, p.stderr)

    def test_shipping_interfaces(self):
        # Two clients instantiate the same inferred generic interface. Only the
        # entry point spells out the expected result types of their public APIs.
        for compiler, mode in [(FLINT, 'check'), (FRONT, '--check')]:
            with self.subTest(compiler=compiler):
                project = self.project()
                src = project / 'src'
                (src / 'shipping').mkdir()
                (src / 'shipping/parcel.fl').write_text('''pub type Parcel(a) { Parcel(String, a) }
pub fn map(parcel, convert) {
  let Parcel(code, value) = parcel
  Parcel(code, convert(value))
}
''')
                (src / 'shipping/rates.fl').write_text('''import shipping/parcel
pub fn quote(weight) {
  parcel.map(weight, fn(grams) { 300 + grams / 10 })
}
''')
                (src / 'shipping/labels.fl').write_text('''import shipping/parcel.{Parcel, map}
import flint/int
pub fn render(price) {
  let Parcel(code, text) = map(price, int.to_string)
  code <> ": " <> text <> " cents"
}
''')
                main = src / 'main.fl'
                imports = '''import shipping/parcel.{type Parcel, Parcel}
import shipping/rates
import shipping/labels
'''
                main.write_text(imports + '''import flint/io
pub fn main() {
  let price: Parcel(Int) = rates.quote(Parcel("P42", 750))
  let label: String = labels.render(price)
  io.println(label)
}
''')
                self.build(compiler, project, 'probe', [(b'', 0, b'P42: 375 cents\n', b'')])
                for body in [
                    'rates.quote(Parcel("P42", "750"))',
                    'let price: Parcel(String) = rates.quote(Parcel("P42", 750))',
                    'let label: Int = labels.render(Parcel("P42", 375))',
                ]:
                    with self.subTest(body=body):
                        main.write_text(imports + 'pub fn main() { ' + body + ' }\n')
                        err = self.invoke(project, compiler, mode, status=1).stderr
                        self.assertIn(b'main.fl:', err)
                        self.assertIn(b'type mismatch', err)

    def test_inferred_public_functions(self):
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/values.fl').write_text('''pub fn apply(x, f) { f(x) }
pub fn last(xs, fallback) {
  case xs { [] -> fallback [x, ..rest] -> last(rest, x) }
}
pub fn empty() { [] }
''')
                (project / 'src/main.fl').write_text('''import values
import flint/io
import flint/int
import flint/list
import flint/result
import flint/bool
import flint/string
pub fn main() {
  io.println(values.apply(values.last([1, -7], 0), int.to_string))
  io.println(values.apply(values.last(values.empty(), "áb"), string.reverse))
  io.println_int(values.last(values.empty(), int.clamp(2, max: 5, min: 10)))
  io.println(string.append(suffix: string.drop_end("xy", 1), to: string.drop_start("ábc", up_to: 1)))
  let first = list.find(one_that: fn(n) { 6 / n == 2 }, in: [2, 3, 0])
  io.println_int(result.unwrap(first, or: -1))
  io.println(values.last(list.repeat("ok", times: 2), "bad"))
  io.println_int(result.unwrap(int.parse("-17") |> result.map(int.absolute_value) |> result.try(int.remainder(_, 5)), -1))
  io.println_int(result.unwrap(int.remainder(5, 0), 9))
  io.println(bool.to_string(case int.parse("bad") { Error(Nil) -> True _ -> False }))
  let n = int.random(7)
  io.println(bool.to_string(n >= 0 && n < 7))
}
''')
                expected = '-7\nbá\n5\nbcx\n3\nok\n2\n9\nTrue\nTrue\n'.encode()
                self.build(compiler, project, 'probe', [(b'', 0, expected, b'')])

    def test_echo(self):
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/trace.fl').write_text('pub fn show(x: a) -> a { echo x }\n')
                (project / 'src/main.fl').write_text(r'''import trace
import flint/io
import flint/string
type Tree(a) { Leaf(a) Branch(Tree(a), Tree(a)) }
fn add(a: Int, b: Int) -> Int { a + b }
pub fn main() -> Nil {
  let x = echo { io.println("value") 2 } + 3 as { io.println("label") "sum" }
  io.println_int(x |> echo as "before" |> add(7) |> echo)
  let text = string.append("é", "\n\"")
  let tree = trace.show(Branch(Leaf(text), Leaf("ok")))
  trace.show(#([True, False], Error(3), Nil, [65, 66]))
  case tree { Branch(Leaf(a), _) -> io.println(a) _ -> Nil }
}
''')
                expected = ('src/main.fl:7 sum\n5\nsrc/main.fl:8 before\n5\nsrc/main.fl:8\n12\n'
                            'src/trace.fl:1\nBranch(Leaf("é\\n\\""), Leaf("ok"))\n'
                            'src/trace.fl:1\n#([True, False], Error(3), Nil, charlist.from_string("AB"))\n')
                self.build(compiler, project, 'probe', [(b'', 0, 'value\nlabel\n12\né\n"\n'.encode(), expected.encode())])

    def test_guard_fallthrough(self):
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/main.fl').write_text('''import flint/io
import flint/string
fn unexpected() -> Bool { io.println("evaluated") True }
fn pick(s: String, expected: String) -> String {
  let result = case 2, s {
    1, "x" <> tail | 2, "π" <> tail if tail == expected && !False -> tail
    _, "π" <> tail as full -> string.append(full, tail)
    _, _ -> expected
  }
  string.append(result, "!")
}
pub fn main() -> Nil {
  let #(x, y) = #(string.append("π", "ab"), string.append("a", "b"))
  io.println(pick(x, y))
  io.println(pick(x, string.append(y, "c")))
  case False && unexpected() || True || unexpected() { True -> Nil False -> io.println("wrong") }
}
''')
                self.build(compiler, project, 'probe', [(b'', 0, 'ab!\nπabab!\n'.encode(), b'')])

    def test_shadowed_owner(self):
        # compiler/src/live.fl: the first arm releases what the second uses.
        # Releasing the outer Int as if it were the inner String would crash.
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                project = self.project()
                (project / 'src/main.fl').write_text('''import flint/int
import flint/io
import flint/string
fn pick(first: Bool, a: Int) -> String {
  case first {
    True -> "first"
    False -> {
      let text = { let a = int.to_string(7) string.append(a, a) }
      string.append(text, int.to_string(a))
    }
  }
}
pub fn main() -> Nil { io.println(pick(True, 5)) io.println(pick(False, 5)) }
''')
                self.build(compiler, project, 'probe', [(b'', 0, b'first\n775\n', b'')])

    def test_long_functions(self):
        # A block nests one let per statement in Core. Check that no pass
        # needs a stack frame for each, or rescans the rest of the block.
        many = 'pub fn main() -> Int { ' + '1 ' * 100_000 + '0 }\n'
        live = 'import flint/process pub fn main() {\n' + ''.join(f'let a{i} = {i}\n' for i in range(500))
        live += ''.join(f'let b{i} = a{i} + 1\n' for i in range(500)) + 'process.set_exit_status(b499 % 7) }\n'
        awaited = ('import flint/task pub fn main() -> Nil { let result = task.scope(fn(s) { '
                   'let h = task.start(s, fn() { 42 }) ' + '1 ' * 20_000 +
                   'task.await(h) }) assert result == Ok(42) }\n')
        for source, status in [(many, 0), (live, 500 % 7), (awaited, 0)]:
            with self.subTest(source=source[:40]):
                project = self.project()
                (project / 'src/main.fl').write_text(source)
                self.invoke(project, FRONT, '--core')
                self.invoke(project, FRONT, '--build')
                self.invoke(project, project / 'build/probe', status=status)

    def test_periodic_sum(self):
        for compiler in (FLINT, FRONT):
            project = self.project()
            source = '''import flint/args
import flint/int
import flint/io
fn scale(x: Int) { (x * 17 + 2) / 5 }
fn term(x: Int) { scale(x) }
fn sum(n: Int, acc: Int) -> Int {
  case n { 0 -> acc _ -> sum(n - 1, acc + term(n % 23)) }
}
fn trap(x: Int) { let _ = x + 9223372036854775807 x }
fn other(n: Int, acc: Int) -> Int {
  case n { 0 -> acc _ -> other(n - 1, acc + trap(n % 23)) }
}
@native_only pub fn main() {
  let assert Ok([a, b]) = args.all()
  let assert Ok(n) = int.parse(a)
  let assert Ok(seed) = int.parse(b)
  io.println_int(case n { 42 -> other(n, seed) _ -> sum(n, seed) })
}
'''
            (project / 'src/main.fl').write_text(source)
            flags = ('build', '--release') if compiler == FLINT else ('--build',)
            self.invoke(project, compiler, *flags)
            for n, seed in [(0, 0), (1, 0), (22, 0), (23, 0), (24, 0), (46, 0),
                            (4721, 0), (47, -13), (1, 2**63 - 1), (-2**63, 0), (42, 0)]:
                with self.subTest(compiler=compiler, n=n, seed=seed):
                    fails = n < 0 or seed == 2**63 - 1 or n == 42
                    p = self.invoke(project, project / 'build/probe', str(n), str(seed),
                                    status=70 if fails else 0)
                    if fails:
                        line = 9 if n == 42 else 7
                        col = source.splitlines()[line - 1].index(' - ' if n < 0 else ' + ') + 2
                        self.assertEqual(p.stderr, f'src/main.fl:{line}:{col}: integer overflow\n'.encode())
                    else:
                        expected = seed + sum((i % 23 * 17 + 2) // 5 for i in range(1, n + 1))
                        self.assertEqual(p.stdout, b'%d\n' % expected)

    def test_arithmetic(self):
        # LLVM LangRef, sdiv and srem: try both sides of each
        # limit. Division truncates towards zero and MIN % -1 is zero.
        low, high = -2**63, 2**63 - 1
        cases = [('+', high - 1, 1, high), ('+', high, 1, None), ('+', low, -1, None),
                 ('-', low + 1, 1, low), ('-', low, 1, None), ('-', 0, low, None),
                 ('*', 2**62, 2, None), ('*', -2**62, 2, low), ('*', low, -1, None),
                 ('/', -7, 3, -2), ('/', low, -1, None), ('/', low + 1, -1, high),
                 ('%', -7, 3, -1), ('%', 7, -3, 1), ('%', low, -1, 0)]
        for compiler in (FLINT, FRONT):
            project = self.project()
            arms = ' '.join(f'"{op}" -> x {op} y\n' for op in '+-*/%')
            (project / 'src/main.fl').write_text('''import flint/args
import flint/int
import flint/io
fn number(s: String) -> Int { case int.parse(s) { Ok(n) -> n Error(_) -> 99 } }
fn apply(op: String, x: Int, y: Int) -> Int { case op { ''' + arms + ''' _ -> 98 } }
@native_only pub fn main() -> Int {
  case args.all() { Ok([op, x, y]) -> { io.println_int(apply(op, number(x), number(y))) 0 } _ -> 97 }
}
''')
            self.build(compiler, project, 'probe', [])
            for op, x, y, expected in cases + [('/', 1, 0, 0), ('%', 1, 0, 0)]:
                with self.subTest(compiler=compiler, op=op, x=x, y=y):
                    p = self.invoke(project, project / 'build/probe', op, str(x), str(y),
                                    status=70 if expected is None else 0)
                    self.assertEqual(p.stdout, b'' if expected is None else b'%d\n' % expected)
                    self.assertEqual(p.stderr.endswith(b': integer overflow\n'), expected is None)

    def test_compares_quotients(self):
        # Release builds compare n with m / d by multiplying when the signs
        # allow it. Check both roundings, zero and negative divisors, products
        # that overflow, and the trap for MIN / -1.
        low, high = -2**63, 2**63 - 1
        values = [low, low + 1, low + 9, -3037000500, -100, -7, -3, -1, 0, 1, 2, 3, 7, 100, 3037000500, high - 1, high]
        def quotient(m, d):
            return 0 if d == 0 else abs(m) // abs(d) * (1 if (m < 0) == (d < 0) else -1)
        expected = ''.join('abcdefghijklmnop'[(n >= q) + 2 * (n > q) + 4 * (n <= q) + 8 * (n < q)]
                           for d in values for m in values if (m, d) != (low, -1)
                           for q in [quotient(m, d)] for n in values)
        source = '''import flint/int
import flint/io
import flint/list
import flint/string
fn bit(b: Bool, n: Int) -> Int { case b { True -> n False -> 0 } }
fn ge(n: Int, m: Int, d: Int) -> Bool { n >= m / d }
fn gt(n: Int, m: Int, d: Int) -> Bool { n > m / d }
fn le(n: Int, m: Int, d: Int) -> Bool { n <= m / d }
fn lt(n: Int, m: Int, d: Int) -> Bool { n < m / d }
fn code(n: Int, m: Int, d: Int) -> String {
  string.slice("abcdefghijklmnop", bit(ge(n, m, d), 1) + bit(gt(n, m, d), 2) + bit(le(n, m, d), 4) + bit(lt(n, m, d), 8), 1)
}
pub fn main() {
  let assert Ok(line) = io.read_line()
  let assert Ok(values) = list.try_map(string.split(line, " "), int.parse)
  let low = -9223372036854775808
  let all = {
    use d <- list.flat_map(values)
    use m <- list.flat_map(values)
    case m == low && d == -1 { True -> [] False -> list.map(values, fn(n) { code(n, m, d) }) }
  }
  io.println(string.join(all, ""))
  case ge(list.length(values), list.fold(values, 0, int.min), -1) { True -> io.println("no") False -> io.println("no") }
}
'''
        for command in ((FLINT, 'build'), (FLINT, 'build', '--release'), (FRONT, '--build')):
            with self.subTest(command=command):
                project = self.project()
                (project / 'src/main.fl').write_text(source)
                self.invoke(project, *command)
                p = self.invoke(project, 'build/probe', stdin=' '.join(map(str, values)).encode() + b'\n', status=70)
                self.assertEqual(p.stdout.decode(), expected + '\n')
                self.assertRegex(p.stderr, rb'main\.fl:6:\d+: integer overflow\n')

    def test_rejected(self):
        # src/contracts.zig: suspension propagates through private helpers;
        # native placement is a separate restriction even without suspension.
        # src/specialize.zig checks functions main never calls, and compares
        # inferred operands once it knows their type.
        end = '\npub fn main() -> Int { 0 }'
        for source, diagnostic in [
            # Proving Box's fields for Int must still leave the callback
            # argument to check when another instantiation is captured.
            ('import flint/task\ntype Box(a) { Box(a) }\n'
             'fn safe(x: Box(Int)) { Nil }\n'
             'fn bad(x: Box(fn(Int) -> Int)) { task.map([1], fn(n) { let ignored = x n }) }' + end, b'shareable'),
            ('import flint/task\ntype Box { Box(fn(Int) -> Int) } fn id(x: Int) -> Int { x }\n'
             'fn f() { let rows = task.map([Box(id)], fn(_) { 1 }) Nil }' + end, b'shareable'),
            ('import flint/task\nfn f(s: task.Scope) -> task.Scope { s }' + end, b'task.Scope'),
            ('fn f(x: List(fn(Int) -> Int)) { x == x }' + end, b'equality is not defined'),
            ('fn f() { True() }' + end, b'unknown name'),
            ('fn f(x: Bool) { case x { True() -> 1 _ -> 0 } }' + end, b'unknown name'),
            ('fn f() { case Nil { Nil -> 1 _ -> 0 } }' + end, b'unreachable case arm'),
            ('fn main() -> Int { 0 }', b'pub fn main'),
            ('pub fn main(x) { x }', b'pub fn main'),
            ('@internal fn f() { 1 }' + end, b'@internal requires a public declaration'),
            ('@internal @internal pub const c = 1' + end, b'invalid or repeated'),
            ('pub fn main() { let test = 1 0 }', b'expected a name'),
            ('pub fn main() { let _ignored = 1 _ignored }', b'unknown name'),
            ('fn f(_x) { _x }' + end, b'unknown name'),
            ('fn once(k: fn(Int) -> Int) { k(1) } pub fn main() { use <- once 42 }', b'arity'),
            ('fn once(k: fn(Int) -> Int) { k(1) } pub fn main() { use x: String <- once 42 }', b'type mismatch'),
            ('fn once(k: fn(Int) -> Int) { k(1) } pub fn main() { { use x <- once x } x }', b'unknown name'),
            ('fn flag(k: fn(Bool) -> Int) { k(True) } pub fn main() { use True <- flag 1 }', b'non-exhaustive'),
            ('fn one(x: Int) { x } pub fn main() { 1 |> one(1) }', b'not callable'),
            ('pub fn main() { 1 |> fn(x, y) { x } }', b'expects 2 arguments'),
            ('fn f(x: String) { case x { "a" as h <> h -> 1 _ -> 0 } }' + end, b'duplicate binding'),
            ('fn f(x: String) { case x { "a" <> _ -> 1 "ab" <> _ -> 2 _ -> 0 } }' + end, b'unreachable case arm'),
            ('fn f(n: Int) { case n { _ if [n + 1] == [1] -> 1 _ -> 0 } }' + end, b'invalid case guard'),
            ('fn f(n: Int) { case n { 1 -> 1 0x1 -> 2 _ -> 0 } }' + end, b'unreachable case arm'),
            ('fn f(b: Bool) { case b, b { True, _ -> 1 False, False -> 2 _, False -> 3 _, _ -> 4 } }' + end, b'unreachable case arm'),
            ('fn plus_one(x) { x + 1 } pub fn main() -> Int { plus_one("x") }', b'type mismatch'),
            ('pub fn main() -> Int { case True { False -> 1 } }', b'non-exhaustive'),
            ('pub fn main() -> Int { echo 2 as False }', b'type mismatch'),
            ('pub fn main() { assert 1 }', b'type mismatch'),
            ('pub fn main() { assert True as 1 }', b'type mismatch'),
            ('pub fn main() -> Nil { panic as False }', b'type mismatch'),
            ('pub fn main() -> Int { todo as 1 }', b'type mismatch'),
            ('fn f() { <<1:8-unit(0)>> }' + end, b'bit array unit'),
            ('fn f() { <<1:big-little>> }' + end, b'conflicting bit array endianness'),
            ('fn f() { <<1.0:float-24>> }' + end, b'float segment size'),
            ('fn f() { <<True:bits>> }' + end, b'type mismatch'),
            ('import flint/bit_array\nfn f() { bit_array.empty() }' + end, b'private declaration'),
            ('fn f(x: BitArray) { case x { <<a:bits, b>> -> b _ -> 0 } }' + end, b'requires a size'),
            ('fn f(x: BitArray) { case x { <<a>> -> a } }' + end, b'non-exhaustive'),
            ('pub fn main() { let assert x = 1 as False x }', b'type mismatch'),
            ('import flint/task\npub fn main() -> Nil { let _ = task.map([1], fn(x) { echo x }) Nil }', b'@native_only'),
            ('pub fn main() -> Int { case 1 { n if n > 0 -> n } }', b'non-exhaustive'),
            ('pub fn main() -> Int { case 1 { n if n -> 2 _ -> 0 } }', b'type mismatch'),
            ('fn yes() { True } pub fn main() -> Int { case 1 { _ if yes() -> 2 _ -> 0 } }', b'invalid case guard'),
            ('pub fn main() -> Int { case 1, 2 { _ -> 0 } }', b'wrong number of case patterns'),
            ('pub fn main() -> Int { case 1 { 1 | n -> 0 } }', b'inconsistent alternative bindings'),
            ('pub fn main() -> Int { case 1, True { x, _ | _, x -> 0 } }', b'type mismatch'),
            ('pub fn main() -> Int { let [x] = [1] x }', b'non-exhaustive'),
            ('import flint/task type Box { Box(fn(Int) -> Int) } fn id(x: Int) -> Int { x } '
             'pub fn main() -> Nil { let rows = task.map([Box(id)], fn(_) { 1 }) Nil }', b'shareable'),
            ('pub fn main() -> Int { False }', b'type mismatch'),
            ('type A(a) { A(fn() -> B(a)) } type B(b) { B(A(Result(b, b))) } '
             'pub fn main() -> Int { 0 }', b'expanding recursive type'),
            ('type Box(a) { Box(a) }\nfn bad() -> Box(Int) { Box(False) }\n'
             'pub fn main() -> Int { 0 }', b'type mismatch'),
            ('pub fn wait() -> Int { 1 }\nfn helper() { wait() }\n'
             '@no_suspend pub fn main() -> Int { helper() }', b'@no_suspend'),
            ('pub const main = 1', b'pub fn main'),
            ('pub fn wait() -> Int { 1 } const run = wait '
             '@no_suspend pub fn main() -> Int { run() }', b'@no_suspend'),
            ('@native_only @no_suspend fn local() -> Int { 1 } const run = local '
             'pub fn main() -> Int { run() }', b'@native_only'),
            # The effect appears after both callers have been checked. Follow
            # the alias through a cycle and a forwarded callback respectively.
            ('@no_suspend pub fn main() -> Int { let alias = hop alias(1) }\n'
             'fn hop(n: Int) -> Int { next(n) }\n'
             'fn next(n: Int) -> Int { case n { 0 -> hop(1) _ -> leaf(n) } }\n'
             'pub fn leaf(n: Int) -> Int { n }', b'@no_suspend'),
            ('import flint/list\npub fn main() -> Int { '
             'let rows = list.map([1], fn(n) { let run = fn(x) { hop(x) } run(n) }) 0 }\n'
             'fn hop(n: Int) -> Int { leaf(n) }\n'
             '@native_only @no_suspend fn leaf(n: Int) -> Int { n }', b'@native_only'),
            ('@native_only @no_suspend fn local() -> Int { 1 }\n'
             'pub fn main() -> Int { local() }', b'@native_only'),
            # DESIGN §15: with_connection closes the handle when its callback
            # returns. No callback may keep it, however the callback is named.
            (SQLITE + 'fn steal(db: sqlite.Connection) -> Result(sqlite.Connection, sqlite.Error) { Ok(db) }' + end, b"'db' escapes"),
            (SQLITE + 'fn grab(db: sqlite.Connection) { Ok(db) }\n'
             '@native_only @no_suspend fn run(path: String) { sqlite.with_connection(path, grab) }' + end, b"'db' escapes"),
            (SQLITE + 'fn run(path: String) { let f = fn(db) { Ok(db) } sqlite.with_connection(path, f) }' + end, b'must @borrow'),
            (SQLITE + 'fn run(path: String) { sqlite.with_connection(path, { fn(db) { Ok(db) } }) }' + end, b"'db' escapes"),
            (SQLITE + 'fn run() { apply(open, fn(db) { Ok(db) }) }' + end, b"'nested callback' must @borrow"),
            (SQLITE + 'fn pass(cb: @native_only @no_suspend fn(a) -> Result(b, sqlite.Error)) -> Result(b, sqlite.Error) { Error(sqlite.NoRow) }\n'
             '@native_only @no_suspend fn run() { let g = case True { True -> pass False -> open } apply(g, fn(db) { Ok(db) }) }' + end,
             b"'nested callback' must @borrow"),
        ]:
            project = self.project()
            (project / 'src/main.fl').write_text(source + '\n')
            if source.startswith(SQLITE):
                (project / 'src/sqlite.fl').write_text(SQLITE_MODULE)
            for compiler, mode in [(FLINT, 'check'), (FRONT, '--check')]:
                with self.subTest(compiler=compiler, source=source):
                    err = self.invoke(project, compiler, mode, status=1).stderr
                    self.assertIn(b'main.fl:', err)
                    self.assertIn(diagnostic, err)

    def test_sqlite_handle_helpers(self):
        # A helper parameter that holds a handle lends it, so callers can
        # pass a scoped handle to it and use the helper as the callback.
        source = SQLITE + '''fn count(db: sqlite.Connection) -> Result(Nil, sqlite.Error) { sqlite.exec(db, "SELECT 1") }
@native_only @no_suspend
fn run(path: String) -> Result(Nil, sqlite.Error) {
  use _ <- result.try(sqlite.with_connection(path, count))
  use _ <- result.try(open(count))
  use db <- sqlite.with_connection(path)
  count(db)
}
pub fn main() -> Int { 0 }
'''
        project = self.project()
        (project / 'src/sqlite.fl').write_text(SQLITE_MODULE)
        (project / 'src/main.fl').write_text(source.replace('import sqlite', 'import sqlite\nimport flint/result'))
        for compiler, mode in [(FLINT, 'check'), (FRONT, '--check')]:
            with self.subTest(compiler=compiler):
                self.invoke(project, compiler, mode)

    def test_scoped_handles(self):
        # DESIGN §15: a user @scoped type gets the rules of sqlite.Connection.
        # Only its module can construct, unpack or retain it.
        provider = '''@scoped
pub opaque type Handle { RawHandle(Int) }
pub fn with_handle(n: Int, @noescape body: fn(Handle) -> Result(a, String)) -> Result(a, String) {
  let h = RawHandle(n)
  let out = body(h)
  let _ = close(h)
  out
}
pub fn read(@borrow h: Handle) -> Int { case h { RawHandle(n) -> n } }
pub fn name(@borrow h: Handle) -> String { "handle" }
fn close(h: Handle) -> Handle { h }
'''
        head = '''import handle
fn identity(x: a) -> a { x }
fn apply(f: fn(fn(a) -> b) -> c, x: fn(a) -> b) -> c { f(x) }
fn open(cb: fn(handle.Handle) -> Result(a, String)) -> Result(a, String) { handle.with_handle(1, cb) }
fn count(h: handle.Handle) -> Result(Int, String) { Ok(handle.read(h)) }
fn pass(cb: fn(a) -> b) -> Result(a, String) { Error("none") }
'''
        main = '\npub fn main() -> Int { 0 }\n'
        bad = [
            ('fn run() { handle.RawHandle(1) }', b'private declaration'),
            ('fn run(h: handle.Handle) -> Int { case h { handle.RawHandle(n) -> n } }', b'private declaration'),
            ('fn steal(h: handle.Handle) -> Result(handle.Handle, String) { Ok(h) }', b"'h' escapes through return"),
            ('fn run() { use h <- handle.with_handle(1) Ok(fn() { handle.read(h) }) }', b"'h' escapes through return"),
            ('fn run() { use h <- handle.with_handle(1) Ok(identity(h)) }', b"'h' escapes through identity"),
            ('fn grab(h: handle.Handle) { Ok(h) } fn run() { handle.with_handle(1, grab) }', b"'h' escapes"),
            ('fn run() { let f = fn(h) { Ok(h) } handle.with_handle(1, f) }', b'scoped callback must @borrow its scoped handle'),
            ('fn run() { handle.with_handle(1, { fn(h) { Ok(h) } }) }', b"'h' escapes"),
            ('fn run() { apply(open, fn(h) { Ok(h) }) }', b"'nested callback' must @borrow its scoped handle"),
            ('fn run() { let g = case True { True -> pass False -> open } apply(g, fn(h) { Ok(h) }) }', b"'nested callback' must @borrow"),
            ('fn run(@borrow a: handle.Handle) -> Bool { [a] == [a] }', b'equality is not defined'),
        ]
        good = '''fn run() -> Result(String, String) {
  use _ <- result.try(handle.with_handle(1, count))
  use _ <- result.try(open(count))
  use _ <- result.try(apply(pass, fn(h) { Ok(h) }))
  use h <- handle.with_handle(1)
  let n = handle.read(h)
  let s = handle.name(h)
  let later = fn() { n }
  Ok(s <> int.to_string(later()))
}'''
        # Even the provider can't hand its handle to a CPU worker.
        workers = [
            'pub fn run() { task.map([RawHandle(1)], fn(h) { 1 }) }',
            'pub fn run() { task.map([[RawHandle(1)]], fn(h) { 1 }) }',
            'pub fn run() { task.map([array.new(1, RawHandle(1))], fn(h) { 1 }) }',
            'type Box { Box(Handle) } pub fn run() { task.map([Box(RawHandle(1))], fn(h) { 1 }) }',
            'pub fn run() { task.map([1], fn(n) { RawHandle(n) }) }',
            'pub fn run() { let h = RawHandle(1) task.scope(fn(s) { let t = task.start(s, fn() { let k = h 1 }) task.await(t) }) }',
        ]
        project = self.project()
        (project / 'src/handle.fl').write_text(provider)
        checks = [(FLINT, 'check'), (FRONT, '--check')]
        for source, diagnostic in bad:
            (project / 'src/main.fl').write_text(head + source + main)
            for compiler, mode in checks:
                with self.subTest(compiler=compiler, source=source):
                    err = self.invoke(project, compiler, mode, status=1).stderr
                    self.assertIn(b'main.fl:', err)
                    self.assertIn(diagnostic, err)
        (project / 'src/main.fl').write_text('import flint/int\nimport flint/result\n' + head + good + main)
        for compiler, mode in checks:
            with self.subTest(compiler=compiler, source=good):
                self.invoke(project, compiler, mode)
        (project / 'src/main.fl').write_text('import handle\n@native_only pub fn main() -> Int { let _ = handle.run() 0 }\n')
        for source in workers:
            (project / 'src/handle.fl').write_text('import flint/array\nimport flint/task\n' + provider + source + '\n')
            for compiler, mode in checks:
                with self.subTest(compiler=compiler, source=source):
                    err = self.invoke(project, compiler, mode, status=1).stderr
                    self.assertIn(b'handle.fl:', err)
                    self.assertIn(b'shareable', err)
        # Inspection prints a placeholder, as for any native handle.
        (project / 'src/handle.fl').write_text('import flint/string\n' + provider +
                                               'pub fn show() -> String { string.inspect(#(RawHandle(1), 2)) }\n')
        (project / 'src/main.fl').write_text('import handle\nimport flint/io\npub fn main() { io.println(handle.show()) }\n')
        cases = ((b'', 0, b'#(<opaque>, 2)\n', b''),)
        for compiler in (FLINT, FRONT):
            with self.subTest(compiler=compiler):
                self.build(compiler, project, 'probe', cases)

    def test_build_timings(self):
        project = self.project('examples/receipt')
        result = self.invoke(project, FRONT, '--build', '--timings')
        self.assertEqual(result.stdout, b'')
        phases = dict(line.split('=') for line in result.stderr.decode().splitlines())
        total = int(phases.pop('total_ns'))
        self.assertEqual(set(phases), {'parse_ns', 'library_ns', 'sema_ns', 'contracts_ns',
                                       'specialize_ns', 'codegen_ns', 'publish_ns'})
        self.assertTrue(all(int(value) >= 0 for value in phases.values()))
        self.assertGreater(int(phases['publish_ns']), 0)
        self.assertEqual(sum(map(int, phases.values())), total)
        self.assertTrue((project / ('build/receipt' + EXE)).is_file())

    def test_failed_link_preserves_output(self):
        project = self.project('examples/receipt')
        build = project / 'build'
        build.mkdir()
        binary = build / ('receipt' + EXE)
        binary.write_bytes(b'previous executable')
        # Remove Clang from PATH after checking has succeeded. No shell or
        # compiler installed on the host should mask this failure.
        self.invoke(project, FRONT, '--check')
        p = subprocess.run([FRONT, '--build'], cwd=project, env=bare(str(build)),
                           capture_output=True, timeout=30)
        self.assertEqual(p.returncode, 1)
        self.assertIn(b'clang', p.stderr)
        self.assertEqual(binary.read_bytes(), b'previous executable')
        self.assertEqual(list(build.iterdir()), [binary])


def bare(path):
    # Windows processes need SYSTEMROOT to load system DLLs such as bcrypt.
    env = {'PATH': path}
    if 'SYSTEMROOT' in os.environ:
        env['SYSTEMROOT'] = os.environ['SYSTEMROOT']
    return env


def stages(root, flint):
    # link.root locates the library and runtime relative to compiler/build/front.
    # Give each stage a fresh build directory so it cannot reuse an old output.
    # Only Clang and its linker are on PATH for the two self-builds.
    tools = root / 'tools'
    tools.mkdir()
    for name in ('clang', 'ld'):
        (tools / name).symlink_to(Path(shutil.which(name)).resolve())
    env = {'PATH': str(tools)}
    fronts = []
    for number in (1, 2, 3):
        project = root / f'stage{number}' / 'compiler'
        shutil.copytree(ROOT / 'compiler', project, ignore=shutil.ignore_patterns('build'))
        (project.parent / 'src').symlink_to(ROOT / 'src')
        # Stage 1 must bootstrap from source. Stage 2 must then build stage 3
        # using only the packaged object, even with support.c unavailable.
        if number == 2:
            subprocess.run(['sh', 'compiler/build-runtime.sh', project.parent], cwd=ROOT, check=True)
            (project / 'support.c').unlink()
        if number == 1:
            subprocess.run([flint, 'build', '--release'], cwd=project, check=True, timeout=180)
        else:
            subprocess.run([fronts[-1], '--build'], cwd=project, env=env, check=True, timeout=180)
        front = project / 'build/front'
        fronts.append(front)

        # --llvm emits the same module that --build passes to Clang, before
        # native linker metadata. Paths are already project-relative. Compare
        # stage 2 and 3 inputs (from 1 and 2), then verify 3 reproduces them.
        ir = subprocess.check_output([front, '--llvm'], cwd=project, env=env, timeout=120)
        if number == 1:
            if not re.search(rb'(?m)^define ', ir):
                raise AssertionError('missing compiler LLVM definitions')
            expected = ir
        elif ir != expected:
            offset = next((i for i, (a, b) in enumerate(zip(expected, ir)) if a != b),
                          min(len(expected), len(ir)))
            raise AssertionError(f'stage {number} LLVM differs from stage 1 at byte {offset}')
    # Stages 2 and 3 have now been linked from the runtime's source and from
    # its packaged object. Without the object, every small test program would
    # compile the whole C runtime again.
    for front in (fronts[0], fronts[2]):
        for archive in fronts[1].parents[2].glob('build/front-*.o'):
            (front.parents[2] / 'build').mkdir(exist_ok=True)
            shutil.copy(archive, front.parents[2] / 'build')
    return fronts


def parallel(commands):
    # Each suite is its own process with its own temporary projects, as in
    # build.zig's test step. Print a suite's output only once it has finished.
    def run(command):
        start = time.monotonic()
        p = subprocess.run([sys.executable, ROOT / 'tests' / command[0], *command[1:]],
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=900)
        return p, time.monotonic() - start

    failed = []
    with ThreadPoolExecutor(os.cpu_count()) as pool:
        for future in as_completed(jobs := {pool.submit(run, c): ' '.join(map(str, c)) for c in commands}):
            p, seconds = future.result()
            print(f'{seconds:6.1f}s {jobs[future]}', file=sys.stderr, flush=True)
            sys.stderr.buffer.write(p.stdout)
            sys.stderr.flush()
            if p.returncode:
                failed.append(jobs[future])
    if failed:
        sys.exit('Failed: ' + ', '.join(failed))


def conformance(flint, fronts):
    # Start the longest suites first so that none is left to run alone.
    # Lint compares IDs, levels, ranges, exit status and fixed sources.
    return [command for suite in (
        lambda front: ('bootstrap.py', '--suite', flint, front),
        lambda front: ('supervisor.py', front),
        lambda front: ('actor_state.py', front),
        lambda front: ('lint.py', flint, front),
        lambda front: ('lsp.py', front, '--lsp'),
        lambda front: ('format.py', front, '--fmt'),
        lambda front: ('diagnostics.py', front),
    ) for command in map(suite, fronts)]


if __name__ == '__main__':
    if sys.argv[1] == '--windows':
        front = Path(sys.argv[2]).resolve()
        # Pass the one binary as both compilers. --suite keeps them distinct
        # so that Bootstrap.build drives the subcommand and --mode paths.
        parallel(conformance(front, [front]))
        sys.exit(0)
    if sys.argv[1] == '--suite':
        FRONT = Path(sys.argv[3]).resolve()
        FLINT = Path(sys.argv[2]).resolve()
        # A str never equals a Path, so Bootstrap.build still tells them apart.
        if FLINT == FRONT:
            FLINT = str(FLINT)
        unittest.main(argv=[sys.argv[0]])
    flint = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory() as tmp:
        fronts = stages(Path(tmp), flint)
        # An archive can also check its shipped front without using it as seed.
        if len(sys.argv) > 2:
            fronts.append(Path(sys.argv[2]).resolve())
        parallel(conformance(flint, fronts))
