"""ROADMAP 0.23.0 §2: python3 tests/channels.py path/to/flint-or-front.

Exercise flint/channel and flint/select across tasks on both native
backends, with one and two CPU workers, and check the compile-time rules.
"""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class Channels(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = Path(tmp.name)
        (self.project / 'flint.toml').write_text('name = "probe"\nversion = "0.1.0"\n')
        self.main = self.project / 'src/main.fl'
        self.main.parent.mkdir()

    def compare(self, expected='', *, reject=None, env=None):
        for flags in ([], ['--release']):
            with self.subTest(flags=flags):
                extra = ['--format', 'compact'] if reject is not None else []
                p = subprocess.run([FLINT, 'build', *flags, *extra], cwd=self.project,
                                   capture_output=True, text=True, timeout=120)
                if reject is not None:
                    self.assertEqual((p.returncode, p.stdout), (1, ''), p.stderr)
                    self.assertRegex(p.stderr, rf'(?i)main\.fl:\d+:\d+: .*({reject})')
                    continue
                self.assertEqual(p.returncode, 0, p.stderr)
                for workers in ('1', '2'):
                    with self.subTest(workers=workers):
                        exe = 'probe.exe' if os.name == 'nt' else 'probe'
                        p = subprocess.run([self.project / 'build' / exe], cwd=self.project,
                                           env=dict(os.environ, FLINT_WORKERS=workers, **(env or {})),
                                           capture_output=True, text=True, timeout=30)
                        self.assertEqual((p.returncode, p.stdout, p.stderr), (0, expected, ''))

    def test_pipeline_through_parked_workers(self):
        # DESIGN §18: with one worker, the consumer parks on an unbuffered
        # channel and lends its permit, so the producers can run at all.
        self.main.write_text('''import flint/channel
import flint/io
import flint/task

fn collect(rx: channel.Receiver(Int), total: Int) -> Int {
  case channel.receive(rx) {
    Ok(n) -> collect(rx, total + n)
    Error(_) -> total
  }
}

@native_only
pub fn main() -> Nil {
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 0)
  let out = task.scope(fn(s) {
    let consumer = task.start(s, fn() { collect(rx, 0) })
    let sent = task.map([1, 2, 3, 4, 5, 6, 7, 8], fn(n) { channel.send(tx, n * n) == Ok(Nil) })
    channel.close_sender(tx)
    #(sent, task.await(consumer))
  })
  case out {
    Ok(#(Ok(flags), total)) -> {
      io.println_int(total)
      case flags == [True, True, True, True, True, True, True, True] { True -> io.println("all sent") False -> io.println("lost") }
    }
    _ -> io.println("failed")
  }
}
''')
        self.compare('204\nall sent\n')

    def test_select_fan_in_until_all_closed(self):
        # Two producers of different types merge through select_map. Every
        # value arrives once, and the selector ends with AllClosed.
        self.main.write_text('''import flint/channel
import flint/io
import flint/list
import flint/select
import flint/string
import flint/task

fn drain(s: select.Selector(String), seen: List(String)) -> List(String) {
  case select.wait(s) {
    Ok(item) -> drain(s, [item, ..seen])
    Error(select.AllClosed) -> seen
    Error(_) -> ["error", ..seen]
  }
}

@native_only
pub fn main() -> Nil {
  let assert Ok(#(ints, int_rx)) = channel.bounded(capacity: 1)
  let assert Ok(#(words, word_rx)) = channel.bounded(capacity: 0)
  let merged = select.new()
    |> select.select_map(select.on_receive(int_rx), fn(n) { "i" <> string.inspect(n) })
    |> select.select_map(select.on_receive(word_rx), fn(w) { "w" <> w })
  let out = task.scope(fn(s) {
    let a = task.start(s, fn() {
      list.each([1, 2, 3], fn(n) { let _ = channel.send(ints, n) Nil })
      channel.close_sender(ints)
    })
    let b = task.start(s, fn() {
      list.each(["x", "y"], fn(w) { let _ = channel.send(words, w) Nil })
      channel.close_sender(words)
    })
    let seen = drain(merged, [])
    task.await(a)
    task.await(b)
    list.sort(seen, string.compare)
  })
  io.println(string.inspect(out))
}
''')
        self.compare('Ok(["i1", "i2", "i3", "wx", "wy"])\n')

    def test_request_reply_through_cells(self):
        # A server task answers requests that carry their own Reply end.
        self.main.write_text('''import flint/channel
import flint/io
import flint/list
import flint/string
import flint/task

fn serve(rx: channel.Receiver(#(Int, channel.Reply(Int)))) -> Int {
  case channel.receive(rx) {
    Ok(#(n, reply)) -> {
      let _ = channel.respond(reply, n * 2)
      1 + serve(rx)
    }
    Error(_) -> 0
  }
}

@native_only
pub fn main() -> Nil {
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 1)
  let out = task.scope(fn(s) {
    let server = task.start(s, fn() { serve(rx) })
    let answers = list.map([1, 2, 3], fn(n) {
      let #(reply, wait) = channel.oneshot()
      let _ = channel.send(tx, #(n, reply))
      channel.await_reply(wait, within: 10_000)
    })
    channel.close_sender(tx)
    #(answers, task.await(server))
  })
  io.println(string.inspect(out))
  // A dropped Reply end abandons the cell.
  let #(reply, wait) = channel.oneshot()
  let _ = task.scope(fn(s) {
    let dropper = task.start(s, fn() { channel.abandon(reply) })
    task.await(dropper)
  })
  io.println(string.inspect(channel.await_reply(wait, within: 10_000)))
}
''')
        self.compare('Ok(#([Ok(2), Ok(4), Ok(6)], 3))\nError(ReplyAbandoned)\n')

    def test_cancellation_leaves_parked_waiters(self):
        # DESIGN §17: a sibling's Error cancels the group. Children parked
        # in receive, await_reply and select leave abnormally, and the
        # group reports the first application error.
        self.main.write_text('''import flint/channel
import flint/io
import flint/select
import flint/string
import flint/task

@native_only
pub fn main() -> Nil {
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 0)
  let #(reply, wait) = channel.oneshot()
  let out = task.try_map([0, 1, 2, 3], fn(n) {
    case n {
      0 -> Error("stop")
      1 -> case channel.receive(rx) { Ok(v) -> Ok(v) Error(_) -> Ok(-1) }
      2 -> case channel.await_reply(wait, within: 60_000) { Ok(v) -> Ok(v) Error(_) -> Ok(-2) }
      // A Selector holds closures, so each worker builds its own.
      _ -> {
        let idle = select.new()
          |> select.select_map(select.on_receive(rx), fn(v) { v })
          |> select.select_map(select.after(60_000), fn(_) { -3 })
        case select.wait(idle) { Ok(v) -> Ok(v) Error(_) -> Ok(-4) }
      }
    }
  })
  io.println(string.inspect(out))
  // tx and reply stay open, so the map can only finish through
  // cancellation. The callback held the last rx and wait, so both are gone.
  io.println(string.inspect(channel.try_send(tx, 5)))
  io.println(string.inspect(channel.respond(reply, 9)))
}
''')
        self.compare('Error(TryChildFailed(error: "stop", teardown: []))\nError(TrySendClosed(5))\nError(ReplyReceiverGone(9))\n')

    def test_outer_deadline(self):
        self.main.write_text('''import flint/channel
import flint/io
import flint/select
import flint/string
import flint/task

@native_only pub fn main() -> Nil {
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 0)
  let #(reply, wait) = channel.oneshot()
  let read = task.with_timeout(fn() { channel.receive(rx) }, within: 5)
  let put = task.with_timeout(fn() { channel.send_within(tx, 3, within: 60000) }, within: 5)
  let answer = task.with_timeout(fn() { channel.await_reply(wait, within: 60000) }, within: 5)
  let event = task.with_timeout(fn() {
    select.new() |> select.select(select.after(60000)) |> select.wait
  }, within: 5)
  io.println(string.inspect(#(read, put, answer, event)))
  io.println(string.inspect(channel.respond(reply, 9)))
  channel.close_receiver(rx)
  channel.close_sender(tx)
}
''')
        self.compare('#(Ok(TimedOut), Ok(TimedOut), Ok(TimedOut), Ok(TimedOut))\nError(ReplyReceiverGone(9))\n')

    def test_zero_wait_budget(self):
        self.main.write_text('''import flint/channel
import flint/io
import flint/option.{Some}
import flint/task

@native_only pub fn main() -> Nil {
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 1)
  let results = task.all {
    channel.receive(rx),
    task.blocking(fn() { io.println("unexpected entry") }),
  }
  case results {
    Ok(#(Error(channel.ReceiveWaitCapacityFull), Error(task.TaskFailure(Some(task.TaskWaitCapacityFull), [])))) -> io.println("refused")
    _ -> io.println("unexpected result")
  }
  assert channel.try_send(tx, 4) == Ok(Nil)
  assert channel.try_receive(rx) == Ok(4)
}
''')
        self.compare('refused\n', env={'FLINT_MAX_WAIT_THREADS': '0'})

    def test_timeouts_and_limits(self):
        self.main.write_text('''import flint/channel
import flint/io
import flint/select
import flint/string

pub fn main() -> Nil {
  let assert Ok(#(tx, rx)) = channel.bounded_with_limits(capacity: 0, max_waiters: 1)
  io.println(string.inspect(channel.send_within(tx, "a", within: 5)))
  let #(reply, wait) = channel.oneshot()
  io.println(string.inspect(channel.await_reply(wait, within: 5)))
  io.println(string.inspect(channel.await_reply(wait, within: 5)))
  io.println(string.inspect(channel.respond(reply, 1)))
  // Two receive branches on one channel need two of its waiter slots.
  let twice = select.new() |> select.select(select.on_receive(rx)) |> select.select(select.on_receive(rx))
  io.println(string.inspect(select.wait_within(twice, within: 5)))
  let once = select.new() |> select.select(select.map(select.on_receive(rx), fn(_) { Nil })) |> select.select(select.after(5))
  io.println(string.inspect(select.wait(once)))
  io.println(string.inspect(select.wait_within(once, within: 0)))
  channel.close_sender(tx)
  io.println(string.inspect(select.wait_within(once, within: 1000)))
  io.println(string.inspect(select.wait(select.new() |> select.select(select.on_receive(rx)))))
}
''')
        self.compare('Error(TimedSendTimeout("a"))\nError(ReplyTimedOut)\nError(ReplyCancelled)\nError(ReplyReceiverGone(1))\n'
                     'Error(SelectWaitersFull)\nOk(Nil)\nError(SelectTimedOut)\nOk(Nil)\nError(AllClosed)\n')

    def test_stored_transform_captures(self):
        for builder in ('select.map(', 'select.select_map(select.new(), '):
            with self.subTest(builder=builder):
                self.main.write_text(f'''import flint/select

pub fn main() -> Nil {{
  let nested = select.new() |> select.select(select.after(0))
  let _ = {builder}select.after(0), fn(_) {{ select.wait(nested) }})
  Nil
}}
''')
                self.compare(reject='shareable')
        self.main.write_text('''import flint/select

pub fn main() -> Nil {
  let message = "ready"
  let event = select.map(select.after(0), fn(_) { message })
  let s = select.new() |> select.select_map(event, fn(text) { text <> message })
  assert select.wait(s) == Ok("readyready")
  assert select.wait(s) == Ok("readyready")
}
''')
        self.compare()

    def test_selectors_stay_on_their_task(self):
        # Event and Selector hold transform closures, which workers cannot
        # capture; tokens and channel ends can cross freely.
        self.main.write_text('''import flint/select
import flint/task

@native_only
pub fn main() -> Nil {
  let s = select.new() |> select.select(select.after(1))
  let _ = task.map([1], fn(_) { select.wait(s) })
  Nil
}
''')
        self.compare(reject='shareable')

    def test_payloads_must_be_shareable(self):
        for call in ('channel.send(tx, fn(x: Int) { x })',
                     'channel.try_send(tx, fn(x: Int) { x })',
                     'select.choose([select.on_send(tx, fn(x: Int) { x })])'):
            with self.subTest(call=call):
                self.main.write_text(f'''import flint/channel
import flint/select

pub fn main() -> Nil {{
  let assert Ok(#(tx, _rx)) = channel.bounded(capacity: 1)
  let _ = {call}
  Nil
}}
''')
                self.compare(reject='shareable')

    def test_blocking_operations_suspend(self):
        for call in ('channel.send(tx, 1)', 'channel.receive(rx)', 'select.wait(select.new())'):
            with self.subTest(call=call):
                self.main.write_text(f'''import flint/channel
import flint/select

@no_suspend
fn step(tx: channel.Sender(Int), rx: channel.Receiver(Int)) -> Nil {{
  let _ = {call}
  Nil
}}

pub fn main() -> Nil {{
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 1)
  step(tx, rx)
}}
''')
                self.compare(reject='may suspend')
        # try_send and try_receive never park.
        self.main.write_text('''import flint/channel
import flint/io
import flint/string

@no_suspend
fn step(tx: channel.Sender(Int), rx: channel.Receiver(Int)) -> Result(Int, channel.TryReceiveError) {
  let _ = channel.try_send(tx, 1)
  channel.try_receive(rx)
}

pub fn main() -> Nil {
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 1)
  io.println(string.inspect(step(tx, rx)))
}
''')
        self.compare('Ok(1)\n')

    def test_loops_release_handles_as_they_go(self):
        # The last step may wait for the handles that the loop passed to
        # close, so a loop can't hold its list until it returns.
        self.main.write_text('''import flint/channel
import flint/io
import flint/option.{type Option, None, Some}
import flint/task

type Job { Job(Int, channel.Sender(Int)) }
type Box(a) { Box(a) }
type Link { End Link(channel.Sender(Int), Link) }

fn closed(rx: channel.Receiver(Int), n: Int) -> Int {
  case channel.try_receive(rx) { Ok(_) -> closed(rx, n + 1) Error(channel.TryReceiveClosed) -> n Error(_) -> -1 }
}
fn direct(xs: List(channel.Sender(Int)), rx: channel.Receiver(Int)) -> Int {
  case xs { [tx, ..rest] -> { let _ = channel.try_send(tx, 1) direct(rest, rx) } [] -> closed(rx, 0) }
}
fn records(xs: List(Job), rx: channel.Receiver(Int)) -> Int {
  case xs { [Job(n, tx), ..rest] -> { let _ = channel.try_send(tx, n) records(rest, rx) } [] -> closed(rx, 0) }
}
fn boxes(xs: List(Box(Option(channel.Sender(Int)))), rx: channel.Receiver(Int)) -> Int {
  case xs { [Box(Some(tx)), ..rest] -> { let _ = channel.try_send(tx, 1) boxes(rest, rx) } [_, ..rest] -> boxes(rest, rx) [] -> closed(rx, 0) }
}
fn calls(xs: List(fn() -> Nil), rx: channel.Receiver(Int)) -> Int {
  case xs { [f, ..rest] -> { f() calls(rest, rx) } [] -> closed(rx, 0) }
}
fn links(xs: Link, rx: channel.Receiver(Int)) -> Int {
  case xs { Link(tx, rest) -> { let _ = channel.try_send(tx, 1) links(rest, rx) } End -> closed(rx, 0) }
}
fn waits(xs: List(channel.Sender(Int)), rx: channel.Receiver(Int), sum: Int) -> Int {
  case xs { [tx, ..rest] -> { let _ = channel.try_send(tx, 1) waits(rest, rx, sum) } [] -> drain(rx, sum) }
}
fn drain(rx: channel.Receiver(Int), sum: Int) -> Int {
  case channel.receive(rx) { Ok(n) -> drain(rx, sum + n) Error(_) -> sum }
}
fn open() -> #(channel.Sender(Int), channel.Receiver(Int)) {
  let assert Ok(pair) = channel.bounded(capacity: 8)
  pair
}
fn a() -> Int { let #(tx, rx) = open() direct([tx, tx, tx], rx) }
fn b() -> Int { let #(tx, rx) = open() records([Job(1, tx), Job(2, tx)], rx) }
fn c() -> Int { let #(tx, rx) = open() boxes([Box(Some(tx)), Box(None)], rx) }
fn d() -> Int { let #(tx, rx) = open() let f = fn() { let _ = channel.try_send(tx, 1) Nil } calls([f, f], rx) }
fn e() -> Int { let #(tx, rx) = open() links(Link(tx, Link(tx, End)), rx) }

@native_only pub fn main() -> Nil {
  io.println_int(a())
  io.println_int(b())
  io.println_int(c())
  io.println_int(d())
  io.println_int(e())
  let r = task.scope(fn(s) {
    let h = task.start(s, fn() { let #(tx, rx) = open() waits([tx, tx, tx, tx], rx, 0) })
    task.await(h)
  })
  assert r == Ok(4)
  io.println("ok")
}
''')
        self.compare('3\n2\n1\n2\n2\nok\n')


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
