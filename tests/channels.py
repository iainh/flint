"""ROADMAP 0.23.0 §2: python3 tests/channels.py path/to/flint-or-front.

Exercise flint/channel across tasks on both native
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
                        p = subprocess.run([self.project / 'build/probe'], cwd=self.project,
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
        # in receive and await_reply leave abnormally, and the
        # group reports the first application error.
        self.main.write_text('''import flint/channel
import flint/io
import flint/string
import flint/task

@native_only
pub fn main() -> Nil {
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 0)
  let #(reply, wait) = channel.oneshot()
  let out = task.try_map([0, 1, 2], fn(n) {
    case n {
      0 -> Error("stop")
      1 -> case channel.receive(rx) { Ok(v) -> Ok(v) Error(_) -> Ok(-1) }
      _ -> case channel.await_reply(wait, within: 60_000) { Ok(v) -> Ok(v) Error(_) -> Ok(-2) }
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

    def test_timeouts_and_limits(self):
        self.main.write_text('''import flint/channel
import flint/io
import flint/string

pub fn main() -> Nil {
  let assert Ok(#(tx, rx)) = channel.bounded_with_limits(capacity: 0, max_waiters: 1)
  io.println(string.inspect(channel.send_within(tx, "a", within: 5)))
  let #(reply, wait) = channel.oneshot()
  io.println(string.inspect(channel.await_reply(wait, within: 5)))
  io.println(string.inspect(channel.await_reply(wait, within: 5)))
  io.println(string.inspect(channel.respond(reply, 1)))
  channel.close_sender(tx)
  io.println(string.inspect(channel.receive(rx)))
}
''')
        self.compare('Error(TimedSendTimeout("a"))\nError(ReplyTimedOut)\nError(ReplyCancelled)\nError(ReplyReceiverGone(1))\n'
                     'Error(ReceiveClosed)\n')

    def test_payloads_must_be_shareable(self):
        for call in ('channel.send(tx, fn(x: Int) { x })',
                     'channel.try_send(tx, fn(x: Int) { x })'):
            with self.subTest(call=call):
                self.main.write_text(f'''import flint/channel

pub fn main() -> Nil {{
  let assert Ok(#(tx, _rx)) = channel.bounded(capacity: 1)
  let _ = {call}
  Nil
}}
''')
                self.compare(reject='shareable')

    def test_blocking_operations_suspend(self):
        for call in ('channel.send(tx, 1)', 'channel.receive(rx)'):
            with self.subTest(call=call):
                self.main.write_text(f'''import flint/channel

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


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
