# Concurrency API for Flint

**Proposal.** Adopt Gleam's message-passing idioms (builder pipelines, `use` scoping, typed send handles, composable selectors and supervision trees) while grounding every runtime protocol in Flint's native architecture across four layered modules: `flint/task`, `flint/channel` plus `flint/select`, `flint/actor` and `flint/supervisor`. Build directly on Flint's existing runtime and compilers ([`src/task.fl`](../src/task.fl), [`src/pool.c`](../src/pool.c), [`src/reactor.h`](../src/reactor.h), [`src/owner.h`](../src/owner.h), [`src/task_rights.zig`](../src/task_rights.zig), [`compiler/src/task_rights.fl`](../compiler/src/task_rights.fl), [`src/contracts.zig`](../src/contracts.zig), [`build.zig`](../build.zig), [`src/task_abi.zig`](../src/task_abi.zig), [`compiler/src/link.fl`](../compiler/src/link.fl)) and [`DESIGN.md`](../DESIGN.md) §§15, 17–24.

| Phase | What becomes possible | Release check |
| --- | --- | --- |
| 1. Structured task extensions | Unified `TaskFailure` / `TryTaskFailure(e)` across `scope`/`await`/maps/heterogeneous `all`/`try_all`, `race`/`race_ok`, 64-bit monotonic `with_timeout` over a shared `reactor.o` timer service and `task.blocking`. | Run mixed-type groups, outer-vs-inner timeout expiry during cleanup, loser teardown failures and gated single-worker SQLite offload (blocking pool open and full) on both compilers. |
| 2. Bounded channels and selection | Direction-typed MPMC `channel.bounded`, two-endpoint `ReplyCell` oneshots with `FL_KIND_EXTERNAL` hooks, universal replacement-worker admission and `arbiter -> channel` single-arbiter `select`. | Run deterministic pause-after-probe and validation-to-commit tests, `AllClosed` wakes, self-rendezvous rejection, more-waiters-than-stacks producer tests, timer races and TSan checks on both compilers. |
| 3. Resumable actors and native owners | Ticket-counted one-item-at-a-time mailbox-drain actors (`flint/actor`), compile-time distinct one-way and server builders, single-coordinator shutdown and compiler-recognized `actor.start_native` with owner-local `NativeLoop`/`RequestCancel`/`WakeTarget`/`NativeInterrupt` loans and `NativeExit(err)`. | Run [`examples/lookup`](../examples/lookup/src/main.fl) through a Flint `lookup.exchange` wrapper owning `FlLoop` and two `start_native_with_wake` SQLite owners while preserving loopback TCP, `retries > 0`, `ok=9 cancelled=1 live_statements=0`, gated callbacks, injected driver-failure shutdown and finalization latency. |
| 4. Scoped supervision trees | Supervisor-owned `ChildScope` generations with single-primary validation, explicit `named_worker` registration with commit-time generation revalidation, complete strategy/policy tables and typed `Factory` pools. | Run concurrent `actor.call` traffic across restarts with zero stale-generation commits, startup rollback, partial-restart rollback, intensity escalation and zero leaks under mutually referencing actors. |

Three settled defaults govern this design:

1. Every task, actor and supervisor lives inside a lexical `task.Scope` or supervisor-owned `ChildScope` so background work drains and joins before its owner exits.
2. External `actor.send` blocks on a full mailbox (using bounded replacement-worker admission before fibres exist, waking on enclosing scope cancellation and rejecting self-deadlock after `Name` resolution); inside handlers, `actor.try_send` and `actor.send_within` are recommended by convention (blocking `actor.send` remains callable but advisory-discouraged because cyclic actor sends can deadlock).
3. Reply safety uses two-endpoint runtime-owned `ReplyCell`s and typed `actor.server` (`on_call`) handlers rather than adding a transitive move-only type system for user ADTs.

## Gleam delegates concurrency to Erlang/OTP on BEAM and promises on JavaScript

Gleam has no built-in concurrency syntax. Its idiomatic concurrency story lives in two official BEAM packages (`gleam_erlang` v1.3.0 and `gleam_otp` v1.0–1.3.0) plus community pools and registries (`puddle`, `lifeguard`, `beehive`, `crew`, `chip`, `reki`, `singularity` and `glisten`). On JavaScript, none of those abstractions exist; programs use `gleam/javascript/promise` with `use data <- promise.await(...)`, which models single-threaded callbacks rather than isolated processes.

On the BEAM, `gleam_erlang` wraps Erlang's untyped `Pid` mailboxes in three static abstractions:

1. `Subject(message)` is a typed send capability owned by the process that created it. Any process can call `process.send(subject, msg)`. For non-named subjects, `process.receive` checks ownership at runtime and panics if another process calls it; `gleam_erlang` v1.0 also added `Name(message)` and `process.named_subject(name)` so callers can target a registered name across restarts, though sending or calling an unregistered name can still panic and naming does not guarantee uninterrupted delivery during restarts.
2. `Selector(payload)` multiplexes typed messages from several `Subject` values and process `Monitor` down-notifications (`select_map`, `select_monitors`, `selector_receive`), giving Gleam a type-safe equivalent to Erlang's selective `receive`.
3. `process.call` implements synchronous request–reply by passing a fresh reply `Subject(reply)` inside a message constructor (`sending: fn(Subject(reply)) -> msg`), monitoring the callee and awaiting the reply. If the callee exits or times out, `process.call` panics.

In June 2025, `gleam_otp` v1.0 redesigned its API around builder pipelines (`|>`) and removed `gleam/otp/task` altogether. Stateful services use `gleam/otp/actor` (`actor.new(state) |> actor.on_message(handler) |> actor.named(name) |> actor.start`) with sequential state-transition handlers `fn(state, msg) -> actor.Next(state, msg)` (which may perform message-sending effects such as replying) returning `actor.continue`, `actor.stop` or `actor.stop_abnormal`. Fault tolerance uses `gleam/otp/static_supervisor` for fixed child trees (`OneForOne`, `RestForOne`, `OneForAll`) and `gleam/otp/factory_supervisor` (v1.2.0) for dynamic worker templates.

## BEAM assumptions conflict with Flint's native ownership and C runtime

Gleam's surface style fits Flint well, but six BEAM runtime properties differ fundamentally from a reference-counted native language with direct C interoperability ([`DESIGN.md`](../DESIGN.md) §§17–24).

| Dimension | Gleam on BEAM / OTP | Flint today ([`src/task.fl`](../src/task.fl)) | Proposed Flint concurrency API |
| --- | --- | --- | --- |
| Lifetimes | Detached (`process.spawn`); optional links and supervisors | Lexical `task.Scope` with join-before-cleanup | Lexical `task.Scope` and supervisor-owned `ChildScope` generations |
| Mailboxes | Unbounded per-process queue; no backpressure | No message queues yet (`flint/task` returns results only) | Bounded MPMC `Channel(a)` (direction-typed, serialized receives) capping slots and waiter counts |
| Message passing | Copied across per-process heaps (except same-node refc binaries and literals) | Immutable shareable captures transferred at launch | Zero-copy ownership transfer; conditional Perceus in-place reuse when exclusive |
| Multiplexing | Process-local `Selector`; selective receive is `O(n)` worst case in skipped messages | Single-handle `task.await` or group join | First-class CML-style `Event(a)` with `arbiter -> channel` two-party commit |
| Request–reply failure | `actor.call` panics on timeout or callee exit | Typed `Result(a, task.Failure(e))` | `actor.call` returns `Result(rep, CallError)` backed by two-endpoint `ReplyCell`s |
| Native C safety | Per-process VM heap isolation; killing a process does not undo external side effects | `@native_only` and `@no_suspend` placement contracts | Dedicated `actor.start_native` owner threads and `task.blocking` with reserved cleanup |

Killing an Erlang process isolates its VM heap because normal Erlang code holds no raw native pointers (Armstrong 2003), though even on BEAM abrupt exit does not automatically undo external I/O or run application finalizers. In native Flint, a worker or fibre can hold Perceus reference counts, borrowed spans and active C handles such as SQLite statements ([`DESIGN.md`](../DESIGN.md) §§17, 21). Preemptively killing a worker would leak memory or corrupt C state, so Flint relies on cooperative cancellation, guaranteed join-before-cleanup and typed error propagation inside a process.

## Interface notation, compiler integration and shared runtime contracts

The module declarations below are **interface sketches** (omitting module imports such as `import flint/option.{type Option}`, private constructors and function bodies); actual `.fl` modules require explicit imports, type and function bodies per [`src/parser.zig`](../src/parser.zig#L751-L755). All constructors within each module are globally disjoint in that module's value namespace ([`src/sema.zig`](../src/sema.zig#L1231-L1234)). Every signature puts all positional parameters before labelled parameters ([`src/parser.zig`](../src/parser.zig#L714-L720), [`1364-1369`](../src/parser.zig#L1364-L1369)), writes `label name: Type` for external labels, uses `@native_only` / `@no_suspend` as function-type qualifiers ([`src/parser.zig`](../src/parser.zig#L676-L687)), and places `@noescape` strictly on named function parameters ([`src/parser.zig`](../src/parser.zig#L789-L799)).

### Compiler and build integration (both compilers)

Every phase updates both the Zig compiler and the self-hosted Flint compiler (`front`) together:

1. **Runtime build objects, shared reactor, lookup linkage and ABI dispatch.** In Zig:
   - Split [`src/reactor.c`](../src/reactor.c) out of `lookup.o` into a shared Linux poller object (`reactor.o`) linked **once** whenever either the concurrency runtime or `flint/lookup` is active ([`build.zig`](../build.zig#L32-L50)), keeping `lookup.c` and `loopback.c` isolated in `lookup.o`.
   - Add portable concurrency C objects (`timer_service.c`, `blocking_pool.c`, `channel.c`, `select.c`, `actor.c`, `supervisor.c`) to the `tasks` object in [`build.zig`](../build.zig#L32-L40), and activate `bindings.tasks` in [`src/foreign.zig`](../src/foreign.zig#L303) and [`src/compiler.zig`](../src/compiler.zig#L318-L325) whenever a program imports **any** concurrency module (`flint/task`, `flint/channel`, `flint/select`, `flint/actor`, `flint/supervisor`).
   - In [`src/foreign.zig`](../src/foreign.zig#L249-L263) and the self-hosted loader, importing `flint/lookup` automatically enables loading the embedded `sqlite` module and its C adapters (`sqlite = true` alongside `[c.sqlite]` / `sqlite3` validation) so `src/lookup.fl` can import `sqlite` directly without forcing user projects like `examples/lookup` to import `sqlite`.
   - Generalize [`src/task_abi.zig`](../src/task_abi.zig#L19-L51) beyond `fl_task_0spec` map/scope/start so `task.scope` receives its body result's managed-layout flag, and unary `blocking`, `race`, `with_timeout`, channels, actors, supervisors and `flint/lookup`'s private driver primitive receive exact closure-apply symbols and payload-layout flags; update reserved-symbol tests in [`src/sema.zig`](../src/sema.zig#L1555-L1567).
   - In `front`, register the new standard modules, intrinsics in [`compiler/src/intrinsic.fl`](../compiler/src/intrinsic.fl#L31), [`180-192`](../compiler/src/intrinsic.fl#L180-L192), runtime C sources (including `reactor.c`) in [`compiler/src/link.fl`](../compiler/src/link.fl#L67-L72) and host support in [`compiler/support.c`](../compiler/support.c#L39-L49) (splitting `fl_task_scope` into scalar/managed variants `fl_task_scope_s` / `fl_task_scope_m`). Gate the `epoll` poller explicitly on Linux until kqueue/Winsock2 backends land.
2. **Module-wide right checking, positional scope-binder metadata and owner/loop-local loans.** Replace both the `flint/task`-only module skip filter in [`src/task_rights.zig`](../src/task_rights.zig#L15-L24) and [`compiler/src/task_rights.fl`](../compiler/src/task_rights.fl#L48-L57) and the one-shape callback rules in [`src/task_rights.zig`](../src/task_rights.zig#L107-L113) and [`compiler/src/task_rights.fl`](../compiler/src/task_rights.fl#L86-L95):
   - **Enablement and spoofing protection:** Run lexical-right and loan checking on **every non-compiler-owned module** (or every module referencing resolved concurrency capability types or operations across `flint/task`, `flint/channel`, `flint/select`, `flint/actor`, `flint/supervisor`), so a module that imports only `flint/supervisor` or `flint/actor` (including aliased or selective imports) to build a `supervisor.worker` spec for another module is always checked. Protect all five compiler-owned modules against user-module spoofing (matching `mod.path != "<flint/task>"`), while permitting trusted declarations inside those compiler-owned modules to name their own capability types.
   - **Lexical scope rights** keyed by `(module, function, callback_arg_index, scope_param_index)`: `task.scope` `(arg 0, param 0)`, `supervisor.worker` `(arg 0, param 0)`, `supervisor.named_worker` `(arg 1, param 0)`, and `supervisor.start_factory` `(arg 0, param 0 — leaving param 1 arg as ordinary transferable data)`. Direct scoped launchers consuming `task.Scope` or `supervisor.ChildScope` (normalized for direct and piped calls): `task.start`, `actor.start`, `actor.start_server`, `actor.start_native`, `actor.start_native_with_wake`, `supervisor.start`, `supervisor.start_factory`, `supervisor.start_child_receiver`, `supervisor.start_child_server`, `supervisor.start_child_native`. User-defined functions cannot annotate `task.Scope` or `supervisor.ChildScope` in their signatures; helpers return builders or `ChildSpec` values.
   - **Owner-local, request-local and loop-local loans (`actor.NativeLoop`, `actor.RequestCancel`, `actor.WakeTarget`, `actor.NativeInterrupt`).** Unlike `task.Scope`, `NativeLoop` (introduced at param 1 of `start_native`/`start_native_with_wake`/`start_child_native`'s `setup` callback) and `RequestCancel` (introduced at param 1 of `dispatch_loop`/`dispatch_loop_with_interrupt`'s `handler`) **may be captured across verified synchronous `@noescape`, `@native_only @no_suspend` provider callbacks** (such as [`sqlite.with_connection`](../src/sqlite.fl#L88-L93) and `sqlite.with_statement`), while remaining forbidden to escape into return values, heap data structures, messages or escaping closures ([`DESIGN.md`](../DESIGN.md) §15). `WakeTarget` is a borrowed non-escaping loan derived from an enclosing `@noescape` `FlLoop` provider and accepted by `actor.start_native_with_wake` only when its lexical provider encloses the target `task.Scope` (guaranteeing `Scope` joins the `NativeOwner` strictly before `FlLoop` is freed). `NativeInterrupt` is a reviewed, non-escaping C interrupt descriptor (`void (*interrupt)(void *)` + native context, never an arbitrary Flint closure) derived from an enclosing native provider inside `setup`; `dispatch_loop_with_interrupt` drains any in-flight interrupt call before returning so the provider always outlives the interrupt.
3. **Transfer and placement contracts.** Extend [`src/contracts.zig`](../src/contracts.zig#L100-L114), [`src/specialize.zig`](../src/specialize.zig#L1841), [`compiler/src/contracts.fl`](../compiler/src/contracts.fl#L931-L947) and [`compiler/src/specialize.fl`](../compiler/src/specialize.fl#L271) with separate rules for worker launch, blocking submission (checking transferable captures, transferable output `a` and submitting-thread-safe refusal cleanup), native-owner setup, stored actor handlers, reusable `select.map`/`select_map` transform closures, channel/reply payloads, generic instantiations and `flint/lookup`'s forwarded `key` worker callback (preserving the placement checks currently keyed on `lookup.exchange` at [`src/contracts.zig`](../src/contracts.zig#L100-L105) and [`compiler/src/contracts.fl`](../compiler/src/contracts.fl#L931) across the wrapper and private `drive` primitive), recorded in incremental interface fingerprints.
4. **Runtime object-kind discriminator, refcounted waiters and release outside runtime locks.** Do not dispatch custom finalizers on per-type constructor tags in [`src/runtime.c`](../src/runtime.c#L17-L49). Reserve an explicit runtime object-kind bit in `FlHeader` across both emitters (`FL_KIND_EXTERNAL`, indexing a small static runtime destructor table) for `Reply`, `Awaiter`, channel endpoints and actor/native-owner control blocks. Enforce [`DESIGN.md`](../DESIGN.md#L1676) and [`2208`](../DESIGN.md#L2208): detach owned payloads and **detached user-waiter notifications** under any scheduler, channel, reply or mailbox lock, release the lock, and run RC release hooks, destructors and detached user-waiter wakes only outside locks (internal state condition variables such as `owner->changed` or `Stopped` legitimately call `pthread_cond_signal`/`pthread_cond_broadcast` under their associated state mutex). Every parked user-waiter record (`FlReplyWaiter`, `FlChannelWaiter`, `FlSelectWaiter`) carries an atomic reference count: any notifier detaching a wake under a protecting lock **acquires a strong waiter reference before unlocking**, wakes the waiter outside the lock (acquiring only the waiter's own wake mutex/condvar), and releases that reference afterwards, so a waiter retiring through cancellation or another wake can never be freed underneath an in-flight notifier.
5. **Universal replacement-worker admission and reserved mandatory teardown.** Because [`src/pool.c`](../src/pool.c#L68-L118) allocates at most `width + 1` native stacks and cannot migrate live frames off a sleeping stack ([`DESIGN.md`](../DESIGN.md#L1663-L1670)), **every** potentially parking runtime operation on a native worker thread (including `task.blocking`, blocking channel/select/reply waits, `actor.send`/`send_within`/`call`/`try_call`/`await_ticket`, `actor.start_native`/`start_native_with_wake`, `supervisor.start`, `start_child_native`, `spawn_child` and `stop_child`) reserves a replacement execution worker from a bounded budget (`FLINT_MAX_WAIT_THREADS`, separate from CPU permits) *before* committing side effects or parking, refusing with a typed `WaitCapacityFull` error if exhausted and reacquiring a CPU permit fairly on resume. **Mandatory teardown and scope joins are never refused**: progress capacity for joining an already-admitted child, actor or supervisor is reserved at initial admission (alongside parent helping per [`DESIGN.md`](../DESIGN.md#L1674-L1680)). Once stackful fibres ([`DESIGN.md`](../DESIGN.md) §19) are enabled, fibre workers park their fibre instead of consuming a replacement OS thread.
6. **Ambient versus local cancellation.** Per [`DESIGN.md`](../DESIGN.md#L1571-L1575), inherited cancellation from an outer scope or deadline travels on a **non-catchable abnormal-return path** carrying the cancellation owner and primary cause, unwinding through cleanup and joins to the issuing boundary. Only explicit local operations (a local `with_timeout`, `actor.call` deadline or `select.CancelToken`) return catchable `Result` values.

## Phase 1: Complete unified task failures, heterogeneous groups, deadlines, racing and blocking offload

Flint already implements `task.scope`, `task.start`, `task.await`, `task.discard`, `task.map`, `task.map_limit`, `task.try_map`, `task.try_map_limit` and homogeneous list-returning `task.all` / `task.try_all` ([`src/task.fl`](../src/task.fl), [`src/parser.zig`](../src/parser.zig#L1407-L1432), [`compiler/src/expr.fl`](../compiler/src/expr.fl#L612-L617)).

### Complete `TaskFailure` migration, scope ownership ABI and heterogeneous fixed groups

Migrate all `flint/task` APIs consistently to [`DESIGN.md`](../DESIGN.md#L1475-L1569) and [`1770-1780`](../DESIGN.md#L1770-L1780):

- Replace `Failure(Int)` with `TaskFailure` (supporting both primary runtime failures and teardown-only failures) and replace generic `Failure(e)` with `TryTaskFailure(e)` (preserving both child error `e` and ordered `TeardownReport`s). Update the hardcoded `RuntimeFailure` alias in [`src/specialize.zig`](../src/specialize.zig#L685-L689) and [`compiler/src/headers.fl`](../compiler/src/headers.fl#L481-L484), **both** transfer checkers ([`src/contracts.zig`](../src/contracts.zig#L405-L408) and [`compiler/src/contracts.fl`](../compiler/src/contracts.fl#L578)) so every new `flint/task` ADT is recognized—including `TaskFailure`, `TryTaskFailure`, `RuntimeCause`, `TeardownReport`, `RaceOkFailure`, and `TimeoutOutcome(a)` (checked recursively so `TimeoutOutcome(a)` is transferable iff `a` is transferable)—and runtime failure box construction in **both** [`src/task_scope.c`](../src/task_scope.c#L22-L24), [`87-95`](../src/task_scope.c#L87-L95) and [`src/task_map.c`](../src/task_map.c#L7), [`61-69`](../src/task_map.c#L61-L69), [`101-126`](../src/task_map.c#L101-L126) (updating constructor tags, managed-field masks and `TeardownReport` list construction).
- Change `task.scope` from `fn(Scope) -> Result(a, Failure(Int))` ([`src/task.fl`](../src/task.fl#L145)) to `fn(Scope) -> a` returning `Result(a, TaskFailure)` ([`DESIGN.md`](../DESIGN.md#L1560)), and change `task.await` to return `a` directly ([`DESIGN.md`](../DESIGN.md#L1548-L1567)): on child runtime failure, admission refusal or ambient cancellation, `task.await` takes the **non-catchable abnormal failure path** without resuming ordinary code in the scope body; the enclosing `task.scope` reclaims any unconsumed handles, joins all children and returns `Error(TaskFailure)` (or propagates outer cancellation to the issuing boundary).
- **Revised checked abnormal-return, input-ownership and `task.scope` ABI.** Because the scope body and child tasks return arbitrary `a` (including raw unmanaged scalars with no reserved sentinel bit) and `task.await` / ambient cancellation exit abnormally without unwinding unchecked through C frames ([`DESIGN.md`](../DESIGN.md#L1569-L1575), [`1776-1780`](../DESIGN.md#L1776-L1780)), replace the bare single-`Word` runtime callback and scope ABI across [`src/task_scope.c`](../src/task_scope.c#L27-L95), [`src/task_map.c`](../src/task_map.c#L33-L120), [`src/task_abi.zig`](../src/task_abi.zig#L23-L35) and [`compiler/support.c`](../compiler/support.c#L39-L49) (`fl_task_scope_s` / `fl_task_scope_m`) with two explicit status enums—three-state internal `FlCallStatus { FL_CALL_OK = 0, FL_CALL_REFUSED = 1, FL_CALL_ABNORMAL = 2 }` ([`DESIGN.md`](../DESIGN.md#L2084-L2092)) and two-state runtime-facing `FlInvokeStatus { FL_OK = 0, FL_ABNORMAL = 1 }`—plus explicit four-state input/output ownership:
  1. **Checked runtime, intermediate calls and three-outcome entry (`DESIGN.md` §§17, 21):** Separate `@no_suspend` (promise not to park, [`DESIGN.md`](../DESIGN.md#L1920)) from checked failure/cancellation: direct scalar `Word` returns are permitted **only** when the compiler proves no recoverable failure path (e.g., proven bounded leaf with no loop cancellation check or checked stack admission) or when a documented adapter defers cancellation and guarantees non-refusing entry. Every other runtime-invoked apply adapter (`invoke_scope(closure, owner, Word *out_value) -> FlInvokeStatus`, `invoke_child(closure, Word *out_value) -> FlInvokeStatus`, `task.map`, `race`, `with_timeout`, `actor.on_stop`, `actor.start_native` `setup`, and `lookup.drive`'s `key` callback), the enclosing scope entry point `FlInvokeStatus fl_task_scope_run(Word body, FlScopeApply invoke, Word result_managed, Word *out_result)`, and intermediate checked Flint functions in both emitters propagate checked status along call and cleanup edges: on abnormal completion, run local Flint `@noescape` cleanups and return abnormally without writing `*out_value` or running normal continuations. Internally, checked call edges use three-state `FlCallStatus` (`FL_CALL_OK`, pre-entry refusal `FL_CALL_REFUSED`, post-entry failure `FL_CALL_ABNORMAL`): each runtime-invoked callback enters through a **non-refusing entry shim** that accepts input ownership upon `Entered` and translates `FlCallStatus` into two-state `FlInvokeStatus` (so `FL_CALL_REFUSED` can never cross into runtime C code); on `FL_CALL_REFUSED`, the entry shim releases the prepared inputs exactly once and returns `FL_ABNORMAL` to the runtime (leaving `*out_value` untouched), whereas on `FL_CALL_ABNORMAL`, the callee has already cleaned up its own inputs before returning `FL_ABNORMAL`.
  2. **Four-state input/output ownership (`Unstarted | Entered | Completed | Abnormal`):** In both `src/task_scope.c` (replacing binary `child->ready`) and `src/task_map.c` (allocating per-slot state bytes whenever `input_managed || output_managed`, including infallible `String -> String` maps where input and output layouts match), transition each child/slot from `Unstarted` (runtime owns closure/item) to `Entered` (ownership transferred to the non-refusing entry shim immediately **before** invocation; no output exists yet), and then to `Completed` (callback returned `FL_OK` and initialized output; runtime owns output until moved out) or `Abnormal` (entry shim released inputs on `FL_CALL_REFUSED` or callee cleaned up inputs on `FL_CALL_ABNORMAL`; **neither** input nor output belongs to the runtime). Failure/join cleanup drops managed inputs only in `Unstarted` and managed outputs only in `Completed` (with `value_owned == true`), eliminating leaks and double-drops across all three call outcomes.
  3. **`task.await`:** `fl_task_await_run(Word handle, Word *out_value) -> FlInvokeStatus` moves `child->value` into `*out_value`, clears `child->value_owned = false` and returns `FL_OK` on normal child completion; on child failure, admission refusal or ambient cancellation it leaves `*out_value` untouched (never manufacturing a `Word`) and returns `FL_ABNORMAL`.
  4. **`fl_task_scope_run` outcomes:** Set `bool result_initialized = (invoke(body, owner, &result) == FL_OK)`—never inferring initialization from `result` or `fl_group_cancelled`—then always run `fl_group_join` and clean up children using the four-state rule above:
     - **Outer cancellation:** Drop `result` **only if** `result_initialized && result_managed`, leave `*out_result` untouched, and return `FL_ABNORMAL`.
     - **Scope-local runtime or mandatory teardown failure** (including late child failure after `body` returned normally): Drop `result` **only if** `result_initialized && result_managed`, write `Error(TaskFailure(...))` to `*out_result`, and return `FL_OK`.
     - **Complete success:** Write a fresh `Ok(result)` box (`fl_make(0, 1, result_managed, &result)`) to `*out_result` and return `FL_OK`.
- Migrate `task.all { ... }` and `task.try_all { ... }` in both compilers from homogeneous lists to typed heterogeneous tuples, and migrate all existing call sites, failure pattern matches, scope callbacks, doctests and C ABI fixtures across [`src/task.fl`](../src/task.fl), [`WRITING_FLINT.md`](../WRITING_FLINT.md), [`tests/task_scope.c`](../tests/task_scope.c#L12-L91), [`tests/tasks.py`](../tests/tasks.py#L77-L125) (separating `TaskFailure` and `TryTaskFailure(Int)` matchers and simplifying `await` bodies) and [`tests/generic_tasks.py`](../tests/generic_tasks.py#L90-L128) (removing `Failure(Int)` unification and updating `scoped` and `all`/`try_all` callers).

```flint
// Interface sketch for revised flint/task (replaces Failure(e) in src/task.fl)

pub type TeardownReport {
  TeardownReport(
    child_index: Int,
    resource: String,
    operation: String,
    domain: String,
    code: Int,
  )
}

pub type RuntimeCause {
  TaskInvalidConcurrency(Int)
  TaskInvalidTimeout(Int)
  TaskLaunchFailed
  TaskWaitCapacityFull
  TaskSupervisorEscalated(String)
  TaskChildRuntimeFailed(Int)
}

// Supports both primary runtime causes and teardown-only failures
// (when primary is None and teardown is non-empty, per DESIGN §18).
pub type TaskFailure {
  TaskFailure(primary: Option(RuntimeCause), teardown: List(TeardownReport))
}

pub type RuntimeFailure = TaskFailure

pub type TryTaskFailure(e) {
  TryChildFailed(error: e, teardown: List(TeardownReport))
  TryRuntimeFailed(TaskFailure)
}

pub type RaceOkFailure(e) {
  AllBranchesFailed(errors: List(e), teardown: List(TeardownReport))
  RaceRuntimeFailure(TaskFailure)
}

pub type TimeoutOutcome(a) {
  Completed(a)
  TimedOut
}

// Migrated core signatures (DESIGN §17):
// await returns `a` on normal child completion; child runtime failure or
// ambient cancellation takes the abnormal failure path to the enclosing scope.
pub fn scope(body: fn(Scope) -> a) -> Result(a, TaskFailure)
pub fn start(owner: Scope, work: fn() -> a) -> Handle(a)
pub fn await(child: Handle(a)) -> a
@no_suspend pub fn discard(child: Handle(a)) -> Nil

pub fn map(items: List(a), work: fn(a) -> b) -> Result(List(b), TaskFailure)
pub fn map_limit(
  items: List(a),
  work: fn(a) -> b,
  concurrency concurrency: Int,
) -> Result(List(b), TaskFailure)
pub fn try_map(
  items: List(a),
  work: fn(a) -> Result(b, e),
) -> Result(List(b), TryTaskFailure(e))
pub fn try_map_limit(
  items: List(a),
  work: fn(a) -> Result(b, e),
  concurrency concurrency: Int,
) -> Result(List(b), TryTaskFailure(e))

// Fixed heterogeneous blocks (compiler-lowered):
//   task.all { e1, e2, ... }     -> Result(#(t1, t2, ...), TaskFailure)
//   task.try_all { e1, e2, ... } -> Result(#(t1, t2, ...), TryTaskFailure(e))

// Independent child sub-groups per branch so cancelling the loser never
// invalidates the winner's group. Mandatory teardown failure in either branch
// overrides a normal winner or local TimedOut.
pub fn race(first: fn() -> a, second: fn() -> a) -> Result(a, TaskFailure)

// An application Error(e) on one branch does not cancel the other; if both
// return Error(e), AllBranchesFailed preserves errors in branch order.
pub fn race_ok(
  first: fn() -> Result(a, e),
  second: fn() -> Result(a, e),
) -> Result(a, RaceOkFailure(e))

// Monotonic deadline inheritance (DESIGN §17): outer deadlines win on ties.
// Negative ms returns Error(TaskFailure(Some(TaskInvalidTimeout(ms)), [])).
// Outer cancellation arriving before or during cleanup bypasses TimedOut.
pub fn with_timeout(
  within ms: Int,
  body: fn() -> a,
) -> Result(TimeoutOutcome(a), TaskFailure)

@no_suspend pub fn is_cancelled() -> Bool
pub fn yield() -> Nil

// Checked bridge from worker-safe code to the bounded blocking thread pool.
// Captures and output `a` must be transferable; captures must also be safe to
// drop on the submitting thread if admission fails before transfer.
pub fn blocking(work: @native_only @no_suspend fn() -> a) -> Result(a, TaskFailure)
```

Two runtime services back Phase 1:

1. **Cross-worker poller/timer service over shared `reactor.o`.** Extend [`src/reactor.h`](../src/reactor.h#L26) with `fl_loop_timer_at(FlLoop *, unsigned slot, int64_t deadline_ns)` (where `0` cancels, and `fl_loop_wait` computes overflow-safe ceiling milliseconds—either clamping `left` to `(int64_t)INT_MAX * Millisecond` *before* adding `Millisecond - 1`, or computing `left / Millisecond + (left % Millisecond != 0)` with an `INT_MAX` clamp—and loops while `deadline_ns > now_ns`, eliminating both 32-bit `int` narrowing for delays > 24.8 days and signed 64-bit overflow near `INT64_MAX`). Start one poller thread on demand (Linux `epoll`) with a mutex-protected submission queue, `eventfd` wakeups, dynamically allocated generation-checked timer tokens with live references, and checked 64-bit `Int` millisecond-to-nanosecond conversion (rejecting negative durations with `TaskInvalidTimeout`). Retirement waits for any active poller reference to release before freeing the timer record.
2. **Bounded blocking pool alongside [`src/pool.c`](../src/pool.c).** Cap blocking threads, queued jobs and retained bytes separately from CPU permits; reserve completion and mandatory cleanup records at admission; use replacement-worker admission before parking and reacquire the CPU permit fairly on return; release captures once on the submitting thread on pre-transfer refusal; and enforce [`DESIGN.md`](../DESIGN.md#L1734-L1739) for any C callback re-entering Flint (check runtime handle and admission, never wait for a CPU permit inside C, and return the library's error code on refusal).

**Release check:** Wire `reactor.o` and new concurrency objects into [`build.zig`](../build.zig#L32-L50), [`src/foreign.zig`](../src/foreign.zig#L303), [`src/compiler.zig`](../src/compiler.zig#L318-L325), [`src/task_abi.zig`](../src/task_abi.zig#L19-L51), [`compiler/src/intrinsic.fl`](../compiler/src/intrinsic.fl#L180-L192), [`compiler/src/link.fl`](../compiler/src/link.fl#L67-L72) and [`compiler/support.c`](../compiler/support.c#L39-L49). Test layout parity for every new failure variant (`TaskFailure`, `RuntimeCause`, `TeardownReport`, `TryTaskFailure`, `RaceOkFailure`) on both compilers; test recursive transferability of `TimeoutOutcome(a)` (positive nested-task test for transferable `a` and negative test for non-transferable `a`); test scalar (`Int`/`Bool`), managed (`String`/`List`) and nested `Result` `task.scope` bodies including late child failure after the body returns, abnormal `task.await` exits propagating through intermediate Flint helpers, indirect `@no_suspend` callbacks with managed captures refused before entry (`FL_CALL_REFUSED`) vs. failing after entry (`FL_CALL_ABNORMAL`) verifying single-drop ownership and untouched outputs, and ASan cancellation-after-entry tests for both a managed-capture `task.start` closure and an infallible `String -> String` `task.map` (including updated [`tests/task_scope.c`](../tests/task_scope.c#L12-L91)); test migrated `task_map.c`, mixed-type `all`/`try_all`, `race_ok`, `DESIGN.md` §17's inner-expiry/outer-expiry-during-cleanup matrix, > `INT_MAX` ms, near-`INT64_MAX` and negative timer tests, timer expiry racing deregistration and slot reuse, `task.blocking` rejected-capture / rejected-result / cancelled-after-C-entry tests, and `DESIGN.md` §18's single-worker gated-writer test with the blocking pool open and full.

## Phase 2: Add bounded channels, two-endpoint reply cells and single-arbiter selection

### Bounded direction-typed MPMC channels and two-endpoint `ReplyCell`s

`flint/channel` provides **direction-typed MPMC channels** where both `Sender(a)` and `Receiver(a)` are shareable handles whose operations serialize under the channel lock (enforcing send/receive direction statically without requiring a single-task-ID receiver lease). `bounded_with_limits` caps buffered slots (`capacity >= 0`) and parked waiter count (`max_waiters >= 0`; `bounded` uses a finite default `max_waiters = 1024`), rejecting `capacity == 0 && max_waiters == 0` with `InvalidWaiterLimit(0)` because an unbuffered rendezvous channel requires at least one parked peer (for `capacity > 0` with `max_waiters == 0`, blocking waits return `*WaitersFull` immediately while non-blocking `try_send`/`try_receive` work normally). Channel-local waiter-limit exhaustion (`*WaitersFull`) is kept distinct from global replacement-worker exhaustion (`*WaitCapacityFull`). Capping slots and waiters bounds queue structure and waiter count, not total retained bytes of arbitrary immutable object graphs.

Close and cycle semantics are explicit:

- `close_sender` / `close_receiver` marks that side closed for **every** alias immediately; dropping the last `Sender` alias closes the send side once buffered items drain, and dropping the last `Receiver` alias closes the receive side and detaches/disposes all unread buffered items outside locks.
- Because [`src/runtime.c`](../src/runtime.c#L86-L122) has no cycle collector, standalone channels whose buffered messages retain their own `Receiver` (or mutually retain each other's `Receiver`s) will not self-reclaim after external aliases disappear; callers must close such channels deterministically (e.g., via a `Scope` or `use` wrapper) or avoid cyclic endpoint payloads. Scoped actors break address cycles deterministically during shutdown (Phase 3).

```flint
// Interface sketch for flint/channel

pub opaque type Sender(a)
pub opaque type Receiver(a)

// Two distinct FL_KIND_EXTERNAL endpoint objects sharing one internal cell:
//   FlReplyCell { lock, producer_refs, consumer_refs, producer_state, consumer_state, value, waiter }
// See the FlReplyCell state-transition table below for exact transitions.
pub opaque type Reply(a)
pub opaque type Awaiter(a)

pub type CapacityError {
  InvalidCapacity(Int)
  InvalidWaiterLimit(Int)
}

pub type SendError(a) {
  SendClosed(a)
  SendWaitersFull(a)
  SendWaitCapacityFull(a)
}

pub type TimedSendError(a) {
  TimedSendWaitersFull(a)
  TimedSendClosed(a)
  TimedSendTimeout(a)
  TimedSendWaitCapacityFull(a)
  TimedSendInvalidTimeout(a, Int)
}

pub type TrySendError(a) {
  TrySendFull(a)
  TrySendClosed(a)
}

pub type ReceiveError {
  ReceiveClosed
  ReceiveWaitersFull
  ReceiveWaitCapacityFull
}

pub type TryReceiveError {
  TryReceiveEmpty
  TryReceiveClosed
}

pub type ReplyError {
  ReplyTimedOut
  ReplyAbandoned
  ReplyCancelled
  ReplyAlreadyAwaited
  ReplyInvalidTimeout(Int)
  ReplyWaitCapacityFull
}

pub type RespondError(a) {
  AlreadySettled(a)
  ReplyReceiverGone(a)
}

@no_suspend pub fn bounded(
  capacity capacity: Int,
) -> Result(#(Sender(a), Receiver(a)), CapacityError)

@no_suspend pub fn bounded_with_limits(
  capacity capacity: Int,
  max_waiters max_waiters: Int,
) -> Result(#(Sender(a), Receiver(a)), CapacityError)

@no_suspend pub fn close_sender(tx: Sender(a)) -> Nil
@no_suspend pub fn close_receiver(rx: Receiver(a)) -> Nil

pub fn send(to tx: Sender(a), value value: a) -> Result(Nil, SendError(a))
pub fn send_within(
  to tx: Sender(a),
  value value: a,
  within ms: Int,
) -> Result(Nil, TimedSendError(a))
@no_suspend pub fn try_send(to tx: Sender(a), value value: a) -> Result(Nil, TrySendError(a))

pub fn receive(from rx: Receiver(a)) -> Result(a, ReceiveError)
@no_suspend pub fn try_receive(from rx: Receiver(a)) -> Result(a, TryReceiveError)

// Single-transition reply pair (shared protocol with actor.Ticket).
@no_suspend pub fn oneshot() -> #(Reply(a), Awaiter(a))
@no_suspend pub fn respond(to reply: Reply(a), value value: a) -> Result(Nil, RespondError(a))
@no_suspend pub fn abandon(reply: Reply(a)) -> Nil
pub fn await_reply(from wait: Awaiter(a), within ms: Int) -> Result(a, ReplyError)
@no_suspend pub fn cancel_awaiter(wait: Awaiter(a)) -> Nil
```

#### Shared `FlReplyCell` state-transition protocol (`Reply`/`Awaiter` and `actor.Ticket`)

Every operation below runs under `cell->lock`; payload drops and waiter wakes occur **after unlocking** `cell->lock` ([`DESIGN.md`](../DESIGN.md#L1569), [`1776-1780`](../DESIGN.md#L1776-L1780)). Each parked waiter `w` is reference-counted: any transition that wakes `w` **acquires a strong reference to `w` under `cell->lock`**, releases `cell->lock`, signals `w` outside `cell->lock` (under `w`'s own wake lock), and drops that reference afterwards so `w` can never be freed while a detached notification is in flight. `producer_state` is `Pending | Answered(v) | Abandoned`; `consumer_state` is `Unclaimed | Waiting(w) | Consumed | Cancelled`. The cell is freed when `producer_refs == 0 && consumer_refs == 0` and no waiter holds a cell reference.

| Operation | Prior `(producer_state, consumer_state)` | Next `(producer_state, consumer_state)` | Return / effect | Payload owner & wake |
| --- | --- | --- | --- | --- |
| `respond(v)` | `(Pending, Unclaimed)` | `(Answered(v), Unclaimed)` | `Ok(Nil)` | Cell owns `v`; no wake |
| `respond(v)` | `(Pending, Waiting(w))` | `(Answered, Consumed)` | `Ok(Nil)` | `v` moved to `w->result`; wake `w` with `Ok(v)` after unlock |
| `respond(v)` | `(Pending, Cancelled)` | `(Abandoned, Cancelled)` | `Error(ReplyReceiverGone(v))` | Caller retains `v`; no wake |
| `respond(v)` | `(Answered \| Abandoned, any)` | Unchanged | `Error(AlreadySettled(v))` | Caller retains `v`; no wake |
| `abandon` / last `Reply` drop | `(Pending, Unclaimed \| Cancelled \| Consumed)` | `(Abandoned, unchanged)` | `Nil` | None |
| `abandon` / last `Reply` drop | `(Pending, Waiting(w))` | `(Abandoned, Consumed)` | `Nil` | Wake `w` with `Error(ReplyAbandoned)` after unlock |
| `abandon` / last `Reply` drop | `(Answered \| Abandoned, any)` | Unchanged | `Nil` | None |
| `try_take` (`Ticket`) | `(Pending, Unclaimed)` | Unchanged (`Unclaimed`) | `Error(TicketPending)` | None (claim stays `Unclaimed`) |
| `try_take` (`Ticket`) | `(Answered(v), Unclaimed)` | `(Answered, Consumed)` | `Ok(v)` | Caller owns `v` (detached from cell) |
| `try_take` (`Ticket`) | `(Abandoned, Unclaimed)` | `(Abandoned, Consumed)` | `Error(TicketAbandoned)` | None |
| `try_take` (`Ticket`) | `(any, Waiting(_) \| Consumed)` | Unchanged | `Error(TicketAlreadyTaken)` | Cannot steal from active `Waiting` alias |
| `try_take` (`Ticket`) | `(any, Cancelled)` | Unchanged | `Error(TicketCancelled)` | None |
| `await_reply` / `await_ticket` (`ms < 0`) | `(any, any)` | Unchanged | `Error(ReplyInvalidTimeout(ms))` | Pre-registration refusal preserves `Unclaimed` |
| `await_reply` / `await_ticket` (park needed, wait cap full) | `(Pending, Unclaimed)` | Unchanged (`Unclaimed`) | `Error(ReplyWaitCapacityFull)` | Pre-registration refusal preserves `Unclaimed` |
| `await_reply` / `await_ticket` (`ms >= 0`) | `(Answered(v), Unclaimed)` | `(Answered, Consumed)` | `Ok(v)` | Caller owns `v` (no wait capacity needed) |
| `await_reply` / `await_ticket` (`ms >= 0`) | `(Abandoned, Unclaimed)` | `(Abandoned, Consumed)` | `Error(ReplyAbandoned)` | None |
| `await_reply` / `await_ticket` (`ms == 0`) | `(Pending, Unclaimed)` | `(Pending, Cancelled)` | `Error(ReplyTimedOut)` | Claim permanently retired (no late linger) |
| `await_reply` / `await_ticket` (`ms > 0`) | `(Pending, Unclaimed)` | `(Pending, Waiting(w))` | Parks until wake | See timeout / cancel / respond rows |
| `await_reply` / `await_ticket` | `(any, Waiting(_) \| Consumed)` | Unchanged | `Error(ReplyAlreadyAwaited)` | None |
| `await_reply` / `await_ticket` | `(any, Cancelled)` | Unchanged | `Error(ReplyCancelled)` | None |
| Local timeout fires while parked | `(Pending, Waiting(w))` | `(Pending, Cancelled)` | `w` returns `Error(ReplyTimedOut)` | Claim permanently retired; later `respond` sees `ReplyReceiverGone` |
| Ambient cancel fires while parked | `(Pending, Waiting(w))` | `(Pending, Cancelled)` | `w` unwinds on abnormal cancel path | Claim permanently retired; if `respond` already committed `Ok(v)` before cancel, `w` drops `v` once outside lock and unwinds |
| `cancel_awaiter` / `cancel_ticket` / last consumer drop | `(Answered(v), Unclaimed)` | `(Answered, Cancelled)` | `Nil` | Detach `v` under lock; drop `v` once outside lock |
| `cancel_awaiter` / `cancel_ticket` / last consumer drop | `(Pending \| Abandoned, Unclaimed)` | `(unchanged, Cancelled)` | `Nil` | None |
| `cancel_awaiter` / `cancel_ticket` / last consumer drop | `(Pending, Waiting(w))` | `(Pending, Cancelled)` | `Nil` | Wake `w` with `Error(ReplyCancelled)` after unlock |
| `cancel_awaiter` / `cancel_ticket` / last consumer drop | `(any, Consumed \| Cancelled)` | Unchanged | `Nil` | None |

### Single-arbiter atomic selection (`flint/select`)

```flint
// Interface sketch for flint/select

pub opaque type Event(a)
pub opaque type Selector(a)
pub opaque type CancelToken

pub type SelectError {
  EmptySelection
  AllClosed
  SelectTimedOut
  SelectInvalidTimeout(Int)
  SelectSelfRendezvous
  SelectWaitersFull
  SelectWaitCapacityFull
}

// Event(a) is a reusable immutable description, never an active registration.
// Payloads in on_send must be shareable immutable data, and transform closures
// in map / select_map follow the stored-callback capture rules (transferable /
// shareable captures only; no lexical scope or loan captures). Losing branches
// never send their payload. Each choose/wait call allocates fresh timer and
// channel registrations at synchronization entry so concurrent reuses of
// after(ms) get independent monotonic deadlines.
pub fn on_receive(from rx: channel.Receiver(a)) -> Event(a)
pub fn on_send(to tx: channel.Sender(a), value value: a) -> Event(Nil)
pub fn after(ms: Int) -> Event(Nil)
pub fn on_token(token: CancelToken) -> Event(Nil)

@no_suspend pub fn new_token() -> CancelToken
@no_suspend pub fn cancel_token(token: CancelToken) -> Nil

pub fn map(event: Event(a), with transform: fn(a) -> b) -> Event(b)
pub fn choose(events: List(Event(a))) -> Result(a, SelectError)

pub fn new() -> Selector(a)
pub fn select(selector: Selector(a), event: Event(a)) -> Selector(a)
pub fn select_map(
  selector: Selector(b),
  event: Event(a),
  mapping f: fn(a) -> b,
) -> Selector(b)
pub fn wait(from selector: Selector(a)) -> Result(a, SelectError)
pub fn wait_within(from selector: Selector(a), within ms: Int) -> Result(a, SelectError)
```

Selection and channel synchronization protocol:

1. **Strict `fl_select_arb_lock -> channel_lock` lock ordering (no lock-bypass fast path in v1).** One shared arbitration mutex (`fl_select_arb_lock`) serializes all selection probe/registration/commit transitions (`Armed -> Committed | Cancelled`), two-party unbuffered (`capacity: 0`) rendezvous commits, timer expiry commits, local/ambient cancellation checks, **and** every ordinary channel operation (`send`, `try_send`, `receive`, `try_receive`, `close_sender`, `close_receiver`) that modifies channel readiness or closure. Every operation acquires `fl_select_arb_lock` **before** any `channel_lock` and never acquires locks in the reverse order. Omitting any `selector_count == 0` lock-bypass optimization in the first implementation makes the probe-to-registration interval atomic with respect to ordinary senders, receivers and closes, eliminating probe-to-registration lost wakeups ([`DESIGN.md`](../DESIGN.md#L1639), [`1880-1883`](../DESIGN.md#L1880-L1883)). (Any future fast-path optimization requires publishing selector interest before probing or re-probing atomically during registration, gated on benchmarks showing arbiter contention.)
2. **Validation, `AllClosed` detection and two-party commit.** At synchronization entry, reject empty lists (`EmptySelection`), negative `after`/`wait_within` durations (`SelectInvalidTimeout`), and self-rendezvous where the same unbuffered channel appears as both `on_send` and `on_receive` (`SelectSelfRendezvous`). Under `fl_select_arb_lock`, check `on_token` (observing already-cancelled tokens immediately), probe channels in pseudo-random start order, and count `open_branches`. Distinguish explicit `after(ms)` / `on_token` branches from `wait_within(..., within: ms)`'s wait deadline: if `open_branches == 0` and the selector contains no explicit `after` or `on_token` branch, both `wait` and `wait_within` return `Error(AllClosed)` immediately without parking or waiting for `ms`. On an unbuffered rendezvous with a waiting peer selector, validate **both** records are `Armed` before changing either, transfer the payload once and mark both `Committed` (acquiring a strong reference to the peer waiter before releasing the lock to signal it). After probing ready branches and applying `AllClosed`, if an `after(0)` branch is present commit it immediately without parking, and if `wait_within`'s deadline is already expired (`within: 0`) return `Error(SelectTimedOut)` immediately regardless of channel count (so a selector with only `after(1000)` or an uncancelled `on_token` never parks or consumes replacement-worker capacity for `wait_within(..., within: 0)`).
3. **Remembered-wake park handshake, aggregate waiter limits, unlock-before-drain retirement.** If nothing is ready, aggregate the required waiter count per distinct open channel (so repeated same-direction branches on one channel reserve their combined slot count) and verify `ch->waiters + needed_on_ch <= ch->max_waiters` for every distinct channel before registering any branch (failing cleanly with `SelectWaitersFull` if any channel would overflow), and reserve bounded replacement-worker admission (failing with `SelectWaitCapacityFull` before registering if full). Register wait entries on all open channels and arm any timer with a fresh deadline (holding a strong reference to the refcounted `FlSelectWaiter`), then loop **`while (waiter->state == Armed && !ambient_cancelled) pthread_cond_wait(&waiter->cond, &fl_select_arb_lock)`**—holding `fl_select_arb_lock` continuously from initial probe through registration and into `pthread_cond_wait` so neither probe-to-registration nor registration-to-sleep wakes can be lost. Every selector makes **at most one terminal transition** (`Armed -> Committed | Cancelled | AllClosed`) under `fl_select_arb_lock`. When a channel closes under `fl_select_arb_lock`, decrement `open_branches` on its waiting selectors; if `open_branches == 0` and no explicit `after`/`on_token` branch remains, commit `AllClosed` and wake `waiter` (holding a strong waiter reference if signalling outside the lock). On wake, unlink all losing channel registrations and mark any armed timer token detached **under `fl_select_arb_lock`**, then **release `fl_select_arb_lock` before draining remaining external timer/notifier references** (`waiter->refcount == 1`), so an in-flight timer callback acquiring `fl_select_arb_lock` immediately sees `waiter->state != Armed`, releases the arbiter, decrements `waiter->refcount` and unblocks the drain without deadlocking. Run `map` transforms **after commit and outside all locks**.
4. **Transaction commit versus ambient cancellation.** Ambient cancellation arriving *before* commit marks `Cancelled`, removes all registrations with no transfer and unwinds. Ambient cancellation arriving *after* a committed transfer never rolls back FIFO ordering; it disposes any newly received value once, skips `map` and normal continuation, and propagates through cleanup to the issuing boundary ([`DESIGN.md`](../DESIGN.md#L1571), [`1882-1883`](../DESIGN.md#L1882-L1883)).

**Release check:** Run deterministic pause-after-probe/before-registration tests (ordinary send, receive and close racing a selector), pause-between-validation-and-commit tests (two-party unbuffered rendezvous racing timer expiry and cancellation), pause-after-unlock/before-signal notifier tests (notifier racing waiter cancellation and retirement), pause-before-arbiter timer-drain tests (timer callback racing channel win and reference drain without deadlock), repeated same-direction branch aggregate `max_waiters` tests, `AllClosed` on `wait` and `wait_within` (both at entry and on final channel closure while parked) versus live `after` branches, zero-duration `wait_within(..., within: 0)` on timer-only (`after(1000)`) and token-only (`on_token`) selectors (including with exhausted replacement-worker capacity), self-rendezvous rejection, `capacity == 0 && max_waiters == 0` rejection, `SelectWaitersFull` vs `SelectWaitCapacityFull` distinction, `after(0)` and negative-timeout checks, every `FlReplyCell` transition (including `respond` after timeout/cancel returning `ReplyReceiverGone`, `try_take` against `Waiting` returning `TicketAlreadyTaken`, `cancel_ticket` disposing an uncollected `Answered` value, pre-registration refusal preserving `Unclaimed` and last-producer `Reply` abandonment on unread channel close), a more-waiters-than-stacks producer test, and ThreadSanitizer runs on both compilers.

## Phase 3: Add resumable scoped actors and compiler-recognized native owners

### Persistent-ticket actor scheduling with shutdown-safe publication

Idle actors hold **no OS thread or worker stack**. Each actor owns a persistent, scope-owned scheduling ticket (`FlActorRunner`, preallocated at `actor.start` / `actor.start_server`) and a single shared FIFO mailbox (so `send` and `call` commit in strict FIFO order relative to each other). Under the actor's single mailbox/state lock:

- **Enqueue:** Reject if state is `Stopping` or `Stopped`. Append the item (`Msg(msg)` or internal `Call(req, reply_cell)` envelope). If state is `Idle`, atomically transition `Idle -> Scheduled` **and increment `ticket_in_flight`** under the mailbox lock; after releasing the lock, push `FlActorRunner` onto the scheduler's non-owner ready queue (never calling `fl_group_start` from a non-owner sender).
- **One-envelope-at-a-time drain turn (single lock acquisition per item):** A worker pops `FlActorRunner`, acquires the mailbox lock once at turn entry, and loops while `processed < 32` (holding the mailbox lock at the top of each iteration):
  1. If `state == Stopping`, branch immediately to the **common runner stopping epilogue** below (never dequeuing).
  2. If the mailbox is empty, transition `Running -> Idle` (or `Scheduled -> Idle`), decrement `ticket_in_flight`, unlock and exit the turn.
  3. Pop **exactly one** active envelope from the mailbox head (never prefetching a batch), transition/keep `state = Running` and **unlock** the mailbox lock. Every remaining unread item stays in the mailbox under the lock and remains immediately visible to shutdown.
  4. Execute **only that single handler** outside the lock. For a non-terminal `Reply(s, rep)`, immediately settle the exclusively owned active envelope **still outside the mailbox lock** via `FlReplyCell` (so `mailbox_lock` is never nested around `cell->lock` or reply wakes). For terminal `ReplyAndStop(s, rep)`, keep `rep` pending until step 5 closes admission under the mailbox lock (so a caller observing the final reply can never enqueue a follow-up request before admission closes).
  5. **Reacquire** the mailbox lock and increment `processed`. If the handler returned a terminal action (`Stop`, `StopError`, `ReplyAndStop`, `FailAndStop`), exited abnormally, **or** `state == Stopping` (set externally while the handler ran), branch immediately to the **common runner stopping epilogue** below (which closes admission first before unlocking to settle `ReplyAndStop`'s `rep` or `FailAndStop`/abnormal's `Abandoned` envelope alongside any detached unread work). Otherwise continue directly to step 1 while still holding the mailbox lock (never re-acquiring an already-held lock).
  6. If the loop ends at `processed == 32` with `state != Stopping`: if items remain, transition `Running -> Scheduled` (keeping `ticket_in_flight == 1`), unlock and re-enqueue `FlActorRunner`; if empty, transition `Running -> Idle`, decrement `ticket_in_flight` and unlock.
- **No lost wakeups and no shutdown-vs-publication race:** Because `ticket_in_flight` counts unpublished tickets as outstanding runner references, teardown waits until `ticket_in_flight == 0` before retiring the actor—even if shutdown runs between releasing the mailbox lock and pushing the ticket.

### Distinct one-way and server builders (compile-time handler safety)

```flint
// Interface sketch for flint/actor

pub opaque type ReceiverBuilder(state, msg, err)
pub opaque type ServerBuilder(state, msg, req, rep, err)
pub opaque type Mailbox(msg)
pub opaque type Address(msg, req, rep)
pub opaque type Ticket(rep)

pub type Next(state, err) {
  Continue(state)
  Stop(state)
  StopError(state, err)
}

pub type CallNext(state, rep, err) {
  Reply(state, rep)
  ReplyAndStop(state, rep)
  FailAndStop(state, err)
}

pub type SendError(msg) {
  SendStopped(msg)
  SendWaitersFull(msg)
  SendWaitCapacityFull(msg)
  SendSelfDeadlock(msg)
  SendRestarting(msg)
}

pub type TimedSendError(msg) {
  TimedSendMailboxFull(msg)
  TimedSendStopped(msg)
  TimedSendTimeout(msg)
  TimedSendInvalidTimeout(msg, Int)
  TimedSendSelfDeadlock(msg)
  TimedSendWaitCapacityFull(msg)
  TimedSendRestarting(msg)
}

pub type TrySendError(msg) {
  TrySendMailboxFull(msg)
  TrySendStopped(msg)
  TrySendRestarting(msg)
}

pub type CallError {
  CallTimeout
  CallInvalidTimeout(Int)
  CallStopped
  CallMailboxFull
  CallSelfDeadlock
  CallWaitCapacityFull
  CallRestarting
}

pub type SubmitError(req) {
  SubmitMailboxFull(req)
  SubmitStopped(req)
  SubmitRestarting(req)
}

// Distinct from channel.TryReceiveError so try_take distinguishes pending,
// abandoned, cancelled and already-taken ticket aliases cleanly.
pub type TicketTryError {
  TicketPending
  TicketAbandoned
  TicketCancelled
  TicketAlreadyTaken
}

pub type StartError(err) {
  InitFailed(err)
  SetupDidNotDispatch
  AdmissionFailed
  StartWaitCapacityFull
  InvalidMailboxConfig(Int, Int)
}

// One-way actor builder (always has on_message)
@no_suspend pub fn receiver(
  initial: state,
  on_message handler: fn(state, msg) -> Next(state, err),
) -> ReceiverBuilder(state, msg, err)
@no_suspend pub fn receiver_mailbox(
  builder: ReceiverBuilder(state, msg, err),
  capacity capacity: Int,
  max_waiters max_waiters: Int,
) -> ReceiverBuilder(state, msg, err)
@no_suspend pub fn receiver_on_stop(
  builder: ReceiverBuilder(state, msg, err),
  cleanup: @no_suspend fn(Option(state)) -> Nil,
) -> ReceiverBuilder(state, msg, err)

// Request-reply actor builder (always has both on_message and on_call)
@no_suspend pub fn server(
  initial: state,
  on_message msg_handler: fn(state, msg) -> Next(state, err),
  on_call call_handler: fn(state, req) -> CallNext(state, rep, err),
) -> ServerBuilder(state, msg, req, rep, err)
@no_suspend pub fn server_mailbox(
  builder: ServerBuilder(state, msg, req, rep, err),
  capacity capacity: Int,
  max_waiters max_waiters: Int,
) -> ServerBuilder(state, msg, req, rep, err)
@no_suspend pub fn server_on_stop(
  builder: ServerBuilder(state, msg, req, rep, err),
  cleanup: @no_suspend fn(Option(state)) -> Nil,
) -> ServerBuilder(state, msg, req, rep, err)

// Compiler-recognized scoped launchers (positional builder before labelled scope).
pub fn start(
  builder: ReceiverBuilder(state, msg, err),
  in scope: task.Scope,
) -> Result(Mailbox(msg), StartError(err))

pub fn start_server(
  builder: ServerBuilder(state, msg, req, rep, err),
  in scope: task.Scope,
) -> Result(Address(msg, req, rep), StartError(err))

@no_suspend pub fn mailbox_of(addr: Address(msg, req, rep)) -> Mailbox(msg)

// External sends block on full mailbox (resolving actor ID after Name lookup
// to detect self-deadlock on direct, aliased and named self-addresses).
// Inside handlers, try_send and send_within are recommended by convention.
pub fn send(to box: Mailbox(msg), message msg: msg) -> Result(Nil, SendError(msg))
@no_suspend pub fn try_send(
  to box: Mailbox(msg),
  message msg: msg,
) -> Result(Nil, TrySendError(msg))
pub fn send_within(
  to box: Mailbox(msg),
  message msg: msg,
  within ms: Int,
) -> Result(Nil, TimedSendError(msg))

// Single absolute deadline covers BOTH timed admission and reply wait.
pub fn call(
  to addr: Address(msg, req, rep),
  request req: req,
  within ms: Int,
) -> Result(rep, CallError)
// Non-blocking admission, suspending reply wait (rejected in @no_suspend callbacks).
pub fn try_call(
  to addr: Address(msg, req, rep),
  request req: req,
  within ms: Int,
) -> Result(rep, CallError)

// Truly non-suspending async request submission for @no_suspend callbacks.
// try_take, await_ticket and cancel_ticket share one FlReplyCell.consumer_state lock.
@no_suspend pub fn submit(
  to addr: Address(msg, req, rep),
  request req: req,
) -> Result(Ticket(rep), SubmitError(req))
@no_suspend pub fn try_take(ticket: Ticket(rep)) -> Result(rep, TicketTryError)
pub fn await_ticket(ticket: Ticket(rep), within ms: Int) -> Result(rep, channel.ReplyError)
@no_suspend pub fn cancel_ticket(ticket: Ticket(rep)) -> Nil
```

Complete counter example matching migrated `task.scope(fn(scope) -> a)` (no redundant `Ok` wrapper):

```flint
import flint/actor.{type CallNext, type Next}
import flint/result
import flint/task

pub type CounterMsg {
  Add(amount: Int)
}

pub type CounterReq {
  Get
}

pub type CounterError {
  Start(actor.StartError(Nil))
  Send(actor.SendError(CounterMsg))
  Call(actor.CallError)
}

fn handle_msg(total: Int, msg: CounterMsg) -> Next(Int, Nil) {
  case msg {
    Add(amount) -> actor.Continue(total + amount)
  }
}

fn handle_call(total: Int, req: CounterReq) -> CallNext(Int, Int, Nil) {
  case req {
    Get -> actor.Reply(total, total)
  }
}

fn counter_builder() -> actor.ServerBuilder(Int, CounterMsg, CounterReq, Int, Nil) {
  actor.server(0, on_message: handle_msg, on_call: handle_call)
  |> actor.server_mailbox(capacity: 64, max_waiters: 256)
}

pub fn run_counter() -> Result(Result(Int, CounterError), task.TaskFailure) {
  use scope <- task.scope()
  let started = actor.start_server(counter_builder(), in: scope) |> result.map_error(Start)
  use counter <- result.try(started)
  let box = actor.mailbox_of(counter)
  use _ <- result.try(actor.send(to: box, message: Add(5)) |> result.map_error(Send))
  use _ <- result.try(actor.send(to: box, message: Add(7)) |> result.map_error(Send))
  actor.call(to: counter, request: Get, within: 1000) |> result.map_error(Call)
}
```

### Shutdown ordering, call linearization and Perceus reuse

1. **Six-step idempotent, ordered single-coordinator shutdown (unread callers wake immediately, unified runner epilogue, destructors finish before `Stopped`).** Triggered either by enclosing `Scope`/`ChildScope` teardown (external trigger) or by a handler returning `Stop`, `StopError`, `ReplyAndStop`, `FailAndStop`, or exiting abnormally without an external stop (all five are self-triggers):
   1. **Idempotent shutdown entry (under mailbox lock):** Dispatch strictly on the current actor `state`:
      - `Idle | Scheduled | Running`: transition `state = Stopping`, close admission, detach all blocked senders and **all unread queued items** into local lists (safe because the runner claims at most one active envelope at a time), and increment `teardown_prep_in_flight += 1` before unlocking (claimed **once**).
      - `Stopping`: do not repeat preparation; external callers proceed to step 4 (waiting on `Stopped`), and the active runner proceeds to its common epilogue in step 4.
      - `Stopped`: unlock and **return immediately** (idempotent no-op; a `Stopped` actor never re-enters `Stopping`).
   2. **Drain detached senders, unread callers and pending terminal active envelope (outside lock):** Release the mailbox lock immediately; if the runner is carrying a pending `ReplyAndStop` reply or `FailAndStop`/abnormal active envelope, settle it now via `FlReplyCell` (after admission is already closed in step 1); wake blocked senders with `SendStopped(msg)` (holding strong waiter references acquired under the lock) and dispose unread items, settling every detached internal `on_call` `ReplyCell` to `Abandoned` so queued callers wake with `Error(CallStopped)` without waiting on the active handler.
   3. **Signal active handler (external trigger) and finish prep:** If triggered externally while a handler is active, signal ambient cancellation to the actor's active execution context (on both normal scope shutdown and abnormal cancellation) so any active wait inside the handler unblocks promptly. Then reacquire the mailbox lock and decrement `teardown_prep_in_flight -= 1`.
   4. **Common runner stopping epilogue & ordered teardown gate:** Every runner exit on `Stopping`, a terminal return (`Stop`/`StopError`/`ReplyAndStop`/`FailAndStop`), or an independent abnormal handler exit executes one common epilogue under the mailbox lock: if it was the self-trigger that saw `Running`, it runs steps 1–2 (`teardown_prep_in_flight` incremented before unlocking, settling any pending terminal active envelope and detached unread work outside the lock, then decrementing `teardown_prep_in_flight` after reacquiring); if `state` was already `Stopping` (external trigger) and a pending `ReplyAndStop`/`FailAndStop`/abnormal envelope remains, it unlocks to settle that envelope outside the lock and reacquires. It then records final state/exit (if not already recorded), **decrements `ticket_in_flight` to `0` itself**, and checks the ordered gate `state == Stopping && ticket_in_flight == 0 && teardown_prep_in_flight == 0 && !shutdown_claimed`. Both the runner epilogue and any external trigger (after decrementing `teardown_prep_in_flight`) test this same gate under the mailbox lock: whichever thread satisfies all four conditions and atomically flips `shutdown_claimed = 0 -> 1` becomes the **sole teardown coordinator** for steps 5–6 (guaranteeing `on_stop` and `Stopped` can never run before steps 2–3 finish and the active ticket retires). Any external trigger that does not win `shutdown_claimed` waits on the internal `Stopped` condvar (returning immediately if `state == Stopped`); any runner that does not win simply unlocks and returns.
   5. **Checked `on_stop` invocation (never strands teardown or double-drops final state):** The sole teardown coordinator unlocks and invokes `on_stop` once with cancellation deferred through the ownership-aware non-refusing entry shim (`FlInvokeStatus`), transferring ownership of `Option(final_state)` (`Some(final_state)` if returned or `None` if aborted after consuming state) into the shim so neither pre-entry refusal (`FL_CALL_REFUSED`, dropped once by the shim) nor post-entry failure (`FL_CALL_ABNORMAL`, dropped once by `on_stop`) can ever be double-dropped by the coordinator. `on_stop` requires no mailbox slot and never waits on itself. If `on_stop` returns `FL_ABNORMAL`, the coordinator records that teardown failure on the enclosing scope or supervisor teardown record and **still runs step 6 unconditionally** ([`DESIGN.md`](../DESIGN.md#L1770-L1778)). Mandatory resources that must always finalize regardless of handler aborts live in an actor-lifetime `@noescape` wrapper (such as `start_native`'s setup).
   6. **Unconditional detached-state release BEFORE publishing `Stopped` ([`DESIGN.md`](../DESIGN.md#L1569), [`1770-1780`](../DESIGN.md#L1770-L1780)):** Regardless of `on_stop`'s `FlInvokeStatus`, under the mailbox lock detach remaining mailbox and control-block pointers into locals (leaving any escaped `Address`/`Mailbox` seeing closed admission, without re-dropping the `Option(final_state)` already transferred in step 5), **unlock and run all RC drops/destructors on detached state outside the lock**, and only **after** all destructors finish, reacquire the mailbox lock, publish `state = Stopped`, broadcast the internal `Stopped` condvar to any waiting scope/supervisor, and unlock. Only after `Stopped` is published does the coordinator propagate any recorded `on_stop` failure. Thus a waiting scope cannot resume while destructors run and can never be stranded by a failing `on_stop`.
2. **`actor.call` linearization.** One monotonic absolute deadline covers both timed mailbox admission and awaiting the internal `ReplyCell`. Timeout never retracts a committed request or undoes side effects, and a late reply after timeout or cancellation is discarded cleanly.
3. **Conditional Perceus in-place reuse.** Sequential handling makes exclusive state ownership common, not guaranteed; shared snapshots or returned references trigger copy-on-write automatically ([`DESIGN.md`](../DESIGN.md#L2270-L2273); Reinking et al. 2021), with synchronized atomic refcounts across worker handoffs ([`DESIGN.md`](../DESIGN.md#L2216-L2224)).

### Compiler-recognized thread-affine native owners (`actor.start_native`)

`actor.start_native` uses owner/request/loop-local loans (`NativeLoop`, `RequestCancel`, `WakeTarget` and reviewed native `NativeInterrupt`) plus owner-scoped generation-qualified `RequestId`s so reused queue slots or IDs from another owner can never cancel unrelated work:

```flint
// Interface sketch for thread-affine native owners (flint/actor)

pub opaque type NativeOwner(req, rep, err)
pub opaque type NativeLoop(req, rep, err)
pub opaque type RequestCancel
// Embeds { owner_id: u64, generation: u64 }; wraparound is refused cleanly.
pub opaque type RequestId
// Non-escaping borrowed wake notification derived from an enclosing @noescape
// FlLoop provider (must lexically enclose the target task.Scope).
pub opaque type WakeTarget
// Reviewed, non-escaping thread-safe C interrupt descriptor (`void (*)(void *)`
// + native context; never an arbitrary Flint closure and requires no CPU permit
// or runtime admission to invoke).
pub opaque type NativeInterrupt

// Explicit exit contract for native owner `setup` callbacks (DESIGN §18):
// separates pre-readiness startup errors from binding-translated mandatory
// teardown reports so the runtime never fabricates report fields from `err`,
// and makes an empty teardown-failure list structurally unrepresentable.
pub type NativeExit(err) {
  NativeExitedOk
  NativeSetupFailed(err)
  NativeTeardownFailed(
    first_report: task.TeardownReport,
    more_reports: List(task.TeardownReport),
    cause: Option(err),
  )
}

pub type DispatchOutcome(rep, err) {
  DispatchCompleted(rep)
  DispatchInterrupted
  DispatchFailed(err)
}

pub type Completion(rep, err) {
  Completion(id: RequestId, outcome: DispatchOutcome(rep, err))
}

pub type NativeSubmitError(req) {
  NativeQueueFull(req)
  NativeOwnerStopped(req)
}

// Compiler-recognized launchers: reserve the OS thread, mandatory teardown
// and a teardown-report accumulator before invoking setup (reserving
// replacement admission while awaiting readiness). Entering dispatch_loop or
// dispatch_loop_with_interrupt for the first time while `state == Starting`
// installs any NativeInterrupt, atomically transitions `Starting -> Live`,
// transfers join ownership to `scope` and signals readiness (`Ok`) before
// waiting for requests; a second dispatch call on the same NativeLoop is
// diagnosed statically where provable and is an idempotent runtime no-op
// (returning Nil without invoking handler or changing readiness/ownership)
// otherwise. The outer owner-thread C trampoline invokes `setup` through the
// checked non-refusing entry shim (`FlInvokeStatus`), publishes pre-readiness
// failure or terminal post-readiness status under `owner->lock` and returns
// without ever joining itself. After draining/merging teardown reports and
// joining any unsuccessful start (or after `Starting -> Live` transfers join
// ownership to `scope`), the launcher checks its inherited ambient cancellation
// context before committing any ordinary result, disposing any displaced owned
// result/handle and propagating `FL_ABNORMAL` so fallback code never runs under
// outer cancellation. Otherwise, before dispatch, `FL_ABNORMAL` returns
// AdmissionFailed; NativeSetupFailed(e) or NativeTeardownFailed(..., Some(e))
// returns InitFailed(e); and NativeExitedOk or NativeTeardownFailed(..., None)
// returns SetupDidNotDispatch, so every setup path that completes resolves
// readiness cleanly (subject to cooperative native execution; non-returning C
// calls cannot be forcibly preempted in-process).
pub fn start_native(
  init_arg: arg,
  capacity capacity: Int,
  setup setup: @native_only @no_suspend fn(arg, NativeLoop(req, rep, err)) -> NativeExit(err),
  in scope: task.Scope,
) -> Result(NativeOwner(req, rep, err), StartError(err))

// Variant binding a borrowed WakeTarget whose enclosing @noescape FlLoop
// outlives `scope`, so completion pushes signal that loop's eventfd safely.
pub fn start_native_with_wake(
  init_arg: arg,
  capacity capacity: Int,
  wake wake: WakeTarget,
  setup setup: @native_only @no_suspend fn(arg, NativeLoop(req, rep, err)) -> NativeExit(err),
  in scope: task.Scope,
) -> Result(NativeOwner(req, rep, err), StartError(err))

// Compiler-recognized owner-local loops: @noescape is on the handler parameter.
// RequestCancel is a non-escaping request-local loan valid only during handler.
@native_only @no_suspend
pub fn dispatch_loop(
  loop: NativeLoop(req, rep, err),
  @noescape handler: @native_only @no_suspend fn(req, RequestCancel) -> DispatchOutcome(rep, err),
) -> Nil

// Variant installing a reviewed thread-safe C NativeInterrupt BEFORE publishing
// startup readiness (positional parameters: `loop, interrupt, handler`).
// Shutdown invokes `interrupt` at most once from an independent context outside
// owner->lock without needing Flint re-entry or a CPU permit; ordinary
// per-request cancel_native_request NEVER invokes `interrupt`. Before returning
// to `setup`, dispatch_loop_with_interrupt unregisters and drains any in-flight
// interrupt call so its native provider always outlives the interrupt.
@native_only @no_suspend
pub fn dispatch_loop_with_interrupt(
  loop: NativeLoop(req, rep, err),
  interrupt: NativeInterrupt,
  @noescape handler: @native_only @no_suspend fn(req, RequestCancel) -> DispatchOutcome(rep, err),
) -> Nil

// Non-suspending async submission & completion collection matching src/owner.h:
// RequestId validates both owner_id and monotonic generation (mismatching
// owner_id is a no-op on cancel; generation wraparound returns
// NativeOwnerStopped). Completion credits stay charged against capacity until
// take_completed runs.
@no_suspend pub fn try_submit_native(
  to owner: NativeOwner(req, rep, err),
  request req: req,
) -> Result(RequestId, NativeSubmitError(req))

@no_suspend pub fn take_completed(
  from owner: NativeOwner(req, rep, err),
) -> Result(Completion(rep, err), channel.TryReceiveError)

@no_suspend pub fn cancel_native_request(
  on owner: NativeOwner(req, rep, err),
  id id: RequestId,
) -> Nil

@native_only @no_suspend
pub fn is_request_cancelled(cancel: RequestCancel) -> Bool
```

#### Native-owner post-readiness failure, single-joiner ownership and alias-safe retirement protocol

Per [`DESIGN.md`](../DESIGN.md#L1739), [`1770-1778`](../DESIGN.md#L1770-L1778), the `FL_KIND_EXTERNAL` `FlNativeOwner` control block (holding `lock`, `state: Starting | Live | Stopping | Closed`, `owner_id`, `queue`, `wake_fd`, `join_claimed`, a reserved `teardown_reports` accumulator and `refcount`) keeps `owner->lock` valid until the **last** `NativeOwner` alias reference drops (`refcount == 0`). Three distinct roles separate execution, startup and joining so the owner thread never joins itself and `pthread_join` runs **exactly once**:

- **Owner-thread trampoline** (runs on the owner OS thread): invokes `setup`, publishes pre-readiness failure (if dispatch never published `Live`) or terminal post-readiness status under `owner->lock`, signals the corresponding condvar (`ready_cond` / `exited_cond`), and **returns from the thread function**—never joining itself or freeing the control block.
- **Launcher** (`start_native` / `start_native_with_wake` / `start_child_native`, runs on the calling task): holds the exclusive join obligation until first dispatch entry atomically transitions `Starting -> Live` (handing join ownership to the enclosing `Scope`/`ChildScope`). On any pre-readiness failure or pre-dispatch cancellation, the launcher retains the sole join obligation, performs `pthread_join` and retires the control block without publishing a handle.
- **Single external teardown coordinator** (enclosing `Scope`/`ChildScope`, runs on an external thread): claims `join_claimed = 0 -> 1` under `owner->lock` and holds an internal lifetime reference through retirement and detached-payload disposal; any concurrent external shutdown request sees `join_claimed == 1` and waits on `retired == 1` (`retired_cond`) instead of initiating a second join.

Every external accessor (`try_submit_native`, `take_completed`, `cancel_native_request`) validates `state` under `owner->lock` and never retains raw pointers into `queue` after unlocking:

1. **Startup, atomic `Starting -> Live` dispatch handoff, teardown-report accumulator and pre-readiness failure:** At admission, allocate a reserved `owner->teardown_reports` accumulator (each entry tagged with an internal monotonic occurrence ID so deduplication never collapses independent failures with identical public fields, per [`DESIGN.md`](../DESIGN.md#L1772-L1774)) accessible to `@noescape` provider cleanup on both normal (`FL_OK`) and abnormal (`FL_ABNORMAL`) unwind paths. The owner-thread trampoline invokes `setup` through the checked non-refusing entry shim (`FlInvokeStatus invoke_setup(closure, arg, loop, Word *out_exit)`):
   - **Successful readiness handoff (shared by `dispatch_loop` and `dispatch_loop_with_interrupt`):** Under `owner->lock`:
     - If `dispatch_entered != 0` (a second dispatch call on the same `NativeLoop`), treat re-entry as an **idempotent runtime no-op** (diagnosed statically where provable): return `Nil` immediately without invoking `handler` or changing readiness, state or join ownership.
     - If `state != Starting` (e.g., cancellation already flipped `Starting -> Stopping` before dispatch entry), do **not** publish a `NativeOwner` handle or transfer join ownership; return `Nil` immediately so `setup` unwinds cleanly and the trampoline resolves unsuccessful startup for the launcher.
     - Otherwise (`dispatch_entered == 0 && state == Starting`): set `dispatch_entered = 1`, install any `NativeInterrupt` registration **before** publication, atomically transition `state = Live`, transfer join ownership from the launcher to the enclosing `Scope`/`ChildScope`, and signal `ready_cond` **before** waiting for requests.
   - **Pre-readiness `FL_ABNORMAL` (before `Starting -> Live`):** Inspect `FlInvokeStatus` before reading `*out_exit`; leave `*out_exit` unread, publish pre-readiness failure under `owner->lock`, signal `ready_cond`, and return from the owner thread. The **launcher** drains `owner->teardown_reports`, performs the sole `pthread_join`, retires the control block, publishes no `NativeOwner` handle, and passes candidate local result `Error(AdmissionFailed)` to the common launcher completion check below.
   - **Pre-readiness `FL_OK` (before `Starting -> Live`):** Publish the `NativeExit(err)` result under `owner->lock`, signal `ready_cond`, and return from the owner thread. The **launcher** merges `owner->teardown_reports` with any reports in `NativeTeardownFailed(first, rest, cause)` **exactly once** by internal occurrence ID (preserving distinct failures with identical public fields), forwards them to the enclosing scope/supervisor, performs the sole `pthread_join`, retires the control block, publishes no handle, and passes candidate local result `Error(InitFailed(err))` (for `NativeSetupFailed(err)` or `NativeTeardownFailed(..., Some(err))`) or `Error(SetupDidNotDispatch)` (for `NativeExitedOk` or `NativeTeardownFailed(..., None)`) to the common launcher completion check below.
   - **Common launcher ambient-cancellation check (`DESIGN.md` §§17–18):** Under the enclosing scope/cancellation synchronization that linearizes incoming ambient cancellation against result commitment ([`DESIGN.md`](../DESIGN.md#L1776)), the launcher checks its inherited ambient cancellation context before committing **any** startup result to ordinary Flint code (constructing the public `Ok(...)` / `Error(...)` return value only after the check succeeds, or disposing the complete staged result once outside locks if already constructed):
     - On an **unsuccessful start**, if ambient cancellation is pending at that linearization point (whether cancellation arrived before dispatch, during `setup`, or during the launcher's mandatory join), preserve the primary cause and all forwarded teardown reports, release the synchronization lock, dispose any displaced owned `err` payload (or complete staged `Error(StartError)` value) exactly once outside locks, leave `*out_result` uninitialized, and return `FL_ABNORMAL` (never returning a catchable `SetupDidNotDispatch`, `InitFailed` or `AdmissionFailed` to fallback or starter code). Otherwise write the `Error(StartError)` to `*out_result` and return `FL_OK`.
     - On a **successful `Starting -> Live` handoff**, if ambient cancellation is pending at that linearization point (before the launcher commits its success value), leave the already-transferred join obligation and any registered `ChildScope` `primary_id` with the enclosing `Scope`/`ChildScope` (so scope unwinding shuts down and joins the owner exactly once), release the synchronization lock, dispose the complete staged success value if already constructed (or release every unconsumed staged handle reference without double-dropping fields consumed by a constructed tuple) exactly once outside locks, leave `*out_result` uninitialized, and return `FL_ABNORMAL`. Otherwise write the launcher's declared success value to `*out_result`—`Ok(owner)` for `actor.start_native` / `actor.start_native_with_wake`, or `Ok(#(owner, child_handle))` for `supervisor.start_child_native`—and return `FL_OK`.
2. **Close admission — external shutdown vs. independent owner-side dispatch exit (under `owner->lock`):**
   - **External shutdown trigger** (enclosing `Scope`/`ChildScope` teardown or cancellation): if `state == Starting`, set `state = Stopping` (preventing a racing dispatch entry from publishing `Live`); if `state == Live`, transition `state = Stopping`, close admission (`try_submit_native` immediately returns `NativeOwnerStopped(req)`), mark active and queued requests cancelled, capture any registered `NativeInterrupt` with an in-flight reference (`interrupt_in_flight += 1`), signal the internal `owner->changed` condvar, and unlock `owner->lock`.
   - **Independent owner-side dispatch exit** (the owner exits `dispatch_loop*` on its own while `state == Live`): transition `state = Stopping`, close admission, mark queued requests cancelled, and **unregister `NativeInterrupt` without acquiring a new `interrupt_in_flight` reference**, then unlock `owner->lock`.
3. **Invoke reviewed `NativeInterrupt` (external shutdown only):** If step 2's external trigger acquired an `interrupt_in_flight` reference, the external teardown coordinator invokes the registered C `NativeInterrupt` **at most once** outside `owner->lock` (requiring no Flint execution, CPU permit or runtime admission), then reacquires `owner->lock`, decrements `interrupt_in_flight -= 1` and signals `interrupt_drained_cond` when `interrupt_in_flight == 0`. Ordinary per-request `cancel_native_request` never triggers `NativeInterrupt`, and an independent owner-side exit never acquires an interrupt reference.
4. **Finish active C work, drain existing interrupt references and unwind `@noescape` providers:** On the owner thread, any active C call observes cancellation via a pure native atomic flag (e.g., `sqlite3_progress_handler` reading the active slot's atomic cancel flag, never an unchecked Flint re-entry from C), finalizes its C handles and returns from the handler. Before returning to `setup`, `dispatch_loop_with_interrupt` unregisters `NativeInterrupt` under `owner->lock` (if not already unregistered) and waits on `interrupt_drained_cond` **only** until `interrupt_in_flight == 0` (which is already `0` on an uncontested independent owner exit, so the owner never deadlocks waiting for an unnotified coordinator) so the enclosing provider (`sqlite.with_connection_teardown` / gate fixture) always outlives any in-flight interrupt ([`DESIGN.md`](../DESIGN.md#L1778)). `setup` then unwinds through its `@noescape` providers on either the normal or abnormal path, resolving all dependent resource obligations (e.g., finalizing all statements before `sqlite3_close`) and recording any foreign close error into `owner->teardown_reports` (with a fresh internal occurrence ID) or `NativeTeardownFailed(first, rest, cause)` at the binding boundary ([`DESIGN.md`](../DESIGN.md#L1772-L1774)).
5. **Post-readiness trampoline publication & coordinator outcome reporting (non-recursive during teardown):** After `setup` finishes, the **owner-thread trampoline** records the checked outcome (`FL_ABNORMAL` without reading `*out_exit`, or `FL_OK` with `NativeExit(err)`) under `owner->lock`, marks `exited = 1`, notifies the enclosing scope/supervisor unconditionally whenever `join_claimed == 0` (covering independent owner exits that already set `state = Stopping`), signals `exited_cond`, and **returns from the OS thread** (never joining itself). The **sole external teardown coordinator** (claiming `join_claimed = 0 -> 1` under `owner->lock`) collects the outcome after step 6's join:
   - On `FL_ABNORMAL`: leave `*out_exit` unread, drain `owner->teardown_reports` (preserving every independent cleanup report alongside the abnormal exit), and record `TaskChildRuntimeFailed(child_index)` plus those reports on `task.Scope` (or an independent recoverable exit / non-recursive teardown record on `supervisor.ChildScope`).
   - On `FL_OK` under `task.Scope`: merge `owner->teardown_reports` with `[first, ..rest]` from `NativeTeardownFailed(first, rest, _)` exactly once by internal occurrence ID (preserving independent failures with identical public fields) and append to the enclosing scope's `TeardownReport` list (turning an otherwise successful scope into `Error(TaskFailure(None, reports))`); an unexpected post-readiness `NativeSetupFailed(_)` is recorded as `TaskChildRuntimeFailed(child_index)` using the enclosing scope's integer `child_index` (never converting generic `err` into an `Int`).
   - On `FL_OK` under `supervisor.ChildScope`: if the exit occurred **independently while live**, merge and record any teardown reports (by occurrence ID) and apply `RestartPolicy` and strategy rules to the typed exit (`err` / teardown failure). If the exit occurred **during** an intentional `stop_child`, collateral sibling stop, startup/partial-restart rollback or enclosing `Scope` shutdown/cancellation, merge and record any `TeardownReport`s on the teardown/escalation record and **never initiate another restart or recursive rollback**.
6. **Single mandatory thread join (external coordinator only):** The sole external coordinator (holding `join_claimed == 1` and an internal lifetime reference) performs the single mandatory `pthread_join` (reserved at initial admission; never refused by wait capacity). Concurrent shutdown callers seeing `join_claimed == 1` wait on `retired == 1` (`retired_cond`) under `owner->lock` and never call `pthread_join`.
7. **Lock-protected `Closed` detachment, outside-lock disposal and `retired` broadcast:** Because escaped `NativeOwner` aliases on other tasks can still call `take_completed`, `try_submit_native` or `cancel_native_request` after the owner thread joins, the sole coordinator **reacquires `owner->lock`**, atomically transitions `state = Closed`, detaches all uncollected completions, remaining queued requests, the queue buffer pointer (`owner->queue = NULL`) and the borrowed wake descriptor (`owner->wake_fd = -1`) into local variables, and unlocks `owner->lock`. Only **after** `state == Closed` is published under `owner->lock` (excluding all concurrent external accessors), the coordinator disposes detached payloads and frees the detached queue buffer outside `owner->lock` ([`DESIGN.md`](../DESIGN.md#L1776-L1780)). Once all disposal finishes, it reacquires `owner->lock`, sets `retired = 1`, broadcasts the internal `retired_cond` condvar to any waiting concurrent shutdown callers, unlocks `owner->lock` and releases its internal lifetime reference. Escaped `NativeOwner` aliases thereafter observe `state == Closed` under `owner->lock` (`NativeOwnerStopped(req)`, `TryReceiveClosed`, or cancel no-op); the `FL_KIND_EXTERNAL` destructor destroys `owner->lock` and frees the control block only when `refcount == 0`.

**Concrete [`examples/lookup`](../examples/lookup/src/main.fl) scope-to-C bridge.** Replace [`src/owner.c`](../src/owner.c)'s hand-written SQLite thread loop without bypassing the Flint API or double-owning `FlLoop`:

1. **Compiler, checked `key` adapter wiring & `sqlite3_close` binding support:**
   - Move special intrinsic handling in [`src/specialize.zig`](../src/specialize.zig#L811-L822), [`src/sema.zig`](../src/sema.zig#L1309-L1313) and [`compiler/src/intrinsic.fl`](../compiler/src/intrinsic.fl#L31) from public `lookup.exchange` to a private `@native_only` primitive in [`src/lookup.fl`](../src/lookup.fl): `drive(loop, held, regular, requests, cancel_index, key)`. Retain `fl_invoke_map` as the dedicated lookup-callback entry point across **all four** existing sites in lockstep—updating [`src/task.fl`](../src/task.fl#L195)'s helper signature to `@no_suspend fn(Int) -> Int`, keeping `fl_invoke_map` in [`src/llvm_backend.zig`](../src/llvm_backend.zig#L14-L23)'s runtime reachability roots, migrating [`src/lookup.c`](../src/lookup.c#L50-L59) and [`compiler/support.c`](../compiler/support.c#L9-L15) to the checked `FlInvokeStatus` adapter—and preserve the worker-callback placement checks for `key` across both `lookup.exchange` and `drive` in [`src/contracts.zig`](../src/contracts.zig#L100-L105) and [`compiler/src/contracts.fl`](../compiler/src/contracts.fl#L931). Replace the Boolean `ready` flag in [`src/lookup.c`](../src/lookup.c#L146-L173) with a three-state enum (`READY_PENDING = 0`, `READY_OK = 1`, `READY_FAILED = 2`) plus an exchange-wide atomic `convert_failed` flag across **both** readiness consumers (held request at lines 146–149 and regular requests at lines 160–173): inside `convert`, if `fl_invoke_map` returns `FL_ABNORMAL`, set `convert_failed = 1`, publish `READY_FAILED` **and write to the loop's `eventfd` (`wake_fd`)**; `advance()` checks `convert_failed` at entry before stopping at any earlier `READY_PENDING` regular request (so a later failing conversion is never hidden behind an earlier pending conversion), and both consumers verify `READY_OK` before reading `id`.
   - In [`src/foreign.zig`](../src/foreign.zig#L249-L263) and the self-hosted loader, importing `flint/lookup` automatically loads the embedded `sqlite` module and its C adapters alongside the existing `[c.sqlite]` validation.
   - Extend [`src/sqlite.c`](../src/sqlite.c#L87-L90) and [`src/sqlite.fl`](../src/sqlite.fl#L38-L93) with an owner-ready connection provider (`sqlite.with_connection_teardown` / raw-code close helper) that **retains `sqlite3_close`** (never switching to `sqlite3_close_v2`, so unfinalized statements or handles fail with `SQLITE_BUSY` instead of leaving a zombie connection). On a genuine `SQLITE_BUSY`, retain native ownership of the still-live `sqlite3 *` handle (rather than dropping it as [`src/sqlite.c`](../src/sqlite.c#L87-L90) does today) until outstanding dependencies are finalized and `sqlite3_close` is retried to completion. Capture the raw numeric `sqlite3_close` return code (`resource: "sqlite.connection"`, `operation: "close"`, `domain: "sqlite"`, `code: rc`) before converting to `CleanupFailed(String)`, preserve **both** an independent body/setup error `cause: Some(err)` and the close `TeardownReport` instead of `finish` dropping the cleanup error when the body already failed, and record the close `TeardownReport` into `owner->teardown_reports` when unwinding on the abnormal (`FL_ABNORMAL`) path ([`DESIGN.md`](../DESIGN.md#L1772-L1774)).
   - Adapt [`tests/sqlite.c`](../tests/sqlite.c#L20-L46), [`70-77`](../tests/sqlite.c#L70-L77) (wired into [`build.zig`](../build.zig#L144-L162)) with an **owner-aware interposer mode** alongside the existing serial mode: keep `assert(gettid() == getpid())` for existing serial SQLite tests, and in owner mode record the opening `tid` per `sqlite3 *` connection, assert that all operations and `sqlite3_close` on that connection run on its recorded owner thread, isolate injection/trace state per thread/connection so concurrent SQLite owners never race or misattribute injected errors, and allow a deliberately staged genuine-`SQLITE_BUSY` test where a live statement is finalized and `sqlite3_close` is retried to `SQLITE_OK`.
2. **Loop ownership outside `task.scope`:** Public `lookup.exchange(requests, cancel_index, key)` becomes an ordinary Flint function in `src/lookup.fl`. It opens a private `@noescape` `with_lookup_loop` provider *outside* `task.scope` that owns the actual `FlLoop` (`fl_loop_new` / `fl_loop_free`, owning both `epoll` and `eventfd` per [`src/reactor.c`](../src/reactor.c#L27-L60)) and yields both the borrowed `Loop` handle and its borrowed `actor.WakeTarget` (wrapping `fl_loop_wake_fd(loop)`).
3. **Scoped SQLite owners with reviewed `NativeInterrupt`:** Inside `task.scope`, `lookup.exchange` starts both SQLite owners via `actor.start_native_with_wake(..., wake: wake_target, in: scope)`. Each owner's `setup` opens `:memory:` SQLite inside `sqlite.with_connection_teardown` (producing `NativeTeardownFailed(report, [], Some(err))` if setup failed AND close failed, `NativeTeardownFailed(report, [], None)` on close-only failure, or recording `report` in `owner->teardown_reports` on abnormal unwind), installs the gated SQLite C test fixture yielding a borrowed `gate_interrupt: actor.NativeInterrupt`, and calls `actor.dispatch_loop_with_interrupt(loop, gate_interrupt, run_query)` (positional arguments matching the declaration)—where `gate_interrupt` is a thread-safe C callback setting the fixture's stopping flag and signalling its condvar on owner shutdown (including partial-init and driver-error unwinds), while ordinary per-request `cancel_native_request` sets only the slot's atomic cancel flag polled natively by `sqlite3_progress_handler` (never opening the gate or re-entering Flint).
4. **Borrowed-loop C driver, `tests/owner.c` migration and error translation:** `lookup.exchange` calls private `drive(loop, held, regular, requests, cancel_index, key)` backed by `fl_lookup_drive` in [`src/lookup.c`](../src/lookup.c). `fl_lookup_drive` borrows `loop` (never creating or freeing `FlLoop`) and drives both `NativeOwner`s through thin C adapters (`fl_native_owner_try_submit`, `take_completed`, `cancel`, plus the SQLite fixture's `entered`/`release`/`live` hooks). When `fl_lookup_drive` returns (normally or on error), the inner `task.scope` shuts down (invoking `gate_interrupt` before join and draining it before `sqlite.with_connection_teardown` closes), joins both `NativeOwner`s and retires their handles under `owner->lock` strictly before `with_lookup_loop` calls `fl_loop_free`. `lookup.exchange` translates startup, driver and scope `TaskFailure` errors to `Error(Nil)`, preserving its exact public `Result(Report, Nil)` contract. Migrate [`tests/owner.c`](../tests/owner.c#L26-L60) ([`build.zig`](../build.zig#L144-L152)) to exercise the new `FlNativeOwner` runtime before retiring `src/owner.c`.

**Release check:** Test shutdown paused between mailbox unlock and ticket publication (initial enqueue and requeue); test external scope shutdown during item 1 of a full 32-item mailbox (items 2..32 wake immediately with `CallStopped` and never execute), external scope shutdown racing a handler returning `Continue` / `Reply` / abnormal exit (verifying ticket retirement and that `on_stop` never starts before unread-call abandonment finishes), a self-stopping handler (`Stop`/`ReplyAndStop`) racing concurrent external scope shutdown (`on_stop` runs once, no deadlock), a self-stopped actor remaining in its enclosing scope until a much later scope exit (verifying idempotent `Stopped` no-op and that state destructors finish before `Stopped` is broadcast), `ReplyAndStop` closing admission before the caller observes the final reply, and `on_stop` refused pre-entry (`FL_CALL_REFUSED`) vs. failing post-entry (`FL_CALL_ABNORMAL`) with concurrent external shutdown and managed final state (verifying `Stopped` always publishes and final state is dropped once); run an isolated exclusive-state Perceus reuse benchmark plus shared-snapshot controls; verify shared FIFO order on the counter (`12` under contention), direct/aliased/named self-deadlock detection, negative contract rejection of `try_call` inside `@no_suspend` callbacks and escaping `NativeLoop`/`RequestCancel`/`WakeTarget`/`NativeInterrupt`, deterministic native-owner pre-readiness `setup` refusal (`FL_ABNORMAL` resolved by trampoline and joined once by launcher), cancellation racing `Starting -> Live` dispatch entry (covering `NativeExitedOk`, typed `NativeSetupFailed`, cancellation during the launcher's mandatory join, and post-`Live` pre-resume cancellation across both `actor.start_native*` and `supervisor.start_child_native`, asserting **no ordinary fallback or starter continuation executes**, the enclosing `Scope` or partially initialized `ChildScope` reaps the owner exactly once, and ASan reports zero leaked `NativeOwner`, `ChildHandle` or tuple references), duplicate `dispatch_loop*` re-entry idempotent no-op, independent `dispatch_loop_with_interrupt` exit with a registered `NativeInterrupt` and no concurrent scope shutdown (verifying bounded supervisor notification, join and retirement), post-readiness abnormal owner exit racing external scope shutdown (asserting exactly one `pthread_join` and one retirement), two independent failures with identical public `TeardownReport` fields (verifying occurrence-ID preservation without code-based deduplication), both two-error SQLite paths **after a successful `sqlite3_open`**—(a) typed setup error + injected `sqlite3_close` `SQLITE_IOERR` and (b) checked abnormal `FL_ABNORMAL` failure/cancellation + injected `sqlite3_close` `SQLITE_IOERR`—verifying both the primary error/cancellation and numeric SQLite `TeardownReport` survive via the owner-aware [`tests/sqlite.c`](../tests/sqlite.c#L20-L77) interposer, a separate controlled genuine-`SQLITE_BUSY` recovery test (live statement retained, finalized and retried to `SQLITE_OK`), post-readiness `NativeTeardownFailed` propagation as `TeardownReport` / non-recursive supervisor teardown, concurrent `take_completed`/`cancel_native_request`/`try_submit_native` on escaped `NativeOwner` aliases racing scope shutdown under TSan/ASan, zero ASan leaks on mutually referencing actors, migrated [`tests/owner.c`](../tests/owner.c#L26-L60), a lookup-only compile/link/run test on both compilers with no other reachable `task.map` call, conversion-failure injection on **both** the held request and a later regular request while holding an earlier regular conversion pending (observing `fl_lookup_drive` wake and enter its abort/cancellation path **before** releasing the held conversion, then releasing it to verify the mandatory CPU group join completes cleanly without reading an uninitialized ID), and full [`examples/lookup`](../examples/lookup/src/main.fl) parity (`retries > 0`, `ok=9 cancelled=1 live_statements=0`, gated callbacks, an **injected driver failure immediately after SQLite gate entry** verifying deadlock-free join and `live_statements == 0`, and measured finalization latency).

## Phase 4: Pair OTP supervision trees with supervisor-owned child generations

[`src/pool.c`](../src/pool.c#L137-L164) cancels a `FlGroup` on admission refusal or explicit `fl_group_cancel`, while [`DESIGN.md`](../DESIGN.md#L1556-L1569) specifies that runtime child failures cancel sibling tasks inside an ordinary group. To support `OneForOne` restarts without cancelling siblings, `flint/supervisor` gives every child generation its own **supervisor-owned `ChildScope`** with distinct **init**, **live**, **teardown** and **reap** phases.

Each `ChildScope` stores **exactly one designated primary child identity** (`primary_id: Option(ActorId)`): `start_child_receiver`, `start_child_server` and `start_child_native` reject a second primary launch on the same `ChildScope` with `AdmissionFailed`, return a typed `ChildHandle(err)` directly tied to that launched actor's error type (no phantom `server_handle` projection), and validate on starter return that the returned `ChildHandle(err)` (and direct `Address` for `named_worker` / `start_factory`) matches that `ChildScope`'s `primary_id` and is not an indirect `Name` slot address. On any starter error or validation failure, the supervisor tears down and joins the partially initialized `ChildScope` immediately.

```flint
// Interface sketch for flint/supervisor

pub opaque type Name(msg, req, rep)
pub opaque type ChildScope
pub opaque type ChildHandle(err)
pub opaque type ChildSpec(err)
pub opaque type Builder(err)
pub opaque type Factory(arg, msg, req, rep, err)
// Embeds { factory_id: u64, generation: u64 }; mismatching factory_id returns
// FactoryChildNotFound and generation wraparound returns FactoryAdmissionFailed.
pub opaque type FactoryChildId

pub type Strategy {
  OneForOne
  RestForOne
  OneForAll
}

pub type RestartPolicy {
  Permanent
  Transient
  Temporary
}

pub type SupStartError(err) {
  SupChildStartFailed(child_index: Int, cause: actor.StartError(err))
  SupAdmissionFailed
  SupWaitCapacityFull
  SupInvalidConfig(String)
  DuplicateName(String)
}

pub type FactoryError(err) {
  FactoryFull
  FactoryStopped
  FactoryChildNotFound
  FactoryChildStartFailed(actor.StartError(err))
  FactoryAdmissionFailed
  FactoryWaitCapacityFull
}

// Fresh typed runtime identity (label is diagnostic only; never a global
// stringly-typed registry key).
@no_suspend pub fn new_name(label: String) -> Name(msg, req, rep)
@no_suspend pub fn address(name: Name(msg, req, rep)) -> actor.Address(msg, req, rep)

@no_suspend pub fn new(strategy: Strategy) -> Builder(err)
@no_suspend pub fn max_restarts(
  builder: Builder(err),
  count count: Int,
  within_ms ms: Int,
) -> Builder(err)
@no_suspend pub fn backoff(
  builder: Builder(err),
  initial_ms initial: Int,
  max_ms max: Int,
) -> Builder(err)

// Compiler-recognized single-primary starters for ChildScope (no phantom
// handle projections; Address and ChildHandle(err) are bound together).
pub fn start_child_receiver(
  builder: actor.ReceiverBuilder(state, msg, err),
  in scope: ChildScope,
) -> Result(ChildHandle(err), actor.StartError(err))

pub fn start_child_server(
  builder: actor.ServerBuilder(state, msg, req, rep, err),
  in scope: ChildScope,
) -> Result(#(actor.Address(msg, req, rep), ChildHandle(err)), actor.StartError(err))

pub fn start_child_native(
  init_arg: arg,
  capacity capacity: Int,
  setup setup: @native_only @no_suspend fn(arg, actor.NativeLoop(req, rep, err)) -> actor.NativeExit(err),
  in scope: ChildScope,
) -> Result(#(actor.NativeOwner(req, rep, err), ChildHandle(err)), actor.StartError(err))

// Compiler-recognized scope binders (arg 0 / arg 1 callback, param 0 is
// ChildScope). Callbacks return actor.StartError(err) directly so starters
// compose with zero manual error conversion.
@no_suspend pub fn worker(
  start: fn(ChildScope) -> Result(ChildHandle(err), actor.StartError(err)),
) -> ChildSpec(err)

// Explicitly binds Name(msg, req, rep) to the newly started direct Address
// verified against ChildScope's primary_id. Rejects duplicate live bindings
// with DuplicateName and rejects indirect Name addresses.
@no_suspend pub fn named_worker(
  name: Name(msg, req, rep),
  start: fn(ChildScope) -> Result(#(actor.Address(msg, req, rep), ChildHandle(err)), actor.StartError(err)),
) -> ChildSpec(err)

@no_suspend pub fn restart(spec: ChildSpec(err), policy: RestartPolicy) -> ChildSpec(err)
@no_suspend pub fn add(builder: Builder(err), child: ChildSpec(err)) -> Builder(err)

// Compiler-recognized scoped launchers (positional before labelled scope).
// Validates max_restarts >= 0, within_ms > 0, backoff bounds and max_children >= 1.
pub fn start(
  builder: Builder(err),
  in scope: task.Scope,
) -> Result(Nil, SupStartError(err))

// Dynamic child template (callback arg 0, param 0 is ChildScope, param 1 is
// ordinary transferable arg). Keeps typed err in Factory.
pub fn start_factory(
  template: fn(ChildScope, arg) -> Result(#(actor.Address(msg, req, rep), ChildHandle(err)), actor.StartError(err)),
  max_children max: Int,
  in scope: task.Scope,
) -> Result(Factory(arg, msg, req, rep, err), SupStartError(err))

pub fn spawn_child(
  in factory: Factory(arg, msg, req, rep, err),
  arg arg: arg,
) -> Result(#(FactoryChildId, actor.Address(msg, req, rep)), FactoryError(err))

// Marks the child IntentionalStop before teardown so its exit never restarts
// or consumes restart budget.
pub fn stop_child(
  in factory: Factory(arg, msg, req, rep, err),
  child id: FactoryChildId,
) -> Result(Nil, FactoryError(err))
```

### Restart policy matrix, strategy execution, generation rebinding and fault boundary

| Child outcome | `Permanent` | `Transient` | `Temporary` |
| --- | --- | --- | --- |
| Initial tree startup failure | Roll back children *k−1..1* in reverse order; return `SupChildStartFailed(k, cause)` (no restart loop) | Same | Same |
| Normal exit (`Stop` / `ReplyAndStop`) | Eligible for strategy restart (counts against `max_restarts`, backoff applied) | Not eligible; reap `ChildScope` | Not eligible; reap `ChildScope` |
| Recoverable error (`StopError` / `FailAndStop`), independent post-readiness `NativeExit` error/teardown failure, or verified-cleanup stack refusal | Eligible for strategy restart | Eligible for strategy restart | Not eligible; reap `ChildScope` |
| Intentional `stop_child` (including any teardown report recorded during stop) | Never restarts; record teardown reports without triggering restarts; does not count against `max_restarts`; reap `ChildScope` | Same | Same |
| Enclosing `Scope` shutdown, cancellation, collateral stop or rollback (including teardown reports during teardown) | Suppress all restarts; record teardown reports without triggering recursive rollback; stop live children in reverse start order and join | Same | Same |

| Strategy | Affected sibling set on eligible exit of child *i* | Stop / restart ordering, `Temporary` handling and budget accounting |
| --- | --- | --- |
| `OneForOne` | Child *i* only | Reap child *i*, apply backoff, restart child *i* (counts as **1** restart event against `max_restarts` within `within_ms`). On replacement initialization failure, record the failed attempt against `max_restarts` and retry after backoff until intensity is exceeded. |
| `RestForOne` | Children *i..n* (child *i* and all children started after it) | Stop live children *n..i* in reverse order and join; drop any stopped `Temporary` siblings without restarting them; apply backoff; restart eligible children *i..n* in forward order (entire batch counts as **1** restart event). |
| `OneForAll` | All children *1..n* | Stop live children *n..1* in reverse order and join; drop any stopped `Temporary` siblings without restarting them; apply backoff; restart eligible children *1..n* in forward order (entire batch counts as **1** restart event). |

- **Partial-restart rollback and escalation (all strategies).** During any restart batch (`OneForOne`, `RestForOne` or `OneForAll`), record an ordered list `started_replacements` of every replacement generation that finishes initialization in that batch. If any replacement fails initialization, stop and join **exactly `started_replacements` in reverse order** (regardless of strategy or the originally failed child index *i*—empty for `OneForOne`, children already restarted in *i..j−1* for `RestForOne`, or children already restarted in *1..j−1* for `OneForAll`), record the failed attempt against `max_restarts`, and retry the batch after backoff. Once restarts exceed `max_restarts` within `within_ms`, stop all remaining live children in reverse order, cancel any pending backoff timers, join every `ChildScope` and escalate `TaskSupervisorEscalated(label)` on the enclosing scope's abnormal failure path.
- **Generation-checked `Name` admission.** Each `Name` owns a slot `{ generation: u64, refcount, state: Starting | Live | Restarting | Closed, target }` with strict lock ordering **`slot_lock -> mailbox_lock`** (never reversed). Admission validates `slot.generation == expected_gen` at the **actual enqueue commit** (including when a resumed waiter retries). On restart, the supervisor closes and retires generation `g`, drains and joins `g`, initializes `g + 1`, and publishes `g + 1` only after initialization succeeds (refusing wraparound on the 64-bit generation counter). Sends/calls arriving while `Restarting` return `SendRestarting` / `TrySendRestarting` / `CallRestarting` without replaying committed old-generation requests.
- **Honest native fault boundary.** Supervision recovers only from typed actor exits, initialization failures, post-readiness native-owner teardown errors and checked stack-capacity refusals where complete cleanup is verified ([`DESIGN.md`](../DESIGN.md#L2069-L2076)). Guard-page faults, arbitrary native-thread exhaustion, memory corruption and C undefined behaviour remain process-fatal. Hard OS-process supervision is separate future work: [`src/process.fl`](../src/process.fl#L38-L71) currently provides only synchronous `run` and image-replacing `exec`.

**Release check:** Exercise `OneForOne` (including replacement-init failure retry and escalation), `RestForOne` (including normal exit of a `Permanent` child and collateral `Temporary` exclusion), `OneForAll` (including replacement failure on child *j > 1* verifying rollback of all `started_replacements` back through child 1), initial startup rollback, intensity escalation, backoff cancellation during parent shutdown, duplicate `Name` and indirect-address rejection, single-primary `ChildScope` enforcement, separate builder-module vs. launcher-module `task_rights` checks (with aliased and selective imports), and `Factory` `spawn_child`/`stop_child` (including cross-factory `FactoryChildId` rejection) under concurrent `actor.call` load with zero stale-generation commits. Benchmark [`src/pool.c`](../src/pool.c) on eligible unstarted CPU jobs (keeping pinned continuations non-stealable per [`DESIGN.md`](../DESIGN.md#L1902)) before deciding whether per-worker Chase–Lev work-stealing deques improve throughput without hurting fairness or external submissions.

## Literature foundations and design trade-offs

Each module draws on established concurrency theory and production specifications, separating formal bounds under their assumptions from Flint's own empirical gates.

| API element | Literature & specifications | What Flint adopts and where the assumptions stop |
| --- | --- | --- |
| Actor loops and supervision | Hewitt et al. (1973); Agha (1986); Armstrong (2003); Erlang/OTP Supervisor Behaviour | Sequential state handlers, `OneForOne`/`RestForOne`/`OneForAll` trees and intensity bounds; native Flint keeps memory corruption process-fatal |
| Bounded channels and rendezvous | Hoare (1978); Fähndrich et al. (2006) | Direction-typed endpoints, backpressure and zero-copy ownership transfer across boundaries |
| Composable `Event(a)` selection | Reppy (1991, 1999) | First-class events (`choose`, `map`) over channels, timers and local cancel tokens; single-arbiter commit avoids `O(n)` mailbox scans while still paying registration and lock cost |
| Lexical scopes and fork-join | Blumofe & Leiserson (1999); Charles et al. (2005); Chase & Lev (2005); Leonard et al. (2023) | `finish`/`Scope` join-before-cleanup; Blumofe & Leiserson's T₁/P + O(T∞) expected bound applies specifically to fully strict CPU fork-join work, not blocking actors, timers or pinned continuations |
| Direct-style suspension | Leijen (2017); Sivaramakrishnan et al. (2021) | Structured timeouts/cancellation without `async`/`await` API duplication; OCaml 5's ~1% serial overhead motivates prototyping fibres, while [`DESIGN.md`](../DESIGN.md#L1968) still gates fibres vs. generated frames on a Flint decision test |
| Ownership transfer and reuse | Clebsch et al. (2015); Jung et al. (2018); Reinking et al. (2021) | Transfer/share/borrow permissions (`DESIGN.md` §17) and conditional Perceus reuse when storage is provably exclusive |
| Failure-aware replies | Fowler et al. (2019); de'Liguoro & Padovani (2018); Fowler et al. (2023) | Explicit `ReplyError`/`CallError` handling instead of panics; avoids Pat's co-contextual backwards typing solver to keep Flint's local incremental checks fast |

Three alternatives were rejected on explicit engineering trade-offs:

1. **Behavioural mailbox types and multiparty session types.** Systems such as Pat (Fowler et al. 2023) use quasi-linear aliasing and co-contextual backwards typing to verify richer unordered protocols, but adding a behavioural solver would increase compiler complexity and threaten Flint's local incremental rebuild budget ([`DESIGN.md`](../DESIGN.md) §§5, 15). Two-endpoint `ReplyCell`s plus compile-time distinct `actor.server` (`on_call`) builders give complete request–reply error handling without a new type-inference architecture.
2. **Coloured `async`/`await`.** Splitting synchronous and asynchronous function types complicates higher-order standard library functions (`list.map`, `result.try`). Keeping ordinary functions direct-style with local `@no_suspend` and `@native_only` contracts ([`DESIGN.md`](../DESIGN.md) §19) avoids duplicating library APIs, at the cost of explicit runtime suspension engineering (replacement-worker admission first, then fibres or compiler-lowered frames).
3. **General shared-memory locks (`Mutex`, `RwLock`).** Exposing shared mutable cells and locks in the standard library increases race and deadlock surface and complicates Perceus uniqueness analysis. Actors with conditional Perceus reuse cover most stateful services; cyclic blocking actor sends can still deadlock, so handlers use `try_send` / timed sends by convention, self-deadlock is rejected dynamically after `Name` resolution, and scope cancellation wakes blocked waits.

## References

Academic papers, workshops, monographs, dissertations and runtime specifications informing this proposal:

1. Gul Agha. 1986. *Actors: A Model of Concurrent Computation in Distributed Systems*. MIT Press, Cambridge, MA.
2. Joe Armstrong. 2003. *Making reliable distributed systems in the presence of software errors*. Ph.D. Dissertation. Royal Institute of Technology (KTH), Stockholm, Sweden. TRITA-IMIT-LECS AVH 03:09. [DiVA full text](https://www.diva-portal.org/smash/get/diva2:9492/FULLTEXT01.pdf).
3. Robert D. Blumofe and Charles E. Leiserson. 1999. Scheduling multithreaded computations by work stealing. *Journal of the ACM* 46, 5 (Sept. 1999), 720–748. [DOI: 10.1145/324133.324234](https://doi.org/10.1145/324133.324234).
4. Philippe Charles, Christian Grothoff, Vijay Saraswat, Christopher Donawa, Allan Kielstra, Kemal Ebcioglu, Christoph von Praun and Vivek Sarkar. 2005. X10: An object-oriented approach to non-uniform cluster computing. In *OOPSLA '05*, 519–538. [DOI: 10.1145/1103845.1094852](https://doi.org/10.1145/1103845.1094852).
5. David Chase and Yossi Lev. 2005. Dynamic circular work-stealing deque. In *SPAA '05*, 21–28. [DOI: 10.1145/1073970.1073974](https://doi.org/10.1145/1073970.1073974).
6. Sylvan Clebsch, Sophia Drossopoulou, Sebastian Blessing and Andy McNeil. 2015. Deny capabilities for safe, fast actors. In *AGERE! '15*, 1–12. [DOI: 10.1145/2824815.2824816](https://doi.org/10.1145/2824815.2824816).
7. Ugo de'Liguoro and Luca Padovani. 2018. Mailbox types for unordered interactions. In *ECOOP 2018* (LIPIcs, Vol. 109), 15:1–15:28. [DOI: 10.4230/LIPIcs.ECOOP.2018.15](https://doi.org/10.4230/LIPIcs.ECOOP.2018.15).
8. Ericsson AB. *Erlang/OTP Design Principles: Supervisor Behaviour* and *Efficiency Guide: Processes*. [Supervisor Behaviour](https://www.erlang.org/doc/system/sup_princ.html); [Processes](https://www.erlang.org/doc/system/eff_guide_processes.html).
9. Manuel Fähndrich, Mark Aiken, Chris Hawblitzel, Orion Hodson, Galen Hunt, James R. Larus and Steven Levi. 2006. Language support for fast and reliable message-based communication in Singularity OS. In *EuroSys '06*, 177–190. [DOI: 10.1145/1217935.1217953](https://doi.org/10.1145/1217935.1217953).
10. Simon Fowler, Duncan Paul Attard, Franciszek Sowul, Simon J. Gay and Phil Trinder. 2023. Special delivery: Programming with mailbox types. *Proc. ACM Program. Lang.* 7, ICFP (Aug. 2023), Article 191, 78–107. [DOI: 10.1145/3607832](https://doi.org/10.1145/3607832).
11. Simon Fowler, Sam Lindley, J. Garrett Morris and Sára Decova. 2019. Exceptional asynchronous session types: Session types without tiers. *Proc. ACM Program. Lang.* 3, POPL (Jan. 2019), Article 28, 1–29. [DOI: 10.1145/3290341](https://doi.org/10.1145/3290341).
12. Carl Hewitt, Peter Boehler Bishop and Richard Steiger. 1973. A universal modular ACTOR formalism for artificial intelligence. In *IJCAI-73*, 235–244. [IJCAI proceedings](https://ijcai.org/proceedings/1973/31).
13. C. A. R. Hoare. 1978. Communicating sequential processes. *Communications of the ACM* 21, 8 (Aug. 1978), 666–677. [DOI: 10.1145/359576.359585](https://doi.org/10.1145/359576.359585).
14. Ralf Jung, Jacques-Henri Jourdan, Robbert Krebbers and Derek Dreyer. 2018. RustBelt: Securing the foundations of the Rust programming language. *Proc. ACM Program. Lang.* 2, POPL (Jan. 2018), Article 66, 1–34. [DOI: 10.1145/3158154](https://doi.org/10.1145/3158154).
15. Daan Leijen. 2017. Structured asynchrony with algebraic effects. In *TyDe '17*, 16–29. [DOI: 10.1145/3122975.3122977](https://doi.org/10.1145/3122975.3122977).
16. Thomas Leonard, Patrick Ferris, Christiano Haesbaert, Lucas Pluvinage, Vesa Karvonen, Sudha Parimala, KC Sivaramakrishnan, Vincent Balat and Anil Madhavapeddy. 2023. Eio 1.0: Effects-based IO for OCaml 5. In *OCaml Workshop 2023*. [PDF](https://kcsrk.info/papers/eio_ocaml23a.pdf).
17. Alex Reinking, Ningning Xie, Leonardo de Moura and Daan Leijen. 2021. Perceus: Garbage free reference counting with reuse. In *PLDI '21*, 96–111. [DOI: 10.1145/3453483.3454032](https://doi.org/10.1145/3453483.3454032).
18. John H. Reppy. 1991. CML: A higher concurrent language. In *PLDI '91*, 293–305. [DOI: 10.1145/113445.113470](https://doi.org/10.1145/113445.113470). (Extended monograph: *Concurrent Programming in ML*, Cambridge University Press, 1999.)
19. KC Sivaramakrishnan, Stephen Dolan, Leo White, Tom Kelly, Sadiq Jaffer and Anil Madhavapeddy. 2021. Retrofitting effect handlers onto OCaml. In *PLDI '21*, 206–221. [DOI: 10.1145/3453483.3454039](https://doi.org/10.1145/3453483.3454039).
