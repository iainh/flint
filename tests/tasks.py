"""ROADMAP 0.7: exercise structured tasks on both native backends."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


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
                        probe = 'probe.exe' if os.name == 'nt' else 'probe'
                        p = subprocess.run([self.project / 'build' / probe], cwd=self.project,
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

    def test_scoped_receiver(self):
        self.main.write_text('''import flint/actor as a
import flint/channel
import flint/option.{Some}
import flint/string
import flint/task

fn handle(state: String, msg: String) -> a.Next(String, Nil) {
  case msg {
    "stop" -> a.Stop(state)
    _ -> a.Continue(string.append(state, msg))
  }
}
@native_only pub fn main() -> Nil {
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 2)
  let result = task.scope(fn(scope) {
    let builder = a.receiver("a", on_message: handle)
      |> a.receiver_on_stop(fn(last) {
        let assert Ok(Nil) = channel.try_send(tx, last)
        Nil
      })
    let bad = a.receiver_mailbox(builder, capacity: 0, max_waiters: 1)
    let assert Error(a.InvalidMailboxConfig(0, 1)) = a.start(bad, in: scope)
    let assert Ok(box) = builder |> a.receiver_mailbox(capacity: 4, max_waiters: 0) |> a.start(in: scope)
    assert a.try_send(to: box, message: "b") == Ok(Nil)
    let sent = task.start(scope, fn() { a.try_send(to: box, message: "c") })
    assert task.await(sent) == Ok(Nil)
    assert a.try_send(to: box, message: "stop") == Ok(Nil)
    assert channel.receive(rx) == Ok(Some("abc"))
    assert a.try_send(to: box, message: "late") == Error(a.TrySendStopped("late"))
    let assert Ok(idle) = a.start(builder, in: scope)
    idle
  })
  let assert Ok(closed) = result
  assert a.try_send(to: closed, message: "after") == Error(a.TrySendStopped("after"))
  assert channel.try_receive(rx) == Ok(Some("a"))
}
''')
        self.compare()
        self.leak_check('')

    def test_receiver_shutdown(self):
        # The first handler owns its state while parked. A second message
        # fills the ring. Shutdown must wake the handler and discard the ring.
        self.main.write_text('''import flint/actor
import flint/channel
import flint/option.{None}
import flint/string
import flint/task

@native_only pub fn main() -> Nil {
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 1)
  let assert Ok(#(gate, blocked)) = channel.bounded(capacity: 1)
  let assert Ok(#(done, stopped)) = channel.bounded(capacity: 1)
  let result = task.scope(fn(s) {
    let builder = actor.receiver(0, on_message: fn(n: Int, msg: String) -> actor.Next(Int, Nil) {
      let assert Ok(Nil) = channel.try_send(tx, msg)
      let _ = channel.receive(blocked)
      panic as "cancelled handler resumed"
      actor.Continue(n + 1)
    }) |> actor.receiver_mailbox(capacity: 1, max_waiters: 0)
       |> actor.receiver_on_stop(fn(last) {
         assert !task.is_cancelled()
         let assert Ok(Nil) = channel.try_send(done, last)
         Nil
       })
    let assert Ok(box) = actor.start(builder, in: s)
    assert actor.try_send(to: box, message: "first") == Ok(Nil)
    assert channel.receive(rx) == Ok("first")
    assert actor.try_send(to: box, message: "second") == Ok(Nil)
    let third = string.append("th", "ird")
    assert actor.try_send(to: box, message: third) == Error(actor.TrySendMailboxFull("third"))
    assert actor.send(to: box, message: third) == Error(actor.SendWaitersFull("third"))
    assert actor.send_within(box, third, within: 60000) == Error(actor.TimedSendMailboxFull("third"))
    Nil
  })
  assert result == Ok(Nil)
  assert channel.try_receive(stopped) == Ok(None)
  channel.close_sender(gate)
}
''')
        self.compare()
        self.leak_check('')

    def test_receiver_failed_stop(self):
        self.main.write_text('''import flint/actor
import flint/channel
import flint/option.{Some}
import flint/string
import flint/task

fn fail(n: Int, m: Int) -> actor.Next(Int, String) {
  actor.StopError(n + m, string.append("not", " ready"))
}
@native_only pub fn main() -> Nil {
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 1)
  let result = task.scope(fn(s) {
    let assert Ok(box) = actor.receiver(8, on_message: fail)
      |> actor.receiver_on_stop(fn(last) {
        assert channel.try_send(tx, last) == Ok(Nil)
        Nil
      })
      |> actor.start(in: s)
    assert actor.try_send(to: box, message: 5) == Ok(Nil)
    assert channel.receive(rx) == Ok(Some(13))
    string.append("discard", " me")
  })
  assert result == Error(task.TaskFailure(Some(task.TaskChildRuntimeFailed(0)), []))
}
''')
        self.compare()
        self.leak_check('')

    def test_receiver_waiting_sends(self):
        # One blocked handler, one buffered message and exactly one waiter.
        # Whichever sender loses admission releases the handler. No sleeps.
        self.main.write_text('''import flint/actor as a
import flint/channel
import flint/string
import flint/task

fn put(box: a.Mailbox(String), msg: String, gate: channel.Sender(Nil)) -> String {
  case a.send(to: box, message: msg) {
    Ok(Nil) -> msg
    Error(a.SendWaitersFull(back)) -> {
      assert back == msg
      assert channel.try_send(gate, Nil) == Ok(Nil)
      ""
    }
    _ -> panic as "unexpected rejection"
  }
}

@native_only pub fn main() -> Nil {
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 3)
  let assert Ok(#(gate, blocked)) = channel.bounded(capacity: 1)
  let assert Ok(box) = task.scope(fn(s) {
    let builder = a.receiver(0, on_message: fn(n: Int, msg: String) -> a.Next(Int, Nil) {
      assert channel.try_send(tx, msg) == Ok(Nil)
      case n {
        0 -> { let assert Ok(Nil) = channel.receive(blocked) a.Continue(1) }
        _ -> a.Continue(n + 1)
      }
    }) |> a.receiver_mailbox(capacity: 1, max_waiters: 1)
    let assert Ok(box) = a.start(builder, in: s)
    assert a.send_within(box, "first", within: 0) == Ok(Nil)
    assert channel.receive(rx) == Ok("first")
    assert a.send(box, "second") == Ok(Nil)
    let value = string.append("th", "ird")
    assert a.send_within(box, value, within: -7) == Error(a.TimedSendInvalidTimeout(value, -7))
    assert a.send_within(box, value, within: 0) == Error(a.TimedSendMailboxFull(value))
    assert a.send_within(box, value, within: 5) == Error(a.TimedSendTimeout(value))
    let expired = task.with_timeout(fn() {
      let _ = a.send_within(box, string.append(value, "!"), within: 60000)
      panic as "outer deadline resumed the sender"
      Nil
    }, within: 10)
    assert expired == Ok(task.TimedOut)
    let assert Ok(results) = task.all { put(box, value, gate), put(box, "fourth", gate) }
    assert channel.receive(rx) == Ok("second")
    let assert Ok(delivered) = channel.receive(rx)
    assert results == #("third", "") && delivered == "third" || results == #("", "fourth") && delivered == "fourth"
    box
  })
  assert a.send(box, "late") == Error(a.SendStopped("late"))
  assert a.send_within(box, "late", within: 1) == Error(a.TimedSendStopped("late"))
}
''')
        self.compare()
        self.leak_check('')

    def test_receiver_self_send(self):
        self.main.write_text('''import flint/actor as a
import flint/channel
import flint/task

@native_only pub fn main() -> Nil {
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 1)
  let assert Ok(#(done, wait)) = channel.bounded(capacity: 1)
  let assert Ok(Nil) = task.scope(fn(s) {
    let builder = a.receiver(0, on_message: fn(n: Int, m: Int) -> a.Next(Int, Nil) {
      let assert Ok(me) = channel.receive(rx)
      let alias = me
      assert a.send(me, 1) == Ok(Nil)
      assert a.send(alias, 2) == Error(a.SendSelfDeadlock(2))
      assert a.send_within(me, 3, within: 60000) == Error(a.TimedSendSelfDeadlock(3))
      assert channel.try_send(done, Nil) == Ok(Nil)
      a.Stop(n + m)
    }) |> a.receiver_mailbox(capacity: 1, max_waiters: 1)
    let assert Ok(box) = a.start(builder, in: s)
    let assert Ok(Nil) = channel.try_send(tx, box)
    assert a.send(box, 0) == Ok(Nil)
    let assert Ok(Nil) = channel.receive(wait)
    Nil
  })
  Nil
}
''')
        self.compare()

    def test_server_counter(self):
        self.main.write_text('''import flint/actor as a
import flint/channel
import flint/option.{Some}
import flint/task

fn add(n: Int, m: Int) -> a.Next(Int, Nil) { a.Continue(n + m) }
fn read(n: Int, finish: Bool) -> a.CallNext(Int, Int, Nil) {
  case finish { True -> a.ReplyAndStop(n, n) False -> a.Reply(n, n) }
}
@no_suspend fn post(addr: a.Address(Int, Bool, Int)) -> a.Ticket(Int) {
  let assert Ok(ticket) = a.submit(to: addr, request: False)
  ticket
}
@native_only pub fn main() -> Nil {
  let assert Ok(#(done, stopped)) = channel.bounded(capacity: 1)
  let assert Ok(Nil) = task.scope(fn(s) {
    let assert Ok(addr) = a.server(0, on_message: add, on_call: read)
      |> a.server_mailbox(capacity: 2, max_waiters: 4)
      |> a.server_on_stop(fn(last) { assert channel.try_send(done, last) == Ok(Nil) Nil })
      |> a.start_server(in: s)
    let box = a.mailbox_of(addr)
    assert a.call(addr, False, within: -1) == Error(a.CallInvalidTimeout(-1))
    let assert Ok(#(Ok(Nil), Ok(Nil))) = task.all { a.send(box, 5), a.send(box, 7) }
    assert a.call(to: addr, request: False, within: 5000) == Ok(12)
    let ticket = post(addr)
    assert a.send(box, 3) == Ok(Nil)
    assert a.call(addr, False, within: 5000) == Ok(15)
    assert a.try_take(ticket) == Ok(12)
    assert a.try_take(ticket) == Error(a.TicketAlreadyTaken)
    assert a.await_ticket(ticket, within: 0) == Error(channel.ReplyAlreadyAwaited)
    assert a.try_call(addr, True, within: 5000) == Ok(15)
    assert a.try_send(box, 99) == Error(a.TrySendStopped(99))
    assert a.call(addr, False, within: 5000) == Error(a.CallStopped)
    let assert Error(a.SubmitStopped(True)) = a.submit(addr, True)
    Nil
  })
  assert channel.try_receive(stopped) == Ok(Some(15))
}
''')
        self.compare()
        self.leak_check('')

    def test_server_self_call_and_failed_stop(self):
        self.main.write_text('''import flint/actor as a
import flint/channel
import flint/option.{Some}
import flint/string
import flint/task

fn ignore(n: Int, _: Nil) -> a.Next(Int, String) { a.Continue(n) }
@native_only pub fn main() -> Nil {
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 1)
  let assert Ok(#(done, stopped)) = channel.bounded(capacity: 1)
  let result = task.scope(fn(s) {
    let builder = a.server(8, on_message: ignore, on_call: fn(n: Int, m: Int) -> a.CallNext(Int, String, String) {
      let assert Ok(me) = channel.receive(rx)
      assert a.call(me, 1, within: 60000) == Error(a.CallSelfDeadlock)
      assert a.try_call(me, 2, within: 60000) == Error(a.CallSelfDeadlock)
      a.FailAndStop(n + m, string.append("not", " ready"))
    }) |> a.server_on_stop(fn(last) { assert channel.try_send(done, last) == Ok(Nil) Nil })
    let assert Ok(addr) = a.start_server(builder, in: s)
    let assert Ok(Nil) = channel.try_send(tx, addr)
    assert a.call(addr, 5, within: 5000) == Error(a.CallStopped)
    Nil
  })
  assert result == Error(task.TaskFailure(Some(task.TaskChildRuntimeFailed(0)), []))
  assert channel.try_receive(stopped) == Ok(Some(13))
}
''')
        self.compare()
        self.leak_check('')

    def test_server_tickets_and_deadlines(self):
        # Hold the first call open. A timed-out or cancelled claim must
        # not retract an admitted request. Refused requests must never run.
        self.main.write_text('''import flint/actor as a
import flint/channel
import flint/string
import flint/task

fn ignore(state: String, m: Nil) -> a.Next(String, Nil) { a.Continue(state) }
@native_only pub fn main() -> Nil {
  let assert Ok(#(gate, blocked)) = channel.bounded(capacity: 1)
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 1)
  let result = task.scope(fn(s) {
    let builder = a.server("", on_message: ignore, on_call: fn(state: String, req: String) -> a.CallNext(String, String, Nil) {
      case req {
        "a" -> {
          assert channel.try_send(tx, Nil) == Ok(Nil)
          let assert Ok(Nil) = channel.receive(blocked)
          a.Reply(req, req)
        }
        _ -> {
          let next = string.append(state, req)
          a.Reply(next, next)
        }
      }
    }) |> a.server_mailbox(capacity: 4, max_waiters: 1)
    let assert Ok(server) = a.start_server(builder, in: s)
    let assert Ok(first) = a.submit(server, "a")
    assert channel.receive(rx) == Ok(Nil)
    assert a.try_take(first) == Error(a.TicketPending)
    let assert Ok(cancelled) = a.submit(server, "b")
    a.cancel_ticket(cancelled)
    assert a.try_take(cancelled) == Error(a.TicketCancelled)
    let assert Ok(expired) = a.submit(server, "c")
    assert a.await_ticket(expired, within: 0) == Error(channel.ReplyTimedOut)
    assert a.try_take(expired) == Error(a.TicketCancelled)
    assert a.try_call(server, "d", within: 5) == Error(a.CallTimeout)
    let assert Ok(last) = a.submit(server, "e")
    let extra = string.append("re", "fused")
    let assert Error(a.SubmitMailboxFull(back)) = a.submit(server, extra)
    assert back == extra
    assert a.try_call(server, extra, within: 60000) == Error(a.CallMailboxFull)
    assert a.call(server, extra, within: 5) == Error(a.CallTimeout)
    let outer = task.with_timeout(fn() {
      let _ = a.call(server, extra, within: 60000)
      panic as "cancelled admission returned"
      Nil
    }, within: 10)
    assert outer == Ok(task.TimedOut)
    assert channel.try_send(gate, Nil) == Ok(Nil)
    assert a.await_ticket(first, within: 5000) == Ok("a")
    assert a.await_ticket(last, within: 5000) == Ok("abcde")
    a.call(server, "f", within: 5000)
  })
  assert result == Ok(Ok("abcdef"))
}
''')
        self.compare()
        self.leak_check('')

    def test_server_scope_shutdown(self):
        self.main.write_text('''import flint/actor as a
import flint/channel
import flint/task
fn ignore(n: Int, msg: Nil) -> a.Next(Int, Nil) { a.Continue(n) }
@native_only pub fn main() -> Nil {
  let assert Ok(#(gate, blocked)) = channel.bounded(capacity: 1)
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 1)
  let assert Ok(#(active, unread)) = task.scope(fn(s) {
    let builder = a.server(0, on_message: ignore, on_call: fn(n: Int, req: Int) -> a.CallNext(Int, Int, Nil) {
      assert req == 1
      assert channel.try_send(tx, Nil) == Ok(Nil)
      let _ = channel.receive(blocked)
      panic as "cancelled request resumed"
      a.Reply(n, req)
    })
    let assert Ok(server) = a.start_server(builder, in: s)
    let assert Ok(first) = a.submit(server, 1)
    assert channel.receive(rx) == Ok(Nil)
    let assert Ok(second) = a.submit(server, 2)
    #(first, second)
  })
  assert a.try_take(unread) == Error(a.TicketAbandoned)
  assert a.try_take(unread) == Error(a.TicketAlreadyTaken)
  assert a.await_ticket(active, within: 0) == Error(channel.ReplyAbandoned)
  channel.close_sender(gate)
}
''')
        self.compare()
        self.leak_check('')

    def test_server_contracts(self):
        for statement, reason in [
            ('let _ = task.scope(fn(t) { a.start_server(builder, in: s) })', 'capture|scope'),
            ('let start = a.start_server let _ = start(builder, s)', 'direct|scope'),
            ('let _ = a.server_on_stop(builder, fn(_) { let _ = a.try_call(addr, 0, within: 0) Nil })', 'suspend'),
            ('let _ = a.server(1, on_message: add, on_call: fn(n: Int, r: Int) -> a.CallNext(Int, Int, Nil) { let _ = select.wait(sel) a.Reply(n, r) })', 'shareable|capture'),
            ('let _ = a.start_server(a.server(1, on_message: add, on_call: bad_reply), in: s)', 'shareable|transfer'),
        ]:
            with self.subTest(statement=statement):
                self.main.write_text('''import flint/actor as a
import flint/select
import flint/task
fn add(n: Int, msg: Int) -> a.Next(Int, Nil) { a.Continue(n + msg) }
fn read(n: Int, req: Int) -> a.CallNext(Int, Int, Nil) { a.Reply(n, req) }
fn bad_reply(n: Int, req: Int) -> a.CallNext(Int, fn(Int) -> Int, Nil) { a.Reply(n, fn(i) { i }) }
@native_only pub fn main() -> Nil {
  let _ = task.scope(fn(s) {
    let builder = a.server(0, on_message: add, on_call: read)
    let assert Ok(addr) = a.start_server(builder, in: s)
    let sel = select.new() |> select.select(select.after(1))
    ''' + statement + '''
    Nil
  })
  Nil
}
''')
                self.compare(reject=reason)

    def test_native_owner(self):
        with (self.project / 'flint.toml').open('a') as manifest:
            manifest.write('[c.probe]\nheaders = ["probe.h"]\ninclude_dirs = ["src"]\nsources = ["src/probe.c"]\n')
        shutil.copyfile(Path(__file__).resolve().parents[1] / 'src/reactor.h', self.main.parent / 'reactor.h')
        (self.main.parent / 'probe.h').write_text('''#include <stdint.h>
int64_t open_loop(void);
_Bool wait_wake(void);
void close_loop(void);
int64_t callback(void);
int64_t context(void);
int interrupts(void);
''')
        (self.main.parent / 'probe.c').write_text('''#include "probe.h"
#include "reactor.h"
#include <stdatomic.h>

static FlLoop *loop;
static atomic_int calls;

int64_t open_loop(void) {
    loop = fl_loop_new(1);
    return loop ? (int64_t)fl_loop_wake_fd(loop) : -1;
}
_Bool wait_wake(void) {
    FlEvent event;
    return !fl_loop_wait(loop, &event) && event.events == FL_WAKE;
}
void close_loop(void) { fl_loop_free(loop); }

// The callback only opens the gate. Its context outlives both scopes.
static void interrupt(void *ctx) { atomic_fetch_add((atomic_int *)ctx, 1); }
int64_t callback(void) { return (int64_t)(intptr_t)interrupt; }
int64_t context(void) { return (int64_t)(intptr_t)&calls; }
int interrupts(void) { return atomic_load(&calls); }
''')
        self.main.write_text('''import c/probe
import flint/actor as a
import flint/channel
import flint/io
import flint/int
import flint/option.{None, Some}
import flint/task

// Hold polls request cancellation. Only the shutdown callback opens Gate.
type Req { Double(Int) Hold Gate Fail Last(Int) }

@native_only @no_suspend
fn hold(cancel: a.RequestCancel) -> Nil {
  case a.is_request_cancelled(cancel) { True -> Nil False -> hold(cancel) }
}

@native_only @no_suspend
fn wait_interrupt() -> Nil {
  case unsafe { probe.interrupts() } { 0 -> wait_interrupt() _ -> Nil }
}

@native_only @no_suspend
fn serve(entered: channel.Sender(Int), req: Req, cancel: a.RequestCancel) -> a.DispatchOutcome(String, String) {
  case req {
    Double(n) -> a.DispatchCompleted(int.to_string(n * 2))
    Fail -> a.DispatchFailed("fail")
    Last(n) -> a.DispatchCompletedAndStop(int.to_string(n * 2))
    Gate -> {
      let assert Ok(Nil) = channel.try_send(entered, 1)
      wait_interrupt()
      assert a.is_request_cancelled(cancel)
      a.DispatchCompleted("observed")
    }
    Hold -> {
      let _ = channel.try_send(entered, 1)
      hold(cancel)
      a.DispatchCompleted("observed")
    }
  }
}

@native_only @no_suspend
fn setup(entered: channel.Sender(Int), loop: a.NativeLoop(Req, String, String)) -> a.NativeExit(String) {
  use interrupt <- a.with_interrupt(unsafe { probe.callback() }, unsafe { probe.context() })
  a.dispatch_loop_with_interrupt(loop, interrupt, fn(req, cancel) { serve(entered, req, cancel) })
  // A second entry on the same loop does nothing.
  a.dispatch_loop(loop, fn(req, cancel) { serve(entered, req, cancel) })
  a.NativeExitedOk
}

@native_only @no_suspend
fn next(owner: a.NativeOwner(Req, String, String)) -> a.Completion(String, String) {
  case a.take_completed(from: owner) {
    Ok(done) -> done
    Error(channel.TryReceiveEmpty) -> next(owner)
    Error(channel.TryReceiveClosed) -> panic as "closed"
  }
}

fn show(c: a.Completion(String, String)) -> String {
  let a.Completion(_, outcome) = c
  case outcome {
    a.DispatchCompleted(text) -> text
    a.DispatchInterrupted -> "interrupted"
    a.DispatchFailed(e) -> "failed " <> e
    a.DispatchCompletedAndStop(text) -> "last " <> text
    a.DispatchFailedAndStop(e) -> "quit " <> e
  }
}

// Fails every request and ends the owner, then reports a late failure.
@native_only @no_suspend
fn quitting(_: Int, loop: a.NativeLoop(Int, Int, String)) -> a.NativeExit(String) {
  a.dispatch_loop(loop, fn(_, _) { a.DispatchFailedAndStop("bye") })
  a.NativeSetupFailed("closed")
}

@native_only @no_suspend
fn next_int(owner: a.NativeOwner(Int, Int, String)) -> a.DispatchOutcome(Int, String) {
  case a.take_completed(from: owner) {
    Ok(a.Completion(_, outcome)) -> outcome
    Error(_) -> next_int(owner)
  }
}

@native_only @no_suspend
fn early(kind: Int, loop: a.NativeLoop(Int, Int, String)) -> a.NativeExit(String) {
  case kind {
    0 -> a.NativeSetupFailed("no db")
    1 -> a.NativeExitedOk
    _ -> {
      a.dispatch_loop(loop, fn(n, _) { a.DispatchCompleted(n) })
      a.NativeTeardownFailed(task.TeardownReport(99, "db", "close", "sqlite", 5), [task.TeardownReport(99, "db", "close", "sqlite", 5)], None)
    }
  }
}

@native_only pub fn main() -> Nil {
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 4)
  let fd = unsafe { probe.open_loop() }
  assert fd != -1
  let result = a.with_wake(fd, fn(w) { task.scope(fn(s) {
    let assert Error(a.InvalidMailboxConfig(0, 0)) = a.start_native(tx, capacity: 0, setup: setup, in: s)
    let assert Ok(owner) = a.start_native_with_wake(tx, capacity: 2, wake: w, setup: setup, in: s)
    let assert Ok(first) = a.try_submit_native(to: owner, request: Double(21))
    assert unsafe { probe.wait_wake() }
    let assert Ok(done) = a.take_completed(from: owner)
    let a.Completion(id, _) = done
    assert id == first
    io.println(show(done))
    let assert Ok(held) = a.try_submit_native(to: owner, request: Hold)
    let assert Ok(1) = channel.receive(rx)
    let assert Ok(queued) = a.try_submit_native(to: owner, request: Double(1))
    assert a.try_submit_native(to: owner, request: Fail) == Error(a.NativeQueueFull(Fail))
    a.cancel_native_request(on: owner, id: first)
    a.cancel_native_request(on: owner, id: queued)
    a.cancel_native_request(on: owner, id: held)
    let c1 = next(owner)
    let c2 = next(owner)
    let a.Completion(id1, _) = c1
    let a.Completion(id2, _) = c2
    assert id1 == held
    assert id2 == queued
    io.println(show(c1) <> " " <> show(c2))
    let assert Ok(_) = a.try_submit_native(to: owner, request: Fail)
    io.println(show(next(owner)))
    // Shutdown cancels the active handler and drops the queued request.
    let assert Ok(_) = a.try_submit_native(to: owner, request: Gate)
    let assert Ok(1) = channel.receive(rx)
    let assert Ok(_) = a.try_submit_native(to: owner, request: Double(3))
    assert unsafe { probe.interrupts() } == 0
    owner
  }) })
  // Even the final completion may wake the loop, so close only after join.
  unsafe { probe.close_loop() }
  assert unsafe { probe.interrupts() } == 1
  let assert Ok(owner) = result
  assert a.try_submit_native(to: owner, request: Fail) == Error(a.NativeOwnerStopped(Fail))
  // The handler active at shutdown still answered; the queued Double(3)
  // was dropped unanswered.
  let assert Ok(a.Completion(_, a.DispatchCompleted("observed"))) = a.take_completed(from: owner)
  assert a.take_completed(from: owner) == Error(channel.TryReceiveClosed)
  let early = task.scope(fn(s) {
    let assert Error(a.InitFailed("no db")) = a.start_native(0, capacity: 1, setup: early, in: s)
    let assert Error(a.SetupDidNotDispatch) = a.start_native(1, capacity: 1, setup: early, in: s)
    let assert Ok(_) = a.start_native(2, capacity: 1, setup: early, in: s)
    Nil
  })
  // A handler ends its owner while the scope body is still running.
  let stopped = task.scope(fn(s) {
    let assert Ok(owner) = a.start_native(tx, capacity: 2, setup: setup, in: s)
    let assert Ok(_) = a.try_submit_native(to: owner, request: Last(5))
    let last = show(next(owner))
    let assert Error(a.NativeOwnerStopped(Fail)) = a.try_submit_native(to: owner, request: Fail)
    let assert Error(channel.TryReceiveClosed) = a.take_completed(from: owner)
    last
  })
  let assert Ok(last) = stopped
  assert unsafe { probe.interrupts() } == 1
  io.println(last)
  let quit = task.scope(fn(s) {
    let assert Ok(owner) = a.start_native(0, capacity: 2, setup: quitting, in: s)
    let assert Ok(_) = a.try_submit_native(to: owner, request: 1)
    // A request behind the last one is either refused or never answered.
    let _ = a.try_submit_native(to: owner, request: 2)
    let assert a.DispatchFailedAndStop(reason) = next_int(owner)
    let assert Error(channel.TryReceiveClosed) = a.take_completed(from: owner)
    reason
  })
  let assert Error(_) = quit
  io.println("quit bye")
  case early {
    Error(task.TaskFailure(None, [task.TeardownReport(i, r, op, d, code), task.TeardownReport(j, _, _, _, _)])) ->
      io.println("teardown " <> int.to_string(i) <> " " <> int.to_string(j) <> " " <> r <> "." <> op <> " " <> d <> " " <> int.to_string(code))
    _ -> io.println("unexpected")
  }
}
''')
        self.compare('42\nobserved interrupted\nfailed fail\nlast 10\nquit bye\nteardown 2 2 db.close sqlite 5\n')

    def test_native_owner_contracts(self):
        for extra, statement, reason in [
            ('', 'let launch = a.start_native let _ = launch(1, 1, setup, s)', 'direct|scope'),
            ('', 'let other = s let _ = a.start_native(1, capacity: 1, setup: setup, in: other)', 'escape|alias|right|scope'),
            ('', 'let _ = task.scope(fn(inner) { a.start_native(1, capacity: 1, setup: setup, in: s) })', 'capture|scope'),
            ('', 'let _ = a.with_wake(3, fn(w) { a.start_native_with_wake(1, capacity: 1, wake: w, setup: setup, in: s) })', 'capture|scope'),
            ('', 'let _ = a.start_native(1, capacity: 1, setup: fn(n, loop) { let _ = sel a.dispatch_loop(loop, fn(x, _) { a.DispatchCompleted(x + n) }) a.NativeExitedOk }, in: s)', 'shareable|capture'),
            ('@native_only fn sus(n: Int, loop: a.NativeLoop(Int, Int, Nil)) -> a.NativeExit(Nil) { task.yield() a.NativeExitedOk }', 'let _ = a.start_native(1, capacity: 1, setup: sus, in: s)', 'suspend'),
            ('@native_only @no_suspend fn hsus(n: Int, loop: a.NativeLoop(Int, Int, Nil)) -> a.NativeExit(Nil) { a.dispatch_loop(loop, fn(x, _) { task.yield() a.DispatchCompleted(x) }) a.NativeExitedOk }', 'let _ = a.start_native(1, capacity: 1, setup: hsus, in: s)', 'suspend'),
            ('', 'let _ = a.start_native(sel, capacity: 1, setup: fn(_, loop) { a.dispatch_loop(loop, fn(x, _) { a.DispatchCompleted(x) }) a.NativeExitedOk }, in: s)', 'shareable|transfer'),
            ('@native_only @no_suspend fn fsetup(n: Int, loop: a.NativeLoop(fn(Int) -> Int, Int, Nil)) -> a.NativeExit(Nil) { a.NativeExitedOk }', 'let _ = a.start_native(1, capacity: 1, setup: fsetup, in: s)', 'shareable|transfer'),
            ('fn leak(loop: a.NativeLoop(Int, Int, Nil)) -> a.NativeLoop(Int, Int, Nil) { loop }', '', 'escape'),
            ('@native_only @no_suspend fn send_loop(tx: channel.Sender(a.NativeLoop(Int, Int, Nil)), loop: a.NativeLoop(Int, Int, Nil)) -> a.NativeExit(Nil) { let _ = channel.try_send(tx, loop) a.NativeExitedOk }', 'let assert Ok(#(tx, _)) = channel.bounded(capacity: 1) let _ = a.start_native(tx, capacity: 1, setup: send_loop, in: s)', 'escape|shareable'),
            ('@native_only @no_suspend fn keep(x: Int, c: a.RequestCancel) -> a.DispatchOutcome(a.RequestCancel, Nil) { a.DispatchCompleted(c) }', '', 'escape'),
            ('@native_only fn later(c: a.RequestCancel) -> @native_only fn() -> Bool { fn() { a.is_request_cancelled(c) } }', '', 'escape'),
            ('', 'let _ = a.with_wake(3, fn(w) { w })', 'escape'),
            ('', 'let _ = a.with_wake(3, fn(w) { task.scope(fn(inner) { a.start_native_with_wake(1, capacity: 1, wake: w, setup: fn(n, loop) { let _ = w a.NativeExitedOk }, in: inner) }) })', 'shareable|capture|escape'),
            ('', 'let _ = a.with_wake(3, fn(w) { task.scope(fn(inner) { a.start_native(w, capacity: 1, setup: fn(_, loop) { a.NativeExitedOk }, in: inner) }) })', 'escape|shareable'),
            ('', 'let _ = a.with_wake(3, fn(w) { task.scope(fn(inner) { let h = task.start(inner, fn() { let _ = w 1 }) task.await(h) }) })', 'shareable|capture'),
            ('@native_only @no_suspend fn irq() -> a.NativeInterrupt { a.with_interrupt(0, 0, fn(i) { i }) }', '', 'escape'),
        ]:
            with self.subTest(statement=extra or statement):
                self.main.write_text('''import flint/actor as a
import flint/channel
import flint/select
import flint/task
@native_only @no_suspend
fn setup(n: Int, loop: a.NativeLoop(Int, Int, Nil)) -> a.NativeExit(Nil) {
  a.dispatch_loop(loop, fn(x, _) { a.DispatchCompleted(x + n) })
  a.NativeExitedOk
}
''' + extra + '''
@native_only pub fn main() -> Nil {
  let _ = task.scope(fn(s) {
    let sel = select.new() |> select.select(select.after(1))
    ''' + statement + '''
    Nil
  })
  Nil
}
''')
                self.compare(reject=reason)

    def test_receiver_contracts(self):
        for statement, reason in [
            ('let launch = a.start let _ = launch(builder, s)', 'direct|right|scope'),
            ('let other = s let _ = a.start(builder, in: other)', 'escape|alias|right|scope'),
            ('let _ = task.scope(fn(inner) { a.start(builder, in: s) })', 'capture|scope'),
            ('let _ = a.receiver_on_stop(builder, fn(_) { task.yield() })', 'suspend'),
            ('let assert Ok(box) = a.start(builder, in: s) let _ = a.receiver_on_stop(builder, fn(_) { let _ = a.send(box, 1) Nil })', 'suspend'),
            ('let assert Ok(box) = a.start(builder, in: s) let _ = a.receiver_on_stop(builder, fn(_) { let _ = a.send_within(box, 1, within: 0) Nil })', 'suspend'),
            ('let _ = a.receiver_on_stop(builder, fn(_) { let _ = sel Nil })', 'shareable|capture'),
            ('let _ = a.receiver(1, on_message: fn(n: Int, m: Int) -> a.Next(Int, Nil) { let _ = select.wait(sel) a.Stop(n) })', 'shareable|capture'),
            ('let _ = a.start(a.receiver(sel, on_message: keep), in: s)', 'shareable|transfer'),
        ]:
            with self.subTest(statement=statement):
                self.main.write_text('''import flint/actor as a
import flint/select
import flint/task
fn keep(state: t, msg: Int) -> a.Next(t, Nil) { a.Continue(state) }
@native_only pub fn main() -> Nil {
  let _ = task.scope(fn(s) {
    let builder = a.receiver(1, on_message: keep)
    let sel = select.new() |> select.select(select.after(1))
    ''' + statement + '''
    Nil
  })
  Nil
}
''')
                self.compare(reject=reason)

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

    def test_failure_payloads_across_workers(self):
        self.main.write_text('''import flint/io
import flint/option.{None, Some}
import flint/string
import flint/task

fn failures(name: String) -> #(task.TryTaskFailure(String), task.RaceOkFailure(String)) {
  let report = task.TeardownReport(3, name, "close", "sqlite", 5)
  let cause = task.TaskSupervisorEscalated(name)
  #(task.TryRuntimeFailed(task.TaskFailure(Some(cause), [report])),
    task.AllBranchesFailed([name, "second"], [report]))
}
@native_only pub fn main() -> Nil {
  let name = string.append("db", "-owner")
  let reports = [task.TeardownReport(7, name, "finish", "driver", 23)]
  let cleanup = task.TaskFailure(None, reports)
  case task.all {
    failures(name), task.TryChildFailed(name, reports), task.RaceRuntimeFailure(cleanup),
    task.TaskChildRuntimeFailed(9), task.TaskLaunchFailed,
  } {
    Ok(#(#(task.TryRuntimeFailed(task.TaskFailure(Some(task.TaskSupervisorEscalated(a)), [task.TeardownReport(3, b, "close", "sqlite", 5)])),
          task.AllBranchesFailed([c, "second"], [task.TeardownReport(3, d, "close", "sqlite", 5)])),
        task.TryChildFailed(e, [task.TeardownReport(7, f, "finish", "driver", 23)]),
        task.RaceRuntimeFailure(task.TaskFailure(None, [task.TeardownReport(7, g, "finish", "driver", 23)])),
        task.TaskChildRuntimeFailed(9), task.TaskLaunchFailed)) -> {
      assert [a, b, c, d, e, f, g] == [name, name, name, name, name, name, name]
      io.println(name)
    }
    _ -> panic as "wrong task failure payload"
  }
}
''')
        self.compare('db-owner\n')
        self.leak_check('db-owner\n')

    def test_native_teardown(self):
        # Use the runtime binding hook, rather than constructing reports in Flint.
        with (self.project / 'flint.toml').open('a') as manifest:
            manifest.write('[c.api]\nheaders = ["api.h"]\ninclude_dirs = ["src"]\nsources = ["src/api.c"]\n')
        for header in ('rt.h', 'task_failure.h'):
            (self.main.parent / header).write_bytes((Path(__file__).resolve().parents[1] / 'src' / header).read_bytes())
        (self.main.parent / 'api.h').write_text('int cleanup(int code);\n')
        (self.main.parent / 'api.c').write_text('''#include "rt.h"
#include "task_failure.h"
int cleanup(int code) {
    FlTaskOccurrence occurrence = {0};
    char name[] = "db";
    fl_task_report_teardown(&occurrence, name, "close", "driver", code);
    name[0] = 'x';
    fl_task_report_teardown(&occurrence, name, "finalize", "driver", code);
    return code;
}
''')
        self.main.write_text('''import c/api
import flint/channel
import flint/option.{None}
import flint/task

@native_only @no_suspend fn cleanup(n: Int) -> Int { unsafe { api.cleanup(n) } }
@no_suspend fn wait_cancel() -> Nil {
  case task.is_cancelled() { True -> Nil False -> wait_cancel() }
}
@no_suspend fn wait_release(rx: channel.Receiver(Nil)) -> Nil {
  case channel.try_receive(rx) { Error(channel.TryReceiveEmpty) -> wait_release(rx) _ -> Nil }
}
@native_only pub fn main() -> Nil {
  let a = task.TeardownReport(0, "db", "close", "driver", 11)
  let b = task.TeardownReport(0, "db", "close", "driver", 7)
  let result = task.blocking(fn() { cleanup(11) + cleanup(7) })
  assert result == Error(task.TaskFailure(None, [a, b]))
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 1)
  let assert Ok(#(release, gate)) = channel.bounded(capacity: 1)
  let expired = task.with_timeout(fn() {
    task.scope(fn(s) {
      let child = task.start(s, fn() {
        task.blocking(fn() {
          let assert Ok(Nil) = channel.try_send(tx, Nil)
          wait_release(gate)
          cleanup(11)
        })
      })
      task.discard(child)
      let assert Ok(Nil) = channel.receive(rx)
      wait_cancel()
      let assert Ok(Nil) = channel.try_send(release, Nil)
    })
  }, within: 100)
  assert expired == Error(task.TaskFailure(None, [a]))
}
''')
        self.compare()
        self.leak_check('')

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
        self.leak_check('20\n0\n')

    def test_cancel_managed_map_after_entry(self):
        # The winner cannot finish until the String -> String callback owns
        # its first input. The second input is still owned by the batch.
        self.main.write_text('''import flint/channel
import flint/string
import flint/task

fn hold(value: String) -> String {
  task.yield()
  hold(value)
}

@native_only pub fn main() -> Nil {
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 0)
  let capture = string.append("held", "!")
  let result = task.race(fn() {
    let _ = task.scope(fn(s) {
      let child = task.start(s, fn() {
        let items = [string.append(capture, "a"), string.append(capture, "b")]
        let _ = task.map_limit(items, fn(item) {
          let assert Ok(Nil) = channel.send(tx, Nil)
          let prefix = hold(capture)
          string.append(prefix, item)
        }, concurrency: 1)
        panic as "map resumed"
      })
      task.await(child)
    })
    panic as "scope resumed"
  }, fn() {
    let assert Ok(Nil) = channel.receive(rx)
    42
  })
  assert result == Ok(42)
}
''')
        self.compare()
        self.leak_check('')

    def leak_check(self, expected):
        # Preloading LeakSanitizer checks that every abnormal exit released
        # what it held, on the release build compare() left behind. Skip
        # where the compiler has no runtime for it.
        if not sys.platform.startswith('linux') or not shutil.which('gcc'):
            return
        lsan = subprocess.run(['gcc', '-print-file-name=libasan.so'], capture_output=True, text=True).stdout.strip()
        if not os.path.isabs(lsan):
            return
        for workers in ('1', '4'):
            p = subprocess.run([self.project / 'build/probe'], cwd=self.project, capture_output=True, text=True, timeout=60,
                               env=dict(os.environ, FLINT_WORKERS=workers, LD_PRELOAD=lsan, ASAN_OPTIONS='detect_leaks=1'))
            self.assertEqual((p.returncode, p.stdout, p.stderr), (0, expected, ''))

    def test_race(self):
        # DESIGN §17: the first value wins and the loser is cancelled and
        # joined, releasing what it held. With one worker the loser's yield
        # runs the other branch. race_ok skips an Error.
        self.main.write_text('''import flint/io
import flint/list
import flint/string
import flint/task

fn forever(n: Int) -> Int {
  task.yield()
  forever(n + 1)
}
fn held() -> String {
  let label = string.append("held", "!")
  let _ = forever(0)
  label
}

@native_only pub fn main() -> Nil {
  case task.race(fn() { forever(0) }, fn() { 3 }) { Ok(v) -> io.println_int(v) Error(_) -> io.println("failed") }
  case task.race(fn() { string.append("a", "b") }, held) { Ok(v) -> io.println(v) Error(_) -> io.println("failed") }
  case task.race_ok(fn() { Error("a") }, fn() { Ok(5) }) { Ok(v) -> io.println_int(v) Error(_) -> io.println("failed") }
  case task.race_ok(fn() { let _ = forever(0) Ok("late") }, fn() { Ok(string.append("o", "k")) }) { Ok(v) -> io.println(v) Error(_) -> io.println("failed") }
  case task.race_ok(fn() { Error(string.append("x", "1")) }, fn() { Error("y") }) {
    Error(task.AllBranchesFailed(errors, [])) -> io.println(string.join(errors, ","))
    _ -> io.println("failed")
  }
  // Races nest inside workers and inside each other.
  let nested = task.map([1, 2], fn(n) {
    case task.race(fn() { forever(n) }, fn() {
      case task.race(fn() { n * 10 }, fn() { forever(0) }) { Ok(v) -> v Error(_) -> -1 }
    }) { Ok(v) -> v Error(_) -> -1 }
  })
  case nested { Ok(vs) -> io.println(string.join(list.map(vs, int_text), ",")) Error(_) -> io.println("failed") }
}
fn int_text(n: Int) -> String { case n { 10 -> "10" 20 -> "20" _ -> "?" } }
''')
        expected = '3\nab\n5\nok\nx1,y\n10,20\n'
        self.compare(expected)
        self.leak_check(expected)

    def test_timeouts(self):
        # DESIGN §17's expiry matrix. The earlier deadline governs, an equal
        # one is inherited, and outer expiry during an inner boundary's
        # cleanup leaves that boundary abnormally instead of letting it
        # report TimedOut or keep its value.
        self.main.write_text('''import flint/io
import flint/option.{Some}
import flint/string
import flint/task

fn forever(n: Int) -> Int {
  task.yield()
  forever(n + 1)
}
// Ignores cancellation for a while, like slow cleanup.
@no_suspend fn burn(n: Int, acc: Int) -> Int {
  case n <= 0 { True -> acc False -> burn(n - 1, { acc * 7 + n } % 1000003) }
}
fn report(r: Result(task.TimeoutOutcome(String), task.RuntimeFailure)) -> String {
  case r { Ok(task.TimedOut) -> "timed out" Ok(task.Completed(s)) -> s Error(_) -> "error" }
}
// slow: ignore cancellation for a while, like slow cleanup; otherwise
// wait for cancellation forever.
fn inner(within: Int, slow: Bool) -> String {
  let body = case slow {
    True -> fn() {
      task.yield()
      burn(100000000, 1)
    }
    False -> fn() { forever(0) }
  }
  case task.with_timeout(body, within: within) {
    Ok(task.TimedOut) -> "inner timed out"
    Ok(task.Completed(_)) -> "inner completed"
    Error(_) -> "inner error"
  }
}

@native_only pub fn main() -> Nil {
  io.println(report(task.with_timeout(fn() { inner(5, False) }, within: 60000)))
  io.println(report(task.with_timeout(fn() { inner(60000, False) }, within: 5)))
  io.println(report(task.with_timeout(fn() { inner(20, False) }, within: 20)))
  io.println(report(task.with_timeout(fn() { inner(1, True) }, within: 30)))
  // Without an outer deadline, a body that returned during cleanup keeps
  // its value.
  io.println(inner(1, True))
  io.println(report(task.with_timeout(fn() { string.append("o", "k") }, within: 60000)))
  let invalid = task.TaskFailure(Some(task.TaskInvalidTimeout(-3)), [])
  case task.with_timeout(fn() { 1 }, within: -3) == Error(invalid) { True -> io.println("invalid") False -> io.println("?") }
  // TimeoutOutcome(Int) crosses a worker boundary.
  case task.map([1, 2], fn(n) { task.with_timeout(fn() { n * 2 }, within: 60000) }) {
    Ok([Ok(task.Completed(2)), Ok(task.Completed(4))]) -> io.println("mapped")
    _ -> io.println("?")
  }
}
''')
        expected = 'inner timed out\ntimed out\ntimed out\ntimed out\ninner completed\nok\ninvalid\nmapped\n'
        self.compare(expected)
        self.leak_check(expected)

    def test_blocking(self):
        # DESIGN §18: blocking work runs to the end on its own pool. A
        # caller cancelled meanwhile releases the value and leaves abnormally.
        self.main.write_text('''import flint/io
import flint/string
import flint/task

@no_suspend fn burn(n: Int, acc: Int) -> Int {
  case n <= 0 { True -> acc False -> burn(n - 1, { acc * 7 + n } % 1000003) }
}

@native_only pub fn main() -> Nil {
  case task.blocking(fn() { io.println("in blocking") string.append("do", "ne") }) { Ok(s) -> io.println(s) Error(_) -> io.println("failed") }
  case task.map([1, 2, 3], fn(n) { case task.blocking(fn() { n * 10 }) { Ok(v) -> v Error(_) -> -1 } }) {
    Ok([10, 20, 30]) -> io.println("mapped")
    _ -> io.println("?")
  }
  let r = task.try_all {
    case task.blocking(fn() {
      let text = string.append("v", "alue")
      let _ = burn(100000000, 1)
      io.println("finished")
      text
    }) {
      Ok(s) -> Ok(string.length(s))
      Error(_) -> Ok(-1)
    },
    {
      let _ = burn(100000, 1)
      Error("stop")
    },
  }
  case r { Error(task.TryChildFailed("stop", [])) -> io.println("stopped") _ -> io.println("?") }
}
''')
        expected = 'in blocking\ndone\nmapped\nfinished\nstopped\n'
        self.compare(expected)
        self.leak_check(expected)

    def test_checked_indirect_returns(self):
        # A blocking callback cannot park. Its caller can still time out
        # before submission or while the callback owns its captures.
        self.main.write_text('''import flint/channel
import flint/string
import flint/task

@no_suspend fn invoke_now(work: @no_suspend fn() -> String) -> String {
  string.append("held!", work())
}
@no_suspend fn wait_cancel() -> Nil {
  case task.is_cancelled() { True -> Nil False -> wait_cancel() }
}
@no_suspend fn wait_release(rx: channel.Receiver(Nil)) -> Nil {
  case channel.try_receive(rx) { Error(channel.TryReceiveEmpty) -> wait_release(rx) _ -> Nil }
}
fn invoke(f: fn(String) -> String, s: String) -> String {
  let extra = string.append("a", "b")
  string.append(f(s), extra)
}
@no_suspend fn plain(s: String) -> String { s }
fn pause(s: String) -> String { task.yield() s }

@native_only pub fn main() -> Nil {
  let text = string.append("cap", "ture")
  assert task.blocking(fn() { invoke_now(fn() { text }) }) == Ok("held!capture")
  assert invoke(plain, text) == "captureab"
  assert invoke(pause, text) == "captureab"
  let assert Ok(#(mark, seen)) = channel.bounded(capacity: 2)
  let before = task.with_timeout(fn() {
    wait_cancel()
    let assert Ok(Nil) = channel.try_send(mark, "refusing")
    let _ = task.blocking(fn() { invoke_now(fn() { panic as text }) })
    panic as "refused callback resumed"
    Nil
  }, within: 100)
  let assert Ok(task.TimedOut) = before
  let assert Ok(#(tx, rx)) = channel.bounded(capacity: 1)
  let assert Ok(#(release, gate)) = channel.bounded(capacity: 1)
  let result = task.with_timeout(fn() {
    task.scope(fn(s) {
      let child = task.start(s, fn() {
        let _ = task.blocking(fn() {
          invoke_now(fn() {
            let assert Ok(Nil) = channel.try_send(tx, Nil)
            wait_release(gate)
            let assert Ok(Nil) = channel.try_send(mark, text)
            string.append(text, "!")
          })
        })
        panic as "cancelled callback resumed"
        Nil
      })
      task.discard(child)
      let assert Ok(Nil) = channel.receive(rx)
      wait_cancel()
      let assert Ok(Nil) = channel.try_send(release, Nil)
      Nil
    })
  }, within: 100)
  let assert Ok(task.TimedOut) = result
  assert channel.try_receive(seen) == Ok("refusing")
  assert channel.try_receive(seen) == Ok(text)
}
''')
        self.compare()
        self.leak_check('')

    def test_blocking_capture_budget(self):
        self.main.write_text('''import flint/io
import flint/option.{Some}
import flint/string
import flint/task

@native_only pub fn main() -> Nil {
  let text = string.append("large captured value", " that must be refused")
  case task.blocking(fn() { io.println(text) }) {
    Error(task.TaskFailure(Some(task.TaskWaitCapacityFull), [])) -> io.println("refused")
    _ -> io.println("unexpected")
  }
  io.println(text)
}
''')
        with patch.dict(os.environ, FLINT_BLOCKING_BYTES='64'):
            self.compare('refused\nlarge captured value that must be refused\n')

    def test_race_rejects_unshareable_data(self):
        for body in ('task.race(fn() { fn(x: Int) { x } }, fn() { fn(x: Int) { x } })',
                     'task.with_timeout(fn() { fn(x: Int) { x } }, within: 5)',
                     'task.blocking(fn() { fn(x: Int) { x } })',
                     'task.map([1], fn(_) { task.Completed(fn(x: Int) { x }) })'):
            with self.subTest(body=body):
                self.main.write_text(f'''import flint/task
@native_only pub fn main() -> Nil {{
  let _ = {body}
  Nil
}}
''')
                self.compare(reject='shareable')
        self.main.write_text('''import flint/task
@native_only pub fn main() -> Nil {
  let _ = task.scope(fn(s) {
    let h = task.start(s, fn() { 1 })
    let _ = task.blocking(fn() { task.await(h) })
    0
  })
  Nil
}
''')
        self.compare(reject="task right")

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
