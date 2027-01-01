"""ROADMAP 0.7: exercise structured tasks on both native backends."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class Tasks(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = Path(tmp.name)
        (self.project / 'flint.toml').write_text('name = "probe"\nversion = "0.1.0"\n')
        self.main = self.project / 'src/main.fl'
        self.main.parent.mkdir()

    def compare(self, expected='', *, reject=None):
        for flags in ([], ['--release']):
            with self.subTest(flags=flags):
                extra = ['--format', 'compact'] if reject is not None else []
                p = subprocess.run([FLINT, 'build', *flags, *extra], cwd=self.project,
                                   capture_output=True, text=True, timeout=30)
                if reject is not None:
                    self.assertEqual((p.returncode, p.stdout), (1, ''), p.stderr)
                    self.assertRegex(p.stderr, rf'(?i)main\.fl:\d+:\d+: .*({reject})')
                    continue
                self.assertEqual(p.returncode, 0, p.stderr)
                for workers in ('1', '2'):
                    with self.subTest(workers=workers):
                        p = subprocess.run([self.project / 'build/probe'], cwd=self.project,
                                           env=dict(os.environ, FLINT_WORKERS=workers),
                                           capture_output=True, text=True, timeout=10)
                        self.assertEqual((p.returncode, p.stdout, p.stderr), (0, expected, ''))

    def test_compiler_owned_modules_without_task_import(self):
        self.main.write_text('pub fn main() -> Nil { Nil }\n')
        (self.main.parent / 'flint').mkdir()
        for name in ('task', 'channel', 'select', 'actor', 'supervisor'):
            with self.subTest(name=name):
                module = self.main.parent / f'flint/{name}.fl'
                module.write_text('pub fn fake() -> Nil { Nil }\n')
                p = subprocess.run([FLINT, 'check'], cwd=self.project, capture_output=True, text=True, timeout=30)
                module.unlink()
                self.assertEqual(p.returncode, 1, p.stderr)
                self.assertIn('reserved module prefix flint/', p.stderr)

    def test_nested_maps(self):
        # DESIGN §§17–18: even the last worker must make progress at a join.
        # Keep the shared list live after both levels have released their captures.
        self.main.write_text('''import flint/io
import flint/list
import flint/task

fn digits(xs: List(Int)) -> Int {
  list.fold(xs, 0, fn(acc, x) { acc * 10 + x })
}
@native_only
pub fn main() -> Nil {
  let offsets = list.reverse([3, 1])
  let rows = task.map_limit([5, 0, 2, 1], fn(x) {
    case task.map(offsets, fn(y) { x + y }) {
      Ok(values) -> digits(values)
      Error(_) -> -1
    }
  }, concurrency: 2)
  case rows {
    Ok(values) -> list.fold(values, Nil, fn(_, n) { io.println_int(n) })
    Error(_) -> io.println("failed")
  }
  io.println_int(digits(offsets))
}
''')
        self.compare('68\n13\n35\n24\n13\n')

    def test_limits_and_failures(self):
        # DESIGN §17: validate the limit before the empty fast path. Only one
        # child fails so the expected error does not depend on scheduling.
        self.main.write_text('''import flint/io
import flint/list
import flint/option.{Some}
import flint/task

@no_suspend pub fn twice(x: Int) -> Int { x * 2 }
@no_suspend pub fn checked(x: Int) -> Result(Int, Int) {
  case x < 0 { True -> Error(100 - x) False -> Ok(twice(x)) }
}
@native_only fn ok(xs: List(Int)) -> Nil {
  io.println("ok")
  list.fold(xs, Nil, fn(_, x) { io.println_int(x) })
}
@native_only fn failure(f: task.TaskFailure) -> Nil {
  case f {
    task.TaskFailure(Some(task.TaskInvalidConcurrency(n)), []) -> { io.println("limit") io.println_int(n) }
    task.TaskFailure(Some(task.TaskLaunchFailed), []) -> io.println("launch")
    _ -> io.println("other")
  }
}
@native_only fn show(r: Result(List(Int), task.RuntimeFailure)) -> Nil {
  case r { Ok(xs) -> ok(xs) Error(f) -> failure(f) }
}
@native_only fn show_try(r: Result(List(Int), task.TryTaskFailure(Int))) -> Nil {
  case r {
    Ok(xs) -> ok(xs)
    Error(task.TryChildFailed(n, [])) -> { io.println("child") io.println_int(n) }
    Error(task.TryChildFailed(_, _)) -> io.println("teardown")
    Error(task.TryRuntimeFailed(f)) -> failure(f)
  }
}
@native_only fn probe(xs: List(Int), n: Int) -> Nil {
  show(task.map_limit(xs, twice, concurrency: n))
  show_try(task.try_map_limit(xs, checked, concurrency: n))
}
@native_only pub fn main() -> Nil {
  probe([], 0)
  probe([], -3)
  probe([-7], 0)
  probe([-7], -3)
  probe([], 1)
  probe([4, 1], 1)
  show_try(task.try_map([9, -7, 4], checked))
  show_try(task.try_map_limit([3, -2, 1], checked, concurrency: 2))
  show_try(task.try_map([5, 2, 8], checked))
  case task.all { twice(8), 3, 1, 4, 6, 8, 9, 0, 2, twice(7) } {
    Ok(#(a, b, c, d, e, f, g, h, i, j)) -> ok([a, b, c, d, e, f, g, h, i, j])
    Error(f) -> failure(f)
  }
  case task.try_all { checked(7), checked(-5) } {
    Ok(#(a, b)) -> ok([a, b])
    Error(task.TryChildFailed(n, [])) -> { io.println("child") io.println_int(n) }
    Error(_) -> io.println("other")
  }
  show([3, 4] |> task.map_limit(twice, concurrency: 1))
}
''')
        self.compare('limit\n0\nlimit\n0\nlimit\n-3\nlimit\n-3\n' * 2 +
                     'ok\nok\nok\n8\n2\nok\n8\n2\nchild\n107\nchild\n102\nok\n10\n4\n16\n'
                     'ok\n16\n3\n1\n4\n6\n8\n9\n0\n2\n14\nchild\n105\nok\n6\n8\n')

    def test_groups(self):
        # DESIGN §17: each expression keeps its own type and its position in
        # the tuple. try_all needs one error type and reports the first Error.
        self.main.write_text('''import flint/io
import flint/string
import flint/task

fn half(n: Int) -> Result(Int, String) {
  case n % 2 == 0 { True -> Ok(n / 2) False -> Error(string.append("odd:", "n")) }
}
fn label(n: Int) -> Result(String, String) {
  case n > 0 { True -> Ok(string.append("#", "x")) False -> Error("negative") }
}
@native_only fn report(r: Result(#(Int, String), task.TryTaskFailure(String))) -> Nil {
  case r {
    Ok(#(n, s)) -> { io.println_int(n) io.println(s) }
    Error(task.TryChildFailed(e, [])) -> io.println(e)
    Error(_) -> io.println("runtime")
  }
}
@native_only pub fn main() -> Nil {
  let suffix = string.append("!", "")
  case task.all { string.append("a", suffix), 41 + 1, half(3), [1, 2] } {
    Ok(#(text, n, odd, xs)) -> {
      io.println(text)
      io.println_int(n)
      case odd { Ok(_) -> io.println("even") Error(e) -> io.println(e) }
      case xs { [_, b] -> io.println_int(b) _ -> Nil }
    }
    Error(_) -> io.println("failed")
  }
  report(task.try_all { half(8), label(1) })
  report(task.try_all { half(8), label(-1) })
  report(task.try_all { half(7), label(2) })
}
''')
        self.compare('a!\n42\nodd:n\n2\n4\n#x\nnegative\nodd:n\n')
        self.main.write_text('''import flint/task
fn half(n: Int) -> Result(Int, String) { Ok(n) }
fn code(n: Int) -> Result(Int, Int) { Ok(n) }
pub fn main() -> Nil {
  let r = task.try_all { half(1), code(2) }
  Nil
}
''')
        self.compare(reject='mismatch|expected')

    def test_dependent_scope(self):
        # DESIGN §17: consume the sibling right on both paths. Discarding a
        # result leaves the scope responsible for joining that child.
        self.main.write_text('''import flint/io
import flint/task
fn compute(seed: Int) -> Result(Int, task.RuntimeFailure) {
  task.scope(fn(s) {
    let first = task.start(s, fn() { seed + 3 })
    let sibling = task.start(s, fn() { seed * 2 })
    let n = task.await(first)
    let next = task.start(s, fn() { n * 5 })
    task.discard(sibling)
    task.await(next)
  })
}
@native_only pub fn main() -> Nil {
  case compute(4) { Ok(n) -> io.println_int(n) Error(_) -> io.println("failed") }
}
''')
        self.compare('35\n')

    def test_await_positions(self):
        # DESIGN §17: await returns the child's value wherever it appears.
        # Effects before it still run first, and a continuation must keep
        # seeing outer names even when an arm rebinds them.
        self.main.write_text('''import flint/io
import flint/string
import flint/task

@native_only fn trace(label: String, n: Int) -> Int { io.println(label) n }
fn pair(a: Int, b: Int) -> Int { a * 100 + b }

@native_only fn positions(flag: Bool) -> Result(#(Int, Int, String), task.RuntimeFailure) {
  task.scope(fn(s) {
    let x = 1
    let h = task.start(s, fn() { 5 })
    let g = task.start(s, fn() { string.append("ab", "cd") })
    let k = task.start(s, fn() { 7 })
    let y = case flag {
      True -> {
        let x = 100
        task.await(h) + x
      }
      False -> {
        task.discard(h)
        0
      }
    }
    let z = pair(trace("before", 3), task.await(k)) - x
    #(y + x, z, string.append(task.await(g), "!"))
  })
}

// An Error returned normally is data, and nested scopes keep their own
// awaits: the inner scope runs inside a child and inside the body.
@native_only fn nested() -> Result(Result(Int, String), task.RuntimeFailure) {
  task.scope(fn(s) {
    let outer = task.start(s, fn() {
      case task.scope(fn(inner) {
        let a = task.start(inner, fn() { 20 })
        task.await(a) * 2
      }) {
        Ok(n) -> n
        Error(_) -> -1
      }
    })
    let here = task.scope(fn(inner) {
      let b = task.start(inner, fn() { 2 })
      task.await(b)
    })
    case here {
      Ok(n) -> Ok(task.await(outer) + n)
      Error(_) -> {
        task.discard(outer)
        Error("inner failed")
      }
    }
  })
}

type Row { Row(a: Int, b: String) }
fn sub(from x: Int, minus y: Int) -> Int { x - y }

// Labelled arguments, a record update and an unsafe block may await too.
@native_only fn shapes() -> Result(Int, task.RuntimeFailure) {
  task.scope(fn(s) {
    let a = task.start(s, fn() { 10 })
    let b = task.start(s, fn() { 3 })
    let c = task.start(s, fn() { 40 })
    let d = task.start(s, fn() { 500 })
    let r = Row(..Row(a: 1, b: "kept"), a: task.await(c))
    sub(minus: task.await(b), from: task.await(a)) + r.a + string.length(r.b) + unsafe { task.await(d) }
  })
}

@native_only pub fn main() -> Nil {
  case shapes() {
    Ok(n) -> io.println_int(n)
    Error(_) -> io.println("failed")
  }
  case positions(True) {
    Ok(#(y, z, label)) -> { io.println_int(y) io.println_int(z) io.println(label) }
    Error(_) -> io.println("failed")
  }
  case positions(False) {
    Ok(#(y, _, _)) -> io.println_int(y)
    Error(_) -> io.println("failed")
  }
  case nested() {
    Ok(Ok(n)) -> io.println_int(n)
    Ok(Error(e)) -> io.println(e)
    Error(_) -> io.println("failed")
  }
}
''')
        self.compare('551\nbefore\n106\n306\nabcd!\nbefore\n1\n42\n')

    def test_outer_cancellation(self):
        # DESIGN §17: cancellation from an enclosing group is not a local
        # Error. A scope or map nested in a worker callback, and yield, leave
        # through helpers that hold owned strings without reaching their
        # fallback arms, and the batch reports the sibling's Error.
        self.main.write_text('''import flint/io
import flint/string
import flint/task

@no_suspend fn spin(n: Int) -> Int {
  case n <= 0 || task.is_cancelled() { True -> n False -> spin(n - 1) }
}
fn yielding(n: Int) -> Int {
  case n <= 0 { True -> 0 False -> { task.yield() yielding(n - 1) } }
}
fn scoped(n: Int) -> Int {
  let label = string.append("held", "!")
  let r = task.scope(fn(s) {
    let h = task.start(s, fn() { spin(n) })
    task.await(h)
  })
  case r {
    Ok(v) -> v + string.length(label)
    Error(_) -> panic as "scope fallback ran"
  }
}
fn mapped(n: Int) -> Int {
  let label = string.append("map", "!")
  case task.map([n], spin) {
    Ok([v]) -> v + string.length(label)
    _ -> panic as "map fallback ran"
  }
}
fn helper(i: Int) -> Int {
  let extra = string.append("x", "y")
  let v = case i {
    1 -> scoped(1000000000)
    2 -> mapped(1000000000)
    _ -> yielding(1000000000)
  }
  v + string.length(extra)
}
fn round() -> Int {
  let r = task.try_map([0, 1, 2, 3], fn(i) {
    case i {
      0 -> { let _ = spin(200000) Error(string.append("stop", "")) }
      _ -> Ok(helper(i))
    }
  })
  case r { Error(task.TryChildFailed("stop", [])) -> 1 _ -> 0 }
}
fn rounds(k: Int, acc: Int) -> Int {
  case k { 0 -> acc _ -> rounds(k - 1, acc + round()) }
}
@native_only pub fn main() -> Nil {
  io.println_int(rounds(20, 0))
  io.println_int(spin(3))
}
''')
        self.compare('20\n0\n')
        # Preloading LeakSanitizer checks that every abnormal exit released
        # what it held. Skip where the compiler has no runtime for it.
        lsan = subprocess.run(['gcc', '-print-file-name=libasan.so'], capture_output=True, text=True).stdout.strip()
        if not os.path.isabs(lsan):
            return
        p = subprocess.run([self.project / 'build/probe'], cwd=self.project, capture_output=True, text=True, timeout=60,
                           env=dict(os.environ, FLINT_WORKERS='4', LD_PRELOAD=lsan, ASAN_OPTIONS='detect_leaks=1'))
        self.assertEqual((p.returncode, p.stdout, p.stderr), (0, '20\n0\n', ''))

    def test_worker_placement(self):
        self.main.write_text('''import flint/task
@native_only @no_suspend fn local(x: Int) -> Int { x + 1 }
@native_only pub fn main() -> Nil {
  let rows = task.map([1], local)
  Nil
}
''')
        self.compare(reject='native|worker|placement')

        self.main.write_text('''import flint/task
import flint/io
fn read(x: Int) -> Int { let line = io.read_line() x }
@native_only pub fn main() -> Nil {
  let rows = task.map([1], fn(x) { read(x) })
  Nil
}
''')
        self.compare(reject='native|worker|placement')

    def test_result_rights(self):
        for name, body in [
            ('double', 'task.discard(h) task.await(h)'),
            ('missing', 'case flag { True -> task.await(h) False -> 0 }'),
            ('capture', '''let other = task.start(s, fn() { task.discard(h) 2 })
    task.await(other)'''),
            ('owner', '''let other = task.start(s, fn() {
      let inner = task.start(s, fn() { 3 })
      task.discard(inner)
      2
    })
    task.discard(h)
    task.await(other)'''),
        ]:
            with self.subTest(name=name):
                self.main.write_text(f'''import flint/task
fn compute(flag: Bool) -> Result(Int, task.RuntimeFailure) {{
  task.scope(fn(s) {{
    let h = task.start(s, fn() {{ 1 }})
    {body}
  }})
}}
pub fn main() -> Nil {{
  let result = compute(True)
  Nil
}}
''')
                self.compare(reject='handle|right|consum|await|discard|scope|captur')


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
