"""ROADMAP 0.23.0 §4: python3 tests/supervisor.py path/to/flint-or-front."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

PROBE = 'probe.exe' if os.name == 'nt' else 'probe'

# Shared by the programs below: a server child whose state is its
# generation, taken from a token channel when the generation starts.
PRELUDE = '''import flint/actor
import flint/channel
import flint/io
import flint/list
import flint/option.{type Option, None, Some}
import flint/string
import flint/supervisor
import flint/task

pub type Req { Gen Crash Quit }

fn serve(gen: Int, req: Req) -> actor.CallNext(Int, Int, String) {
  case req {
    Gen -> actor.Reply(gen, gen)
    Crash -> actor.FailAndStop(gen, "crash")
    Quit -> actor.ReplyAndStop(gen, gen)
  }
}

fn ignore(gen: Int, _: Nil) -> actor.Next(Int, String) { actor.Continue(gen) }

fn fill(tx: channel.Sender(Int), items: List(Int)) -> Nil {
  list.each(items, fn(n) { let assert Ok(Nil) = channel.try_send(tx, n) Nil })
}

// Wait about a millisecond: nothing answers this reply cell.
fn pause() -> Nil {
  let #(reply, wait) = channel.oneshot()
  let _ = channel.await_reply(wait, within: 1)
  channel.abandon(reply)
}

// Calls between generations return CallRestarting. Retry until the next
// generation answers or the name closes.
fn gen(addr: actor.Address(Nil, Req, Int)) -> Int {
  case actor.call(to: addr, request: Gen, within: 5000) {
    Ok(n) -> n
    Error(actor.CallRestarting) -> {
      pause()
      gen(addr)
    }
    Error(actor.CallStopped) -> -1
    Error(_) -> -2
  }
}

// A named server child that logs "start:label" (if asked) and "stop:label".
fn tracked(log: channel.Sender(String), name: supervisor.Name(Nil, Req, Int), label: String, starts: Bool) -> supervisor.ChildSpec(String) {
  supervisor.named_worker(name, fn(scope) {
    case starts {
      True -> { let assert Ok(Nil) = channel.try_send(log, "start:" <> label) Nil }
      False -> Nil
    }
    actor.server(0, on_message: ignore, on_call: serve)
    |> actor.server_on_stop(fn(_) { let _ = channel.try_send(log, "stop:" <> label) Nil })
    |> supervisor.start_child_server(in: scope)
  })
}

fn drain(rx: channel.Receiver(String), n: Int, acc: List(String)) -> String {
  case n {
    0 -> string.join(list.reverse(acc), " ")
    _ -> case channel.receive(rx) {
      Ok(item) -> drain(rx, n - 1, [item, ..acc])
      Error(_) -> "closed"
    }
  }
}
'''


class Supervisor(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = Path(tmp.name)
        (self.project / 'flint.toml').write_text('name = "probe"\nversion = "0.1.0"\n')
        self.main = self.project / 'src/main.fl'
        self.main.parent.mkdir()

    def compare(self, expected='', *, reject=None, limit=20, refuse_handler=False):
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
                if refuse_handler:
                    # The generated dispatcher never refuses entry. Relink the
                    # same program object with a test-only callback instead.
                    build = self.project / 'build'
                    obj = build / ('program.obj' if os.name == 'nt' else 'program.o')
                    platform = 'win' if os.name == 'nt' else 'posix'
                    flags_cc = (['--target=x86_64-pc-windows-msvc', '-fuse-ld=lld', '-Wl,/STACK:8388608',
                                 '-lbcrypt', '-lshell32', '-lws2_32'] if os.name == 'nt' else ['-pthread', '-lm'])
                    subprocess.run([
                        'clang', '-std=c17', '-O1', '-Isrc', obj, 'tests/supervisor_refusal.c',
                        'src/bytes.c', 'src/string.c', 'src/bit_array.c', 'src/path.c',
                        f'src/fs_{platform}.c', f'src/process_{platform}.c',
                        'compiler/support.c', 'src/runtime.c', 'src/pool.c', 'src/task_map.c',
                        'src/task_scope.c', 'src/native_owner.c', 'src/supervisor.c', 'src/channel.c',
                        'src/batch.c', 'src/reactor.c', 'src/timer_service.c', 'src/task_race.c',
                        'src/blocking_pool.c', *flags_cc, '-o', build / PROBE,
                    ], cwd=Path(__file__).resolve().parents[1], check=True, timeout=120)
                for workers in ('1', '2', '4'):
                    with self.subTest(workers=workers):
                        start = time.monotonic()
                        p = subprocess.run([self.project / 'build' / PROBE], cwd=self.project,
                                           env=dict(os.environ, FLINT_WORKERS=workers),
                                           capture_output=True, text=True, timeout=60)
                        self.assertEqual((p.returncode, p.stdout, p.stderr), (0, expected, ''))
                        self.assertLess(time.monotonic() - start, limit)
        if reject is None:
            self.leak_check(expected)

    def leak_check(self, expected):
        if not sys.platform.startswith('linux') or not shutil.which('gcc'):
            return
        lsan = subprocess.run(['gcc', '-print-file-name=libasan.so'], capture_output=True, text=True).stdout.strip()
        if not os.path.isabs(lsan):
            return
        for workers in ('1', '4'):
            p = subprocess.run([self.project / 'build' / PROBE], cwd=self.project, capture_output=True, text=True, timeout=60,
                               env=dict(os.environ, FLINT_WORKERS=workers, LD_PRELOAD=lsan, ASAN_OPTIONS='detect_leaks=1'))
            self.assertEqual((p.returncode, p.stdout, p.stderr), (0, expected, ''))

    def test_checked_refusal_restarts_transient_after_cleanup(self):
        self.main.write_text(PRELUDE + '''
@native_only pub fn main() -> Nil {
  let assert Ok(#(tokens, supply)) = channel.bounded(capacity: 1)
  fill(tokens, [1])
  let name = supervisor.new_name("worker")
  let result = task.scope(fn(s) {
    let spec = supervisor.named_worker(name, fn(child) {
      // Only cleanup can supply the replacement's token. Starting too
      // early fails immediately rather than waiting for the old child.
      let assert Ok(n) = channel.try_receive(supply)
      actor.server(n, on_message: ignore, on_call: serve)
      |> actor.server_on_stop(fn(last) {
        let next = case last { None -> 2 Some(2) -> 3 _ -> panic as "unexpected state" }
        let assert Ok(Nil) = channel.try_send(tokens, next)
        Nil
      })
      |> supervisor.start_child_server(in: child)
    })
    let assert Ok(Nil) = supervisor.new(supervisor.OneForOne)
      |> supervisor.add(spec |> supervisor.restart(supervisor.Transient))
      |> supervisor.start(in: s)
    let addr = supervisor.address(name)
    assert actor.call(to: addr, request: Gen, within: 5000) == Error(actor.CallStopped)
    assert gen(addr) == 2
  })
  assert result == Ok(Nil)
  assert channel.try_receive(supply) == Ok(3)
}
''')
        self.compare(refuse_handler=True)

    def test_one_for_one_restarts_and_retries_failed_replacements(self):
        # Generation 3 has no token the first time, so the replacement fails
        # and returns its token for the retry. A failed attempt counts
        # against the budget: count 3 allows crash, crash, failure, retry.
        self.main.write_text(PRELUDE + '''
@native_only pub fn main() -> Nil {
  let assert Ok(#(tokens, supply)) = channel.bounded(capacity: 8)
  let assert Ok(#(log, events)) = channel.bounded(capacity: 32)
  fill(tokens, [1, 2])
  let name = supervisor.new_name("worker")
  let result = task.scope(fn(s) {
    let spec = supervisor.named_worker(name, fn(child) {
      case channel.try_receive(supply) {
        Ok(n) -> {
          let assert Ok(Nil) = channel.try_send(log, "start:" <> string.inspect(n))
          actor.server(n, on_message: ignore, on_call: serve)
          |> actor.server_on_stop(fn(last) {
            let assert Some(g) = last
            let assert Ok(Nil) = channel.try_send(log, "stop:" <> string.inspect(g))
            Nil
          })
          |> supervisor.start_child_server(in: child)
        }
        Error(_) -> {
          let assert Ok(Nil) = channel.try_send(log, "fail")
          let assert Ok(Nil) = channel.try_send(tokens, 3)
          Error(actor.InitFailed("no token"))
        }
      }
    })
    let assert Ok(Nil) = supervisor.new(supervisor.OneForOne)
      |> supervisor.max_restarts(count: 3, within_ms: 60000)
      |> supervisor.add(spec)
      |> supervisor.start(in: s)
    let addr = supervisor.address(name)
    io.println_int(gen(addr))
    assert actor.call(to: addr, request: Crash, within: 5000) == Error(actor.CallStopped)
    io.println_int(gen(addr))
    assert actor.call(to: addr, request: Crash, within: 5000) == Error(actor.CallStopped)
    io.println_int(gen(addr))
    io.println(drain(events, 6, []))
    addr
  })
  let assert Ok(addr) = result
  // The supervisor closed the name when its scope ended.
  assert actor.call(to: addr, request: Gen, within: 5000) == Error(actor.CallStopped)
  assert channel.receive(events) == Ok("stop:3")
}
''')
        self.compare('1\n2\n3\nstart:1 stop:1 start:2 stop:2 fail start:3\n')

    def test_intensity_escalates_and_stops_every_child(self):
        self.main.write_text(PRELUDE + '''
@native_only pub fn main() -> Nil {
  let assert Ok(#(log, events)) = channel.bounded(capacity: 32)
  let first = supervisor.new_name("first")
  let second = supervisor.new_name("second")
  let result = task.scope(fn(s) {
    let assert Ok(Nil) = supervisor.new(supervisor.OneForOne)
      |> supervisor.max_restarts(count: 1, within_ms: 60000)
      |> supervisor.label("tree")
      |> supervisor.add(tracked(log, first, "first", False))
      |> supervisor.add(tracked(log, second, "second", False))
      |> supervisor.start(in: s)
    let addr = supervisor.address(second)
    assert actor.call(to: addr, request: Crash, within: 5000) == Error(actor.CallStopped)
    assert gen(addr) == 0
    assert actor.call(to: addr, request: Crash, within: 5000) == Error(actor.CallStopped)
    // The second restart exceeds the budget: stop the rest in reverse order.
    io.println(drain(events, 3, []))
    gen(supervisor.address(first))
  })
  case result {
    Error(task.TaskFailure(Some(task.TaskSupervisorEscalated(label)), [])) -> io.println("escalated " <> label)
    _ -> io.println("unexpected")
  }
}
''')
        self.compare('stop:second stop:second stop:first\nescalated tree\n')

    def test_rest_for_one_stops_later_children_in_reverse_and_drops_temporary(self):
        # A Permanent child's normal exit restarts it and every child added
        # after it, except the Temporary one, which leaves the tree.
        self.main.write_text(PRELUDE + '''
@native_only pub fn main() -> Nil {
  let assert Ok(#(log, events)) = channel.bounded(capacity: 32)
  let names = #(supervisor.new_name("a"), supervisor.new_name("b"), supervisor.new_name("c"), supervisor.new_name("d"))
  let #(a, b, c, d) = names
  let result = task.scope(fn(s) {
    let assert Ok(Nil) = supervisor.new(supervisor.RestForOne)
      |> supervisor.add(tracked(log, a, "a", True))
      |> supervisor.add(tracked(log, b, "b", True) |> supervisor.restart(supervisor.Temporary))
      |> supervisor.add(tracked(log, c, "c", True) |> supervisor.restart(supervisor.Transient))
      |> supervisor.add(tracked(log, d, "d", True))
      |> supervisor.start(in: s)
    io.println(drain(events, 4, []))
    assert actor.call(to: supervisor.address(a), request: Quit, within: 5000) == Ok(0)
    io.println(drain(events, 7, []))
    assert gen(supervisor.address(b)) == -1
    assert gen(supervisor.address(d)) == 0
    assert gen(supervisor.address(a)) == 0
    Nil
  })
  assert result == Ok(Nil)
  io.println(drain(events, 3, []))
}
''')
        self.compare('start:a start:b start:c start:d\n'
                     'stop:a stop:d stop:c stop:b start:a start:c start:d\nstop:d stop:c stop:a\n')

    def test_one_for_all_rolls_back_started_replacements(self):
        # Replacing c fails once after a and b restarted. Exactly those two
        # stop, newest first, before the whole batch restarts.
        self.main.write_text(PRELUDE + '''
@native_only pub fn main() -> Nil {
  let assert Ok(#(log, events)) = channel.bounded(capacity: 32)
  let assert Ok(#(tokens, supply)) = channel.bounded(capacity: 1)
  fill(tokens, [1])
  let a = supervisor.new_name("a")
  let result = task.scope(fn(s) {
    let flaky = supervisor.worker(fn(scope) {
      case channel.try_receive(supply) {
        Ok(_) -> {
          let assert Ok(Nil) = channel.try_send(log, "start:c")
          actor.receiver(0, on_message: ignore)
          |> actor.receiver_on_stop(fn(_) { let _ = channel.try_send(log, "stop:c") Nil })
          |> supervisor.start_child_receiver(in: scope)
        }
        Error(_) -> {
          let assert Ok(Nil) = channel.try_send(log, "fail:c")
          let assert Ok(Nil) = channel.try_send(tokens, 2)
          Error(actor.InitFailed("once"))
        }
      }
    })
    let assert Ok(Nil) = supervisor.new(supervisor.OneForAll)
      |> supervisor.add(tracked(log, a, "a", True))
      |> supervisor.add(tracked(log, supervisor.new_name("b"), "b", True))
      |> supervisor.add(flaky)
      |> supervisor.start(in: s)
    io.println(drain(events, 3, []))
    assert actor.call(to: supervisor.address(a), request: Crash, within: 5000) == Error(actor.CallStopped)
    io.println(drain(events, 11, []))
    Nil
  })
  assert result == Ok(Nil)
}
''')
        self.compare('start:a start:b start:c\n'
                     'stop:a stop:c stop:b start:a start:b fail:c stop:b stop:a start:a start:b start:c\n')

    def test_startup_rollback_duplicate_and_indirect_names(self):
        self.main.write_text(PRELUDE + '''
@native_only pub fn main() -> Nil {
  let assert Ok(#(log, events)) = channel.bounded(capacity: 32)
  let shared = supervisor.new_name("shared")
  let other = supervisor.new_name("other")
  let result = task.scope(fn(s) {
    let failing = supervisor.worker(fn(_) { Error(actor.InitFailed("boom")) })
    let started = supervisor.new(supervisor.OneForOne)
      |> supervisor.add(tracked(log, supervisor.new_name("x"), "x", False))
      |> supervisor.add(tracked(log, supervisor.new_name("y"), "y", False))
      |> supervisor.add(failing)
      |> supervisor.start(in: s)
    assert started == Error(supervisor.SupChildStartFailed(2, actor.InitFailed("boom")))
    io.println(drain(events, 2, []))
    let duplicate = supervisor.new(supervisor.OneForOne)
      |> supervisor.add(tracked(log, shared, "first", False))
      |> supervisor.add(tracked(log, shared, "second", False))
      |> supervisor.start(in: s)
    assert duplicate == Error(supervisor.DuplicateName("shared"))
    io.println(drain(events, 2, []))
    // A name can only point at the server its own ChildScope started.
    let indirect = supervisor.named_worker(other, fn(scope) {
      let assert Ok(#(_, handle)) = actor.server(0, on_message: ignore, on_call: serve)
        |> supervisor.start_child_server(in: scope)
      Ok(#(supervisor.address(shared), handle))
    })
    let second_primary = supervisor.worker(fn(scope) {
      let assert Ok(_) = supervisor.start_child_receiver(actor.receiver(0, on_message: ignore), in: scope)
      supervisor.start_child_receiver(actor.receiver(0, on_message: ignore), in: scope)
    })
    let assert Error(supervisor.SupChildStartFailed(0, actor.AdmissionFailed)) = supervisor.new(supervisor.OneForOne)
      |> supervisor.add(indirect)
      |> supervisor.start(in: s)
    let assert Error(supervisor.SupChildStartFailed(0, actor.AdmissionFailed)) = supervisor.new(supervisor.OneForOne)
      |> supervisor.add(second_primary)
      |> supervisor.start(in: s)
    let assert Error(supervisor.SupInvalidConfig(_)) = supervisor.new(supervisor.OneForOne)
      |> supervisor.max_restarts(count: -1, within_ms: 10)
      |> supervisor.start(in: s)
    let assert Error(supervisor.SupInvalidConfig(_)) = supervisor.new(supervisor.OneForOne)
      |> supervisor.backoff(initial_ms: 10, max_ms: 5)
      |> supervisor.start(in: s)
    // The rolled-back trees left the names unbound.
    gen(supervisor.address(shared))
  })
  assert result == Ok(-1)
}
''')
        self.compare('stop:y stop:x\nstop:second stop:first\n')

    def test_scope_shutdown_cancels_backoff(self):
        # A minute of backoff must not delay the scope: shutdown cancels it.
        self.main.write_text(PRELUDE + '''
@native_only pub fn main() -> Nil {
  let name = supervisor.new_name("slow")
  let result = task.scope(fn(s) {
    let assert Ok(Nil) = supervisor.new(supervisor.OneForOne)
      |> supervisor.backoff(initial_ms: 60000, max_ms: 60000)
      |> supervisor.add(supervisor.named_worker(name, fn(scope) {
        actor.server(0, on_message: ignore, on_call: serve) |> supervisor.start_child_server(in: scope)
      }))
      |> supervisor.start(in: s)
    let addr = supervisor.address(name)
    assert actor.call(to: addr, request: Crash, within: 5000) == Error(actor.CallStopped)
    assert actor.call(to: addr, request: Gen, within: 5000) == Error(actor.CallRestarting)
    Nil
  })
  assert result == Ok(Nil)
  io.println("done")
}
''')
        self.compare('done\n', limit=10)

    def test_factory_spawns_stops_and_restarts_children(self):
        self.main.write_text(PRELUDE + '''
@native_only pub fn main() -> Nil {
  let result = task.scope(fn(s) {
    let assert Ok(factory) = supervisor.start_factory(fn(scope, n: Int) {
      actor.server(n, on_message: ignore, on_call: serve) |> supervisor.start_child_server(in: scope)
    }, max_children: 2, in: s)
    let assert Ok(other) = supervisor.start_factory(fn(scope, n: Int) {
      actor.server(n, on_message: ignore, on_call: serve) |> supervisor.start_child_server(in: scope)
    }, max_children: 1, in: s)
    let assert Ok(#(first, a)) = supervisor.spawn_child(in: factory, arg: 10)
    let assert Ok(#(_, b)) = supervisor.spawn_child(in: factory, arg: 20)
    let assert Error(supervisor.FactoryFull) = supervisor.spawn_child(in: factory, arg: 30)
    let assert Ok(#(foreign, _)) = supervisor.spawn_child(in: other, arg: 40)
    assert supervisor.stop_child(in: factory, child: foreign) == Error(supervisor.FactoryChildNotFound)
    io.println_int(gen(a) + gen(b))
    // A crash restarts the child with its argument; the address follows it.
    assert actor.call(to: b, request: Crash, within: 5000) == Error(actor.CallStopped)
    io.println_int(gen(b))
    assert supervisor.stop_child(in: factory, child: first) == Ok(Nil)
    assert supervisor.stop_child(in: factory, child: first) == Error(supervisor.FactoryChildNotFound)
    assert gen(a) == -1
    let assert Ok(#(_, c)) = supervisor.spawn_child(in: factory, arg: 50)
    io.println_int(gen(c))
    factory
  })
  let assert Ok(factory) = result
  let assert Error(supervisor.FactoryStopped) = supervisor.spawn_child(in: factory, arg: 1)
  Nil
}
''')
        self.compare('30\n20\n50\n')

    def test_named_self_deadlock(self):
        # A handler resolves its own name like any sender. Each wait that
        # would need this handler to return is refused; try_send still
        # only reports a full mailbox. A receiver's name refuses calls.
        self.main.write_text(PRELUDE + '''
fn check(own: supervisor.Name(Nil, Req, Int), peer: supervisor.Name(Nil, Req, Int)) -> Int {
  let alias = supervisor.mailbox(own)
  assert actor.call(to: supervisor.address(own), request: Gen, within: 1000) == Error(actor.CallSelfDeadlock)
  assert actor.try_call(to: supervisor.address(own), request: Gen, within: 1000) == Error(actor.CallSelfDeadlock)
  assert actor.send(to: alias, message: Nil) == Ok(Nil)
  assert actor.send(to: alias, message: Nil) == Error(actor.SendSelfDeadlock(Nil))
  assert actor.send_within(to: alias, message: Nil, within: 50) == Error(actor.TimedSendSelfDeadlock(Nil))
  assert actor.try_send(to: alias, message: Nil) == Error(actor.TrySendMailboxFull(Nil))
  // Another generation's name is not a self-wait.
  let assert Ok(n) = actor.call(to: supervisor.address(peer), request: Gen, within: 5000)
  n + 1
}

@native_only pub fn main() -> Nil {
  let own = supervisor.new_name("own")
  let peer = supervisor.new_name("peer")
  let quiet = supervisor.new_name("quiet")
  let result = task.scope(fn(s) {
    let assert Ok(Nil) = supervisor.new(supervisor.OneForOne)
      |> supervisor.add(supervisor.named_worker(peer, fn(scope) {
        actor.server(41, on_message: ignore, on_call: serve) |> supervisor.start_child_server(in: scope)
      }))
      |> supervisor.add(supervisor.named_worker(own, fn(scope) {
        actor.server(0, on_message: ignore, on_call: fn(n: Int, _: Req) -> actor.CallNext(Int, Int, String) {
          actor.Reply(n, check(own, peer))
        })
        |> actor.server_mailbox(capacity: 1, max_waiters: 4)
        |> supervisor.start_child_server(in: scope)
      }))
      |> supervisor.add(supervisor.named_receiver(quiet, actor.receiver(0, on_message: ignore)))
      |> supervisor.start(in: s)
    let asked: supervisor.Name(Nil, Req, Int) = quiet
    assert actor.call(to: supervisor.address(asked), request: Gen, within: 1000) == Error(actor.CallStopped)
    assert actor.send(to: supervisor.mailbox(quiet), message: Nil) == Ok(Nil)
    actor.call(to: supervisor.address(own), request: Gen, within: 5000)
  })
  assert result == Ok(Ok(42))
  io.println("ok")
}
''')
        self.compare('ok\n')

    def test_parked_sender_never_commits_to_the_next_generation(self):
        # The sender parks on a full mailbox of generation 1. A sibling's
        # crash retires that generation; the waiter must wake with
        # SendRestarting, and generation 2 must never see its message.
        self.main.write_text(PRELUDE + '''
@native_only pub fn main() -> Nil {
  let assert Ok(#(log, events)) = channel.bounded(capacity: 8)
  let assert Ok(#(release, gate)) = channel.bounded(capacity: 1)
  let assert Ok(#(resume, resumed)) = channel.bounded(capacity: 1)
  let assert Ok(#(tokens, supply)) = channel.bounded(capacity: 2)
  fill(tokens, [1])
  let a = supervisor.new_name("a")
  let b = supervisor.new_name("b")
  let result = task.scope(fn(s) {
    let assert Ok(Nil) = supervisor.new(supervisor.OneForAll)
      |> supervisor.add(supervisor.named_worker(a, fn(scope) {
        actor.server(0, on_message: ignore, on_call: serve) |> supervisor.start_child_server(in: scope)
      }))
      |> supervisor.add(supervisor.worker(fn(scope) {
        // Hold back b's next generation until the old waiter has answered.
        case channel.try_receive(supply) {
          Ok(_) -> Nil
          Error(_) -> { let assert Ok(Nil) = channel.receive(resumed) Nil }
        }
        actor.receiver(0, on_message: ignore) |> supervisor.start_child_receiver(in: scope)
      }))
      |> supervisor.add(supervisor.named_receiver(b, actor.receiver(0, on_message: fn(n: Int, msg: String) -> actor.Next(Int, String) {
        let assert Ok(Nil) = channel.try_send(log, msg)
        case msg { "hold" -> { let _ = channel.receive(gate) Nil } _ -> Nil }
        actor.Continue(n)
      }) |> actor.receiver_mailbox(capacity: 1, max_waiters: 4)))
      |> supervisor.start(in: s)
    let box = supervisor.mailbox(b)
    assert actor.send(to: box, message: "hold") == Ok(Nil)
    assert channel.receive(events) == Ok("hold")
    assert actor.send(to: box, message: "queued") == Ok(Nil)
    let parked = task.start(s, fn() { actor.send(to: box, message: "parked") })
    assert actor.call(to: supervisor.address(a), request: Crash, within: 5000) == Error(actor.CallStopped)
    assert task.await(parked) == Error(actor.SendRestarting("parked"))
    let assert Ok(Nil) = channel.try_send(resume, Nil)
    let assert Ok(Nil) = wait_send(box, "probe")
    channel.receive(events)
  })
  assert result == Ok(Ok("probe"))
  // Keep the gate's sender alive until here, so "hold" really blocks.
  channel.close_sender(release)
  io.println("ok")
}

fn wait_send(box: actor.Mailbox(String), msg: String) -> Result(Nil, actor.SendError(String)) {
  case actor.send(to: box, message: msg) {
    Error(actor.SendRestarting(_)) -> { pause() wait_send(box, msg) }
    other -> other
  }
}
''')
        self.compare('ok\n')

    def test_checked_tail_retries(self):
        # An unbound name always rejects the request. Force enough retries
        # to exhaust the stack if either case join unboxes the recursive call.
        self.main.write_text(PRELUDE + '''
fn retry(addr: actor.Address(Nil, Req, Int), left: Int) -> Int {
  case left {
    0 -> 42
    _ -> case actor.call(to: addr, request: Gen, within: 5000) {
      Error(actor.CallStopped) -> {
        task.yield()
        retry(addr, left - 1)
      }
      _ -> -1
    }
  }
}
@native_only pub fn main() -> Nil {
  let addr = supervisor.address(supervisor.new_name("missing"))
  let result = task.scope(fn(s) {
    let child = task.start(s, fn() { retry(addr, 250000) })
    task.await(child)
  })
  assert result == Ok(42)
}
''')
        self.compare()

    def test_concurrent_calls_across_restarts(self):
        # Three callers race five OneForAll restarts. Every reply comes from
        # a generation no older than the caller's previous reply, and the
        # generations together handled exactly the calls that succeeded.
        self.main.write_text(PRELUDE + '''
fn count(gen: #(Int, Int), _: Nil) -> actor.Next(#(Int, Int), String) { actor.Continue(gen) }


fn caller(addr: actor.Address(Nil, Req, Int), left: Int, last: Int, ok: Int) -> Int {
  case left {
    0 -> ok
    _ -> case actor.call(to: addr, request: Gen, within: 5000) {
      Ok(gen) -> {
        assert gen >= last
        caller(addr, left - 1, gen, ok + 1)
      }
      Error(actor.CallRestarting) | Error(actor.CallStopped) -> {
        task.yield()
        caller(addr, left, last, ok)
      }
      Error(_) -> -1
    }
  }
}

fn crash(addr: actor.Address(Nil, Req, Int), times: Int) -> Nil {
  case times {
    0 -> Nil
    _ -> {
      assert actor.call(to: addr, request: Crash, within: 5000) == Error(actor.CallStopped)
      let _ = gen(addr)
      crash(addr, times - 1)
    }
  }
}

fn sum(rx: channel.Receiver(Int), n: Int, acc: Int) -> Int {
  case n { 0 -> acc _ -> case channel.receive(rx) { Ok(x) -> sum(rx, n - 1, acc + x) Error(_) -> -1 } }
}

@native_only pub fn main() -> Nil {
  let assert Ok(#(tokens, supply)) = channel.bounded(capacity: 8)
  let assert Ok(#(counts, handled)) = channel.bounded(capacity: 1024)
  fill(tokens, [1, 2, 3, 4, 5, 6])
  let a = supervisor.new_name("a")
  let b = supervisor.new_name("b")
  let result = task.scope(fn(s) {
    let assert Ok(Nil) = supervisor.new(supervisor.OneForAll)
      |> supervisor.max_restarts(count: 10, within_ms: 60000)
      |> supervisor.add(supervisor.named_worker(b, fn(scope) {
        let assert Ok(gen) = channel.try_receive(supply)
        // A handler can lose its state to cancellation before entry, so
        // count handled calls outside the state.
        actor.server(#(gen, 0), on_message: count, on_call: fn(state: #(Int, Int), _: Req) -> actor.CallNext(#(Int, Int), Int, String) {
          let assert Ok(Nil) = channel.try_send(counts, 1)
          actor.Reply(state, state.0)
        })
        |> actor.server_mailbox(capacity: 2, max_waiters: 8)
        |> supervisor.start_child_server(in: scope)
      }))
      |> supervisor.add(supervisor.named_worker(a, fn(scope) {
        actor.server(0, on_message: ignore, on_call: serve) |> supervisor.start_child_server(in: scope)
      }))
      |> supervisor.start(in: s)
    let addr = supervisor.address(b)
    let first = task.start(s, fn() { caller(addr, 200, 0, 0) })
    let second = task.start(s, fn() { caller(addr, 200, 0, 0) })
    let third = task.start(s, fn() { caller(addr, 200, 0, 0) })
    crash(supervisor.address(a), 5)
    task.await(first) + task.await(second) + task.await(third)
  })
  assert result == Ok(600)
  assert sum(handled, 600, 0) == 600
  // Every sender is gone, so nothing else can arrive.
  assert channel.try_receive(handled) == Error(channel.TryReceiveClosed)
  io.println("ok")
}
''')
        self.compare('ok\n', limit=40)

    def test_mutually_referencing_children_release_each_other(self):
        # Each child holds the other's name and direct mailbox in its state.
        # Shutdown drops both states, so LeakSanitizer sees nothing left.
        self.main.write_text(PRELUDE + '''
pub type Link { Link(supervisor.Name(Link, Nil, Nil), Option(actor.Mailbox(Link))) }

fn keep(state: List(Link), msg: Link) -> actor.Next(List(Link), String) { actor.Continue([msg, ..state]) }

@native_only pub fn main() -> Nil {
  let left = supervisor.new_name("left")
  let right = supervisor.new_name("right")
  let result = task.scope(fn(s) {
    let assert Ok(Nil) = supervisor.new(supervisor.OneForAll)
      |> supervisor.add(supervisor.named_receiver(left, actor.receiver([], on_message: keep)))
      |> supervisor.add(supervisor.named_receiver(right, actor.receiver([], on_message: keep)))
      |> supervisor.start(in: s)
    let assert Ok(plain) = actor.receiver([], on_message: keep) |> actor.start(in: s)
    let assert Ok(Nil) = actor.send(to: supervisor.mailbox(left), message: Link(right, Some(plain)))
    let assert Ok(Nil) = actor.send(to: supervisor.mailbox(right), message: Link(left, None))
    let assert Ok(Nil) = actor.send(to: plain, message: Link(left, Some(plain)))
    Nil
  })
  assert result == Ok(Nil)
  io.println("ok")
}
''')
        self.compare('ok\n')

    def test_native_children_restart_as_collateral_and_report_teardown(self):
        # Each owner generation fails to close its connection with its own
        # code. Only an independent failure triggers a restart. A fourth
        # start would find no code and fail its let assert.
        self.main.write_text(PRELUDE.replace('import flint/io\n', 'import flint/int\nimport flint/io\n') + '''
@native_only @no_suspend
fn double(n: Int, _: actor.RequestCancel) -> actor.DispatchOutcome(Int, String) {
  case n {
    0 -> actor.DispatchFailedAndStop("lost connection")
    _ -> actor.DispatchCompleted(n * 2)
  }
}

@native_only @no_suspend
fn connect(code: Int, loop: actor.NativeLoop(Int, Int, String)) -> actor.NativeExit(String) {
  actor.dispatch_loop(loop, double)
  actor.NativeTeardownFailed(task.TeardownReport(0, "db", "close", "sqlite", code), [], None)
}

@native_only @no_suspend
fn refuse(_: Int, _: actor.NativeLoop(Int, Int, String)) -> actor.NativeExit(String) {
  actor.NativeSetupFailed("no db")
}

@native_only @no_suspend
fn wait(owner: actor.NativeOwner(Int, Int, String)) -> actor.DispatchOutcome(Int, String) {
  case actor.take_completed(from: owner) {
    Ok(actor.Completion(_, outcome)) -> outcome
    Error(channel.TryReceiveEmpty) -> wait(owner)
    Error(channel.TryReceiveClosed) -> actor.DispatchInterrupted
  }
}

fn native(codes: channel.Receiver(Int), owners: channel.Sender(actor.NativeOwner(Int, Int, String))) -> supervisor.ChildSpec(String) {
  supervisor.worker(fn(scope) {
    let assert Ok(code) = channel.try_receive(codes)
    case supervisor.start_child_native(code, capacity: 2, setup: connect, in: scope) {
      Ok(#(owner, handle)) -> {
        let assert Ok(Nil) = channel.try_send(owners, owner)
        Ok(handle)
      }
      Error(cause) -> Error(cause)
    }
  })
}

@native_only pub fn main() -> Nil {
  let assert Ok(#(sink, owners)) = channel.bounded(capacity: 4)
  let assert Ok(#(supply, codes)) = channel.bounded(capacity: 4)
  fill(supply, [5, 6, 7])
  let crashy = supervisor.new_name("crashy")
  let early = supervisor.new_name("early")
  let result = task.scope(fn(s) {
    // A refused owner rolls back the server started before it.
    let refused = supervisor.new(supervisor.OneForOne)
      |> supervisor.add(supervisor.named_worker(early, fn(scope) {
        actor.server(7, on_message: ignore, on_call: serve) |> supervisor.start_child_server(in: scope)
      }))
      |> supervisor.add(supervisor.worker(fn(scope) {
        case supervisor.start_child_native(0, capacity: 1, setup: refuse, in: scope) {
          Ok(#(_, handle)) -> Ok(handle)
          Error(cause) -> Error(cause)
        }
      }))
      |> supervisor.start(in: s)
    assert refused == Error(supervisor.SupChildStartFailed(1, actor.InitFailed("no db")))
    assert actor.call(to: supervisor.address(early), request: Gen, within: 1000) == Error(actor.CallStopped)
    // A second primary is refused; the live first owner is reaped.
    let assert Error(supervisor.SupChildStartFailed(0, actor.AdmissionFailed)) = supervisor.new(supervisor.OneForOne)
      |> supervisor.add(supervisor.worker(fn(scope) {
        let assert Ok(_) = supervisor.start_child_native(0, capacity: 1, setup: connect, in: scope)
        case supervisor.start_child_native(0, capacity: 1, setup: connect, in: scope) {
          Ok(#(_, handle)) -> Ok(handle)
          Error(cause) -> Error(cause)
        }
      }))
      |> supervisor.start(in: s)
    // OneForAll restarts the owner when its sibling fails.
    let assert Ok(Nil) = supervisor.new(supervisor.OneForAll)
      |> supervisor.add(supervisor.named_worker(crashy, fn(scope) {
        actor.server(0, on_message: ignore, on_call: serve) |> supervisor.start_child_server(in: scope)
      }))
      |> supervisor.add(native(codes, sink) |> supervisor.restart(supervisor.Transient))
      |> supervisor.start(in: s)
    let assert Ok(first) = channel.receive(owners)
    let assert Ok(_) = actor.try_submit_native(to: first, request: 1)
    assert wait(first) == actor.DispatchCompleted(2)
    assert actor.call(to: supervisor.address(crashy), request: Crash, within: 1000) == Error(actor.CallStopped)
    let assert Ok(second) = channel.receive(owners)
    let assert Error(actor.NativeOwnerStopped(1)) = actor.try_submit_native(to: first, request: 1)
    let assert Ok(_) = actor.try_submit_native(to: second, request: 21)
    assert wait(second) == actor.DispatchCompleted(42)
    // The second owner exits independently. Its teardown failure must
    // restart a Transient child even though no sibling failed this time.
    let assert Ok(_) = actor.try_submit_native(to: second, request: 0)
    let assert Ok(third) = channel.receive(owners)
    // The supervisor has already joined the second owner. Its final
    // completion must still be available exactly once through that handle.
    assert wait(second) == actor.DispatchFailedAndStop("lost connection")
    let assert Error(channel.TryReceiveClosed) = actor.take_completed(from: second)
    let assert Error(actor.NativeOwnerStopped(2)) = actor.try_submit_native(to: second, request: 2)
    let assert Ok(_) = actor.try_submit_native(to: third, request: 9)
    assert wait(third) == actor.DispatchCompleted(18)
  })
  let assert Error(task.TaskFailure(None, reports)) = result
  io.println(string.join(list.map(reports, fn(r) {
    let task.TeardownReport(_, resource, operation, domain, code) = r
    resource <> ":" <> operation <> ":" <> domain <> ":" <> int.to_string(code)
  }), " "))
}
''')
        self.compare('db:close:sqlite:0 db:close:sqlite:5 db:close:sqlite:6 db:close:sqlite:7\n')

    def test_native_children_restart_after_handler_stop(self):
        # Odd codes report a late setup failure after the handler stops the
        # owner (an error exit); even codes exit normally. A Permanent child
        # restarts after both, a Transient one only after the error.
        self.main.write_text(PRELUDE + '''
pub type Job { Value(Int) Finish(channel.Receiver(Nil)) Queued(channel.Sender(Nil)) }

@native_only @no_suspend
fn finish(gate: channel.Receiver(Nil)) -> actor.DispatchOutcome(Int, String) {
  case channel.try_receive(gate) {
    Ok(Nil) -> actor.DispatchCompletedAndStop(-1)
    Error(channel.TryReceiveEmpty) -> finish(gate)
    Error(_) -> panic as "gate closed"
  }
}

@native_only @no_suspend
fn handle(job: Job, _: actor.RequestCancel) -> actor.DispatchOutcome(Int, String) {
  case job {
    Value(0) -> actor.DispatchFailedAndStop("bye")
    Value(-1) -> actor.DispatchCompletedAndStop(-1)
    Value(n) -> actor.DispatchCompleted(n * 2)
    Finish(gate) -> finish(gate)
    Queued(_) -> panic as "dispatched after stop"
  }
}

@native_only @no_suspend
fn connect(code: Int, loop: actor.NativeLoop(Job, Int, String)) -> actor.NativeExit(String) {
  actor.dispatch_loop(loop, handle)
  case code % 2 {
    1 -> actor.NativeSetupFailed("closed")
    _ -> actor.NativeExitedOk
  }
}

@native_only @no_suspend
fn wait(owner: actor.NativeOwner(Job, Int, String)) -> actor.DispatchOutcome(Int, String) {
  case actor.take_completed(from: owner) {
    Ok(actor.Completion(_, outcome)) -> outcome
    Error(channel.TryReceiveEmpty) -> wait(owner)
    Error(channel.TryReceiveClosed) -> actor.DispatchInterrupted
  }
}

fn native(codes: channel.Receiver(Int), owners: channel.Sender(actor.NativeOwner(Job, Int, String))) -> supervisor.ChildSpec(String) {
  supervisor.worker(fn(scope) {
    let assert Ok(code) = channel.try_receive(codes)
    case supervisor.start_child_native(code, capacity: 2, setup: connect, in: scope) {
      Ok(#(owner, handle)) -> {
        let assert Ok(Nil) = channel.try_send(owners, owner)
        Ok(handle)
      }
      Error(cause) -> Error(cause)
    }
  })
}

fn ask(owner: actor.NativeOwner(Job, Int, String), n: Int) -> actor.DispatchOutcome(Int, String) {
  let assert Ok(_) = actor.try_submit_native(to: owner, request: Value(n))
  wait(owner)
}

@native_only pub fn main() -> Nil {
  let assert Ok(#(sink, owners)) = channel.bounded(capacity: 4)
  let assert Ok(#(supply, codes)) = channel.bounded(capacity: 4)
  fill(supply, [1, 2, 4])
  let result = task.scope(fn(s) {
    let assert Ok(Nil) = supervisor.new(supervisor.OneForOne)
      |> supervisor.add(native(codes, sink))
      |> supervisor.start(in: s)
    let assert Ok(first) = channel.receive(owners)
    assert ask(first, 0) == actor.DispatchFailedAndStop("bye")
    let assert Ok(second) = channel.receive(owners)
    assert ask(second, 21) == actor.DispatchCompleted(42)
    assert ask(second, -1) == actor.DispatchCompletedAndStop(-1)
    let assert Ok(third) = channel.receive(owners)
    assert ask(third, 4) == actor.DispatchCompleted(8)
    Nil
  })
  assert result == Ok(Nil)
  fill(supply, [6, 8])
  let transient = task.scope(fn(s) {
    let sibling = supervisor.new_name("sibling")
    let assert Ok(Nil) = supervisor.new(supervisor.OneForOne)
      |> supervisor.add(native(codes, sink) |> supervisor.restart(supervisor.Transient))
      |> supervisor.add(supervisor.named_worker(sibling, fn(scope) {
        actor.server(0, on_message: ignore, on_call: serve) |> supervisor.start_child_server(in: scope)
      }))
      |> supervisor.start(in: s)
    let assert Ok(first) = channel.receive(owners)
    // Only the supervisor's join drops the queued request's last sender.
    let assert Ok(#(release, gate)) = channel.bounded(capacity: 1)
    let assert Ok(#(marker, retired)) = channel.bounded(capacity: 1)
    let assert Ok(_) = actor.try_submit_native(to: first, request: Finish(gate))
    let assert Ok(_) = actor.try_submit_native(to: first, request: Queued(marker))
    assert channel.try_send(release, Nil) == Ok(Nil)
    assert wait(first) == actor.DispatchCompletedAndStop(-1)
    assert channel.receive(retired) == Error(channel.ReceiveClosed)
    // Join precedes the policy decision. Wait for the same engine to process
    // a later exit before checking that the spare start token is untouched.
    let addr = supervisor.address(sibling)
    assert actor.call(to: addr, request: Crash, within: 5000) == Error(actor.CallStopped)
    assert gen(addr) == 0
    assert channel.try_receive(codes) == Ok(8)
    Nil
  })
  assert transient == Ok(Nil)
  io.println("ok")
}
''')
        self.compare('ok\n')

    def test_child_scope_rights(self):
        cases = [
            ('task scope as child scope', 'supervisor.start_child_receiver(actor.receiver(0, on_message: ignore), in: s)', 'ChildScope'),
            ('child scope as task scope', 'supervisor.worker(fn(child) { let _ = actor.start(actor.receiver(0, on_message: ignore), in: child) Error(actor.AdmissionFailed) })', 'owning task.scope'),
            ('escaping child scope', 'supervisor.worker(fn(child) { let c = child supervisor.start_child_receiver(actor.receiver(0, on_message: ignore), in: c) })', 'cannot escape|ChildScope'),
            ('captured child scope', 'supervisor.worker(fn(child) { let f = fn() { supervisor.start_child_receiver(actor.receiver(0, on_message: ignore), in: child) } f() })', 'captur'),
            ('first-class launcher', 'supervisor.start_child_receiver', 'called directly'),
            ('task scope as native child scope', 'supervisor.start_child_native(0, capacity: 1, setup: fn(_, _) { actor.NativeExitedOk }, in: s)', 'ChildScope'),
            ('child scope as native task scope', 'supervisor.worker(fn(child) { let _ = actor.start_native(0, capacity: 1, setup: fn(_, _) { actor.NativeExitedOk }, in: child) Error(actor.AdmissionFailed) })', 'owning task.scope'),
            ('first-class native launcher', 'supervisor.start_child_native', 'called directly'),
            ('first-class start', 'supervisor.start', 'called directly'),
        ]
        for name, body, reject in cases:
            with self.subTest(name=name):
                self.main.write_text(PRELUDE + f'''
pub fn main() -> Nil {{
  let _ = task.scope(fn(s) {{
    let _ = {body}
    Nil
  }})
  Nil
}}
''')
                self.compare(reject=reject)
        with self.subTest(name='annotation'):
            self.main.write_text(PRELUDE + '''
fn leak(scope: supervisor.ChildScope) -> Nil { Nil }
pub fn main() -> Nil { Nil }
''')
            self.compare(reject='confined')
        with self.subTest(name='aliased and selective imports'):
            self.main.write_text(PRELUDE.replace('import flint/supervisor\n', 'import flint/supervisor.{start_child_receiver}\n') + '''
pub fn main() -> Nil {
  let _ = task.scope(fn(s) {
    let _ = start_child_receiver(actor.receiver(0, on_message: ignore), in: s)
    Nil
  })
  Nil
}
''')
            self.compare(reject='ChildScope')


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
