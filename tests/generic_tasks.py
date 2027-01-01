"""Flint 0.14: python3 tests/generic_tasks.py path/to/flint [--arm64]."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from arm64 import RUNNER

class GenericTasks(unittest.TestCase):
    def compare(self, source, expected='', *, reject=None):
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp)
            manifest = 'name = "probe"\nversion = "0.1.0"\n'
            (project / 'flint.toml').write_text(manifest)
            (project / 'src').mkdir()
            if 'import handle' in source:
                (project / 'src/handle.fl').write_text(
                    '@scoped\npub opaque type Statement { RawStatement(Int) }\n'
                )
            (project / 'src/main.fl').write_text(source)
            builds = ([], ['--release'])
            command = [project / 'build/probe']
            if ARM64:
                target = 'aarch64-linux-musl'
                builds = (['--release', '--target', target],)
                command = [*RUNNER, project / 'build' / target / 'release/probe']
            for flags in builds:
                with self.subTest(flags=flags):
                    extra = ['--format', 'compact'] if reject is not None else []
                    p = subprocess.run([FLINT, 'build', *flags, *extra], cwd=project,
                                       capture_output=True, text=True, timeout=180 if ARM64 else 30)
                    if reject is not None:
                        self.assertEqual((p.returncode, p.stdout), (1, ''), p.stderr)
                        self.assertRegex(p.stderr, rf'(?i)main\.fl:\d+:\d+: .*({reject})')
                        continue
                    self.assertEqual(p.returncode, 0, p.stderr)
                    for workers in ('1', '2'):
                        with self.subTest(workers=workers):
                            p = subprocess.run(command, cwd=project,
                                               env=dict(os.environ, FLINT_WORKERS=workers),
                                               capture_output=True, text=True, timeout=20)
                            self.assertEqual((p.returncode, p.stdout, p.stderr), (0, expected, ''))

    def test_mixed_signatures(self):
        # DESIGN §§17–18: map and all retain every application error in order.
        # Give each try_ group only one failing child: observation order can vary.
        # Keep all signatures in one binary so dispatch cannot assume one layout.
        self.compare('''import flint/array
import flint/io
import flint/list
import flint/string
import flint/task

type Source { Source(String, Int) }
type Module { Module(String) }
type Diagnostic { Diagnostic(String, Int) }

fn parse(src: Source) -> Result(Module, Diagnostic) {
  case src {
    Source(name, line) -> case line {
      0 -> Ok(Module(string.append("module:", name)))
      _ -> Error(Diagnostic(string.append("bad:", name), line))
    }
  }
}
@native_only fn show(rows: Result(List(Result(Module, Diagnostic)), task.RuntimeFailure)) -> Nil {
  case rows {
    Ok(xs) -> list.fold(xs, Nil, fn(_, x) {
      case x {
        Ok(Module(name)) -> io.println(name)
        Error(Diagnostic(name, line)) -> { io.println(name) io.println_int(line) }
      }
    })
    Error(_) -> io.println("runtime failure")
  }
}
@native_only fn checked(rows: Result(List(Module), task.TryTaskFailure(Diagnostic))) -> Nil {
  case rows {
    Ok(xs) -> list.fold(xs, Nil, fn(_, x) { case x { Module(name) -> io.println(name) } })
    Error(task.TryChildFailed(Diagnostic(name, line), _)) -> {
      io.println(string.append("child:", name))
      io.println_int(line)
    }
    Error(task.TryRuntimeFailed(_)) -> io.println("runtime failure")
  }
}

@native_only fn pair(rows: Result(#(Module, Module), task.TryTaskFailure(Diagnostic))) -> Nil {
  case rows {
    Ok(#(x, y)) -> checked(Ok([x, y]))
    Error(e) -> checked(Error(e))
  }
}
// RuntimeFailure is an alias, so it unifies with the TaskFailure it names.
fn numbers() -> Result(List(Int), task.TaskFailure) {
  task.map([7, 3], fn(n) { n * 2 })
}
// DESIGN §17: discard consumes the right, but the scope still joins the child.
fn scoped(name: String) -> Result(Array(String), task.RuntimeFailure) {
  task.scope(fn(s) {
    let first = task.start(s, fn() { string.append(name, "!") })
    let unused = task.start(s, fn() { parse(Source(name, 42)) })
    task.discard(unused)
    let label = task.await(first)
    let saved = Module(label)
    let next = task.start(s, fn() {
      case saved {
        Module(text) -> case text == label {
          True -> array.new(2, text)
          False -> array.new(0, "")
        }
      }
    })
    task.await(next)
  })
}
@native_only pub fn main() -> Nil {
  let name = string.append("al", "pha")
  let a = Source(name, 0)
  let b = Source("beta", 9)
  let c = Source("gamma", 0)
  let d = Source("delta", 2)
  show(task.map([b, a, d, c], parse))
  case task.all { parse(c), parse(d), parse(b) } {
    Ok(#(x, y, z)) -> show(Ok([x, y, z]))
    Error(f) -> show(Error(f))
  }
  checked(task.try_map([a, b, c], parse))
  checked(task.try_map_limit([c, a], parse, concurrency: 2))
  pair(task.try_all { parse(a), parse(d) })
  pair(task.try_all { parse(a), parse(c) })
  case numbers() {
    Ok(xs) -> list.fold(xs, Nil, fn(_, x) { io.println_int(x) })
    Error(_) -> io.println("numbers failed")
  }
  case task.map_limit(["x", "yz"], fn(s) { string.append(name, s) }, concurrency: 1) {
    Ok(xs) -> list.fold(xs, Nil, fn(_, x) { io.println(x) })
    Error(_) -> io.println("map failed")
  }
  case scoped(name) {
    Ok(xs) -> case array.get(xs, 1) {
      Ok(label) -> io.println(label)
      Error(_) -> io.println("bounds")
    }
    Error(_) -> io.println("scope failed")
  }
  io.println(name)
}
''', 'bad:beta\n9\nmodule:alpha\nbad:delta\n2\nmodule:gamma\n'
     'module:gamma\nbad:delta\n2\nbad:beta\n9\n'
     'child:bad:beta\n9\nmodule:gamma\nmodule:alpha\n'
     'child:bad:delta\n2\nmodule:alpha\nmodule:gamma\n'
     '14\n6\nalphax\nalphayz\nalpha!\nalpha\n')

    def test_nested_literals(self):
        # src/parser.zig accepts a literal NUL, not a Flint \0 escape. Python
        # writes the byte here. src/rt.h excludes only the trailing terminator.
        # DESIGN §§17, 22: read results in input order after the join, then
        # release every owning slot, including repeated children.
        self.compare('''import flint/io
import flint/list
import flint/task

type Side { Left Right }
type Row { Row(Side, List(List(String))) }

@native_only pub fn main() -> Nil {
  let text = "A\0B"
  case task.map([Right, Right, Left], fn(side) { Row(side, [[], [text, "A\0B"]]) }) {
    Ok(rows) -> list.fold(rows, Nil, fn(_, row) {
      case row {
        Row(side, groups) -> {
          case side { Left -> io.println("L") Right -> io.println("R") }
          list.fold(groups, Nil, fn(_, group) {
            list.fold(group, Nil, fn(_, s) { io.println(s) })
            io.println(".")
          })
        }
      }
    })
    Error(_) -> io.println("map failed")
  }
}
''', ''.join(side + '\n.\nA\0B\nA\0B\n.\n' for side in 'RRL'))

    def test_unsafe_worker_data(self):
        # DESIGN §§16–18: a function type cannot prove its hidden captures
        # shareable. Test the data path, independent of the worker's captures.
        self.compare('''import flint/task
type Box { Box(fn(Int) -> Int) }
fn identity(n: Int) -> Int { n }
fn run(items: List(Box)) -> Nil {
  let rows = task.map(items, fn(_) { 1 })
  Nil
}
@native_only pub fn main() -> Nil { run([Box(identity)]) }
''', reject='shareable|worker.safe|transfer|sendable')

        for expr in ('task.map([1], fn(_) { Box(identity) })',
                     'task.try_map([1], fn(_) { Error(Box(identity)) })',
                     'task.scope(fn(s) { let h = task.start(s, fn() { identity }) task.await(h) })'):
            with self.subTest(expr=expr):
                self.compare('''import flint/task
type Box(a) { Box(a) }
fn identity(n: Int) -> Int { n }
pub fn main() -> Nil { let rows = ''' + expr + ' Nil }', reject='shareable')

    def test_nested_statement(self):
        self.compare('''import flint/task
import handle
type Box(a) { Box(a) }
// A handle parameter is a loan. A call result reaches specialization.
fn items() -> List(Box(Array(handle.Statement))) { [] }
fn run() {
  task.map(items(), fn(_) { 1 })
}
pub fn main() -> Nil { Nil }
''', reject='shareable')


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    ARM64 = '--arm64' in sys.argv
    if ARM64:
        sys.argv.remove('--arm64')
    unittest.main()
