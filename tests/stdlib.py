"""Flint 0.15: python3 tests/stdlib.py path/to/flint [--arm64]."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from arm64 import RUNNER

ARM64 = '--arm64' in sys.argv


class Stdlib(unittest.TestCase):
    def compare(self, source, expected='', *, args=(), reject=False, stdin=None):
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp)
            (project / 'flint.toml').write_text('name = "probe"\nversion = "0.1.0"\n')
            (project / 'src').mkdir()
            (project / 'src/main.fl').write_text(source)
            builds = ([], ['--release'])
            command = [project / 'build/probe']
            if ARM64:
                target = 'aarch64-linux-musl'
                builds = (['--release', '--target', target],)
                command = [*RUNNER, project / 'build' / target / 'release/probe']
            for flags in builds:
                with self.subTest(flags=flags):
                    extra = ['--format', 'compact'] if reject else []
                    p = subprocess.run([FLINT, 'build', *flags, *extra], cwd=project,
                                       capture_output=True, text=True, timeout=180 if ARM64 else 30)
                    if reject:
                        self.assertEqual((p.returncode, p.stdout), (1, ''), p.stderr)
                        self.assertRegex(p.stderr, r'main\.fl:\d+:\d+: .*@native_only')
                        continue
                    self.assertEqual(p.returncode, 0, p.stderr)
                    with tempfile.TemporaryDirectory() as work:
                        p = subprocess.run([*command, *args], cwd=work, capture_output=True,
                                           env=dict(os.environ, FLINT_WORKERS='2'),
                                           text=True, input=stdin, timeout=20)
                        self.assertEqual((p.returncode, p.stdout, p.stderr), (0, expected, ''))

    def test_read_stdin(self):
        # The maximum legal body spans many pipe writes. Split a UTF-8 scalar
        # across two reads to check that neither read requires valid text.
        body = '\0' + 'x' * (16777216 - 2) + 'é'
        self.compare('''import flint/bytes
import flint/io

@native_only @no_suspend fn read(n: Int) -> Int {
  case bytes.read_stdin(n) { Ok(b) -> bytes.length(b) Error(_) -> -1 }
}
@native_only pub fn main() -> Nil {
  io.println_int(read(-1))
  io.println_int(read(16777217))
  io.println_int(read(0))
  case io.read_line() { Ok(s) -> io.println(s) Error(_) -> io.println("missing") }
  case bytes.read_stdin(16777216) {
    Ok(b) -> {
      io.println_int(bytes.get_or(b, 0, -1))
      io.println_int(bytes.get_or(b, 16777215, -1))
    }
    Error(_) -> io.println("short")
  }
  case bytes.read_stdin(1) { Ok(b) -> io.println_int(bytes.get_or(b, 0, -1)) Error(_) -> Nil }
  case io.read_line() { Ok(s) -> io.println(s) Error(_) -> io.println("missing") }
  io.println_int(read(2))
  io.println_int(read(1))
}
''', '-1\n-1\n0\nheader\n0\n195\n169\nnext\n-1\n-1\n', stdin='header\r\n' + body + 'next\nx')

    def test_bytes(self):
        # RFC 3629 §4 excludes overlong forms, surrogates and scalars above
        # U+10FFFF. A valid prefix must still decode before a malformed tail.
        self.compare('''import flint/bytes
import flint/io

fn number(r: Result(Int, Nil)) -> Int { case r { Ok(n) -> n Error(_) -> -1 } }
fn size(r: Result(bytes.Bytes, Nil)) -> Int {
  case r { Ok(b) -> bytes.length(b) Error(_) -> -1 }
}
fn text(b: bytes.Bytes) -> String {
  case bytes.to_string(b) { Ok(s) -> s Error(_) -> "invalid" }
}
@native_only fn rune(b: bytes.Bytes, offset: Int) -> Nil {
  case bytes.decode(b, offset) {
    Ok(bytes.Rune(scalar, next)) -> { io.println_int(scalar) io.println_int(next) }
    Error(_) -> io.println("bad rune")
  }
}
@native_only fn malformed(xs: List(Int)) -> Nil {
  case bytes.from_list(xs) {
    Ok(b) -> { rune(b, 0) io.println(text(b)) }
    Error(_) -> io.println("not bytes")
  }
}
@native_only pub fn main() -> Nil {
  let b = bytes.from_string("Aé€🙂")
  io.println_int(bytes.length(b))
  io.println_int(number(bytes.get(b, 9)))
  io.println_int(number(bytes.get(b, -1)))
  io.println_int(number(bytes.get(b, 10)))
  rune(b, 0)
  rune(b, 1)
  rune(b, 3)
  rune(b, 6)
  rune(b, 2)
  rune(b, 10)
  case bytes.slice(b, 1, 5) { Ok(s) -> io.println(text(s)) Error(_) -> io.println("bounds") }
  io.println_int(size(bytes.slice(b, 2, 1)))
  io.println_int(size(bytes.slice(b, 10, 0)))
  io.println_int(size(bytes.slice(b, 9, 2)))
  io.println_int(size(bytes.slice(b, -1, 1)))
  io.println_int(size(bytes.slice(b, 1, -1)))
  io.println_int(size(bytes.from_list([-1])))
  io.println_int(size(bytes.from_list([0, 256])))
  case bytes.from_list([65, 0, 66]) { Ok(z) -> io.println(text(z)) Error(_) -> Nil }
  case bytes.from_list([65, 226, 130]) { Ok(t) -> { rune(t, 0) rune(t, 1) } Error(_) -> Nil }
  malformed([192, 128])
  malformed([237, 160, 128])
  malformed([244, 144, 128, 128])
}
''', '10\n130\n-1\n-1\n65\n1\n233\n3\n8364\n6\n128578\n10\nbad rune\nbad rune\n'
     'é€\n1\n0\n-1\n-1\n-1\n-1\n-1\nA\0B\n65\n1\nbad rune\n' + 'bad rune\ninvalid\n' * 3)

    def test_text_and_snapshots(self):
        # DESIGN's persistent collection tests retain an old root across an
        # update. Branch twice here so neither write can consume the prefix.
        self.compare('''import flint/dict
import flint/io
import flint/list
import flint/path
import flint/string
import flint/task
import flint/writer

fn flag(b: Bool) -> String { case b { True -> "yes" False -> "no" } }
fn value(r: Result(String, Nil)) -> String { case r { Ok(s) -> s Error(_) -> "invalid" } }
fn offset(r: Result(Int, Nil)) -> Int { case r { Ok(i) -> i Error(_) -> -1 } }
fn build(name: String) -> String {
  let w = writer.write(writer.new(), path.join("src", name))
  writer.finish(writer.write(w, ".fl"))
}
@native_only pub fn main() -> Nil {
  let s = "é::猫::z"
  io.println_int(string.byte_length(s))
  io.println(flag(string.starts_with(s, "é::")))
  io.println(flag(string.starts_with(s, "::")))
  io.println(flag(string.ends_with(s, "::z")))
  io.println(flag(string.ends_with(s, "猫")))
  io.println_int(offset(string.find(s, "::")))
  io.println_int(offset(string.find(s, "z")))
  io.println_int(offset(string.find(s, "x")))
  list.fold(string.split(s, "::"), Nil, fn(_, part) { io.println(part) })
  io.println(value(string.byte_slice(s, 4, 3)))
  io.println(value(string.byte_slice(s, 1, 1)))
  io.println(value(string.byte_slice(s, 4, 2)))
  io.println(value(string.byte_slice(s, 9, 2)))
  io.println(value(string.byte_slice(s, 10, 0)))
  let prefix = writer.write(writer.new(), "é")
  let left = writer.write(prefix, "clair")
  let right = writer.write(prefix, "cole")
  io.println(writer.finish(right))
  io.println(writer.finish(prefix))
  io.println(writer.finish(left))
  let d = dict.new() |> dict.insert("éclair", "first") |> dict.insert("école", "second")
  let updated = dict.insert(d, writer.finish(left), "replacement")
  io.println(value(dict.get(d, "éclair")))
  io.println(value(dict.get(updated, "éclair")))
  io.println(value(dict.get(updated, writer.finish(right))))
  io.println(value(dict.get(updated, "é")))
  case task.map(["one", "two"], build) {
    Ok(paths) -> list.fold(paths, Nil, fn(_, p) {
      io.println(p)
      io.println(path.dirname(p))
      io.println(path.basename(p))
    })
    Error(_) -> io.println("worker failure")
  }
}
''', '10\nyes\nno\nyes\nno\n2\n9\n-1\né\n猫\nz\n猫\ninvalid\ninvalid\ninvalid\n\n'
     'école\né\néclair\nfirst\nreplacement\nsecond\ninvalid\nsrc/one.fl\nsrc\none.fl\nsrc/two.fl\nsrc\ntwo.fl\n')

    def test_files(self):
        # DESIGN's SQLite boundary examples distinguish binary data from UTF-8
        # and explicit lengths from C strings. Keep both zero and 255 on disk.
        self.compare('''import flint/args
import flint/bytes
import flint/fs
import flint/io
import flint/list

@native_only fn names(r: Result(List(String), String)) -> Nil {
  case r { Ok(xs) -> list.fold(xs, Nil, fn(_, s) { io.println(s) }) Error(_) -> io.println("error") }
}
@native_only fn status(r: Result(Nil, String)) -> Nil {
  case r { Ok(_) -> io.println("ok") Error(_) -> io.println("error") }
}
@native_only fn read(name: String) -> Nil {
  case fs.read(name) {
    Error(_) -> io.println("missing")
    Ok(b) -> {
      io.println_int(bytes.length(b))
      list.fold([0, 1, 2], Nil, fn(_, i) {
        case bytes.get(b, i) { Ok(n) -> io.println_int(n) Error(_) -> io.println("short") }
      })
    }
  }
}
@native_only pub fn main() -> Nil {
  names(args.all())
  status(fs.mkdir("out"))
  case bytes.from_list([65, 0, 255]) {
    Ok(b) -> status(fs.write("out/tmp", b))
    Error(_) -> io.println("bad input")
  }
  status(fs.rename("out/tmp", "out/z"))
  read("out/tmp")
  read("out/z")
  status(fs.write("out/a", bytes.from_string("")))
  names(fs.list("out"))
  // A directory sorts by its name with the slash: '.' < '/' < '_'.
  status(fs.mkdir("out/a_"))
  status(fs.write("out/a_.c", bytes.from_string("")))
  status(fs.write("out/a_0", bytes.from_string("")))
  names(fs.list("out"))
  names(fs.entries("out"))
  names(fs.entries_with_suffix("out", ".c"))
  status(fs.remove("out/a_0"))
  status(fs.remove("out/a_.c"))
  status(fs.remove("out/a_"))
  status(fs.remove("out/z"))
  read("out/z")
  status(fs.remove("out/a"))
  status(fs.remove("out"))
  names(fs.list("out"))
  status(fs.remove("out"))
  status(fs.rename("out", "other"))
  status(fs.write("out/file", bytes.from_string("no parent")))
}
''', 'café * $HOME\n\n--flag\nok\nok\nok\nmissing\n3\n65\n0\n255\nok\na\nz\nok\nok\nok\na\na_\na_.c\na_0\nz\na\na_.c\na_/\na_0\nz\na_.c\na_/\nok\nok\nok\nok\nmissing\nok\nok\n'
     'error\nerror\nerror\nerror\n', args=('café * $HOME', '', '--flag'))

    def test_process(self):
        # POSIX exec and waitpid: an exit status of 127 is still a launched
        # child. Only the explicit shell should interpret the command string.
        self.compare(r'''import flint/bytes
import flint/io
import flint/process

fn text(b: bytes.Bytes) -> String { case bytes.to_string(b) { Ok(s) -> s Error(_) -> "invalid" } }
@native_only fn show(r: Result(process.Output, String)) -> Nil {
  case r {
    Ok(process.Output(status, out, err)) -> {
      io.println_int(status)
      io.println(text(out))
      io.println(text(err))
    }
    Error(_) -> io.println("launch failed")
  }
}
@native_only pub fn main() -> Nil {
  show(process.run("/bin/sh", ["-c", "printf '%s' \"$1\"; printf err >&2; exit 127", "sh", "a * $HOME"]))
  show(process.run("/bin/true", []))
  show(process.run("./missing", []))
}
''', '127\na * $HOME\nerr\n0\n\n\nlaunch failed\n')

    def test_native_only(self):
        # DESIGN §17: infer placement through a private helper. Returning the
        # input keeps worker transfer checks independent of the OS result type.
        for expr in ('args.all()', 'bytes.read_stdin(1)', 'fs.read("x")', 'fs.write("x", bytes.from_string(""))',
                     'fs.mkdir("x")', 'fs.list("x")', 'fs.rename("x", "y")',
                     'fs.remove("x")', 'process.run("/bin/true", [])'):
            with self.subTest(expr=expr):
                imports = 'import flint/' + expr.split('.')[0] + '\n'
                if 'bytes.' in expr and not expr.startswith('bytes.'):
                    imports += 'import flint/bytes\n'
                self.compare(imports + '''import flint/task
fn local(n: Int) -> Int { let result = ''' + expr + ''' n }
@native_only pub fn main() -> Nil {
  let rows = task.map([1], fn(n) { local(n) })
  Nil
}
''', reject=True)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    if ARM64:
        sys.argv.remove('--arm64')
    unittest.main()
