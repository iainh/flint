# Flint roadmap

**Flint 0.21 adds [lint checks and fixes](LINT.md) to the command line and both language servers.** Use Gleam as the reference for syntax, types and execution in `.fl` files. Keep Flint’s own project layout, `flint/` imports and native toolchain.

Checked items have passed validation. Later versions are proposed release gates, not dates. Each version must compile and run its application from source. Update earlier examples as the language evolves.

Run each example from its directory under `examples/` on Linux x86-64 unless stated otherwise. `flint run` builds the current sources before launching the native executable. Test from an empty cache first. From 0.2 on, repeat after edits and a compiler restart. From 0.4 on, compare development and release builds wherever both are available.

## 0.1 · Calculate a receipt from standard input

Build the [first compiler](DESIGN.md#13-compiler-architecture) with [Zig 0.17.1](USING_FLINT.md#run-the-receipt-calculator). The `receipt` project puts `main` and `calculate_tax` in separate modules. It reads a signed amount in cents, computes 13% tax with integer arithmetic and prints the tax and total. This gives us a real caller to reuse in 0.2.

- [x] Read `flint.toml`, resolve imports and reject cycles. Implement `flint build`, `flint run` and `flint build --timings`. A clean build needs no resident process.
- [x] Parse functions, calls, `let`, `case`, patterns and custom types. Require complete public signatures, including `main`. Infer local types and diagnose type errors and missing cases at their source locations. Check unused declarations too.
- [x] Supply `Int`, `Bool`, UTF-8 `String`, `Result` and enough standard I/O to read a line, parse a decimal integer, print values and report invalid input. Keep input errors distinct from arithmetic traps.
- [x] Lower each function to [Core IR and Owned IR](DESIGN.md#14-intermediate-representation). Verify types and control flow, then verify transfers and drops on every exit. Start with conservative reference counting and iterative release. Add a deterministic IR printer and a small Core interpreter for comparison.
- [x] Emit x86-64 instructions directly. Handle calls, spills, stack alignment, source lines and unwind information. Write ordinary ELF objects and use a conventional full link with the target runtime. Publish only a successful build. `flint run` must launch its own build or report failure, even if another build replaces the executable.
- [x] Test the scalar calling convention from C. Compare native results and traps with the interpreter and check diagnostics on invalid programs. Benchmark `receipt` alongside the [two clean-build fixtures](DESIGN.md#clean-builds-include-linking-and-publication). Include publication in build time and measure execution separately. See the [0.1.0 measurements](bench/README.md).

```sh
printf '200\n' | flint run
```

Expect `tax=26 total=226`. Input `-199` gives `tax=-25 total=-224` because division truncates towards zero. Input `oops` reports invalid input and exits non-zero.

**Signed 64-bit arithmetic checks are mandatory in development and release.** Test overflow in addition, subtraction, negation and multiplication, including an intermediate product whose quotient would fit. Division and remainder by zero return zero after evaluating both operands. Dividing the minimum `Int` by −1 must trap, but its remainder is zero. Check that −7 % 3 gives −1 and test the nearest valid inputs around each overflow.

## 0.2 · Rebuild the calculator after a rate change

- [x] Give the CLI, watch process and editor [one compiler library](src/compiler.zig).
- [x] Cache [declaration checks and relocatable functions](DESIGN.md#incremental-checks-follow-the-facts-each-calculation-read) across builds. Track failed lookups, public contracts, layouts and calling conventions separately from bodies.
- [x] Keep development calls independent of callee bodies. **Still perform a conventional full link when code changes.**

In `receipt`, run this pair before and after changing `13` to `15` in `src/pricing.fl`:

```sh
flint build --timings
printf '200\n' | flint run
```

- [x] Expect `tax=26 total=226`, then `tax=30 total=230`. Regenerate `calculate_tax` without rechecking or regenerating `main`. Restore the original rate and check the first result again.
- [x] Add a public variant and check that affected matches now fail coverage checks.
- [x] [Replay reversions, deletions, broken edits and cache loss](tests/incremental.py) against clean builds. Diagnostics, locations and program behaviour must agree.
- [x] Keep unsaved editor changes out of CLI builds.
- [x] [Measure clean builds, warm restarts, resident edits and editor diagnostics](bench/incremental.md).

## 0.3 · Look up a user in SQLite on one thread

- [x] Build [directory](examples/directory/src/main.fl) with the system SQLite headers and library. [Import C declarations through Clang](src/cimport.zig), cache their target and header dependencies and keep raw calls `unsafe`.
- [x] Generate C headers and adapters for simple scalar exports. [Test a C caller](tests/exports.py) against the generated header and both library formats. Callbacks that C keeps after a call remain deferred.
- [x] Add closures, pipelines, `use`, rank-1 module generics and [checked capture contracts](DESIGN.md#declare-what-a-function-may-keep). Reject returning a closure that captures a statement. Allow a closure over copied text.
- [x] Implement the [serial query](DESIGN.md#a-serial-sqlite-query-returns-owned-text) with [scoped providers](src/sqlite.fl). Mark `main`, `find_user`, direct wrappers and their callback slots `@native_only` and `@no_suspend`. Check `result.try` and `result.map_error` against their callbacks' placement and suspension bounds.
- [x] Run acquisition, binding, stepping and cleanup on the initial thread without a scheduler. Copy column text by byte length and validate UTF-8 before returning a `String`.

```sh
printf '7\n' | flint run
```

- [x] Create a temporary database containing user 7, bind the ID and print `Ada` after closing the database. ID `8` prints `not found`. [Distinguish a missing row](tests/directory.py) from SQL `NULL`, empty text and invalid UTF-8. Preserve embedded zero bytes.
- [x] [Force an open error with a non-null handle](tests/sqlite.c). Copy the error, skip the callback and close the handle once. Inject prepare, bind, step and cleanup errors. Finalize each acquired statement once, close each connection once and preserve the first error even if finalization also fails.

## 0.4 · Run an optimized sales report

- [x] Lower the same verified Owned IR to [LLVM](src/llvm_backend.zig) for `--release`. Keep full links and regenerate the optimized module after edits.
- [x] Copy integer rows from SQLite into persistent lists. Run sequential [map and folds](src/list.fl) after closing the statement and connection.
- [x] [Test shared tails and callback order](tests/sales.py). Traverse 100,000 items with bounded stack space and [release a million cells](tests/runtime.c) without recursive destruction.
- [x] Compare [arithmetic traps](tests/integration.py), [C exports](tests/exports.py), [imports and cleanup counts](tests/directory.py) in both modes.

```sh
flint run
flint run --release
```

- [x] Run [sales](examples/sales/src/main.fl) with amounts `200`, `-199` and `100`. Both binaries print `rows=3 net=101 tax=14` using 13% tax **per row**. Tax on the net would be 13.
- [x] [Measure build time, runtime and executable size](bench/backends.md) for all three applications with both backends.

## 0.5 · Undo an edit in a native window

- [x] Build [tiles](examples/tiles/src/main.fl) against raylib. Poll input on the native main thread and use a [C shim](src/raylib.c) for aggregate calls.
- [x] Store pixels in a [contiguous array](src/runtime.c), saved tiles in a [persistent dictionary](src/dict.fl) and selections in a [set](src/set.fl). Share unchanged branches and copy a shared buffer before editing it.
- [x] Keep each collection's equality and hash policy across edits. Allow built-in policies and [checked, capture-free callbacks](src/contracts.zig) that are worker-safe and cannot suspend.

```sh
flint run
```

- [x] [Drive both backends under Xvfb](tests/tiles.py). Click two blank tiles. Both turn blue. Press `U` once and only the first stays blue. Paint a third tile and verify the second stays blank.
- [x] Repeat with a constant hash to force distinct keys into one bucket. [Check branching histories](tests/persistent.py) with custom equality and verify that closing the window releases all snapshots.
- [x] [Measure clean builds, window lifetime and incremental edits](bench/tiles.md).

## 0.5.1 · Stabilize the compiler before ARM64

- [x] Match Gleam's line-leading negative literals while keeping inline subtraction. [Reject oversized expression trees](tests/parser_limits.py) and recover on the next edit.
- [x] [Check nested callbacks](src/contracts.zig) for placement and suspension. Propagate effects over indexed call edges, including private cycles.
- [x] Separate user, runtime and C symbols. Check uppercase imports, unusual module paths and reserved exports with [both backends](tests/directory.py).
- [x] [Keep closure identities stable](tests/identities.py) across unrelated edits and bound recursive type inference.
- [x] [Reuse unshared arrays on last use](src/array.fl) without losing older snapshots. Check managed elements and out-of-bounds writes.
- [x] [Recheck C headers before publication](tests/incremental.py), reuse declarations in memory and retry failed links in watch mode.
- [x] Share [target and ABI facts](src/target.zig), remove redundant manifest parsing and IR checks, and [measure compiler phases, linking and array edits](bench/stabilization.md).

## 0.6 · Run the calculator on ARM64 Linux

- [x] Cross-compile `receipt` with LLVM, the AArch64 Linux musl toolchain and a matching precompiled runtime. Verify that the executable needs no target loader or shared libraries.
- [x] [Separate target layouts, C imports, objects and link inputs](tests/target_switch.py). Switch back to x86-64 without clearing the cache. Preserve the previous outputs if the cross-link fails.

```sh
flint build --release --target aarch64-linux-musl
printf '200\n' | qemu-aarch64 build/aarch64-linux-musl/release/receipt
```

- [x] With the original 13% source, get `tax=26 total=226` under QEMU. Run the [signed boundary and C calling convention checks](tests/arm64.py) there.
- [x] Run the same binaries [directly on ARM64 Linux](https://github.com/iainh/flint/actions/runs/52593928152). The receipt printed `tax=26 total=226`. Signed boundary checks and C calls in both directions passed.

On ARM64 Linux, [development builds](src/aarch64.zig) now emit machine code directly and reuse unchanged functions. Native release builds use LLVM. Both use the host glibc runtime, separate from the static musl target.

## 0.7 · Process a batch on bounded CPU workers

- [x] Build [batch](examples/batch/src/main.fl) with ordered `task.map_limit`. Read standard input and join the batch on the native stack of `@native_only main`.
- [x] Support [structured task groups](DESIGN.md#17-structured-concurrency), fallible groups and explicit scopes for dependent work. The [integer prototype](src/task.fl) returns ordered lists for fixed groups. [Check each handle](src/task_rights.zig) for exactly one await or discard on every normal path.
- [x] Use a [bounded worker pool](src/pool.c) without fibres. At a join, help eligible children first. Register the wait and lend the CPU permit before sleeping. Reacquire it before resuming.
- [x] [Check transfer, sharing and borrow permissions](src/contracts.zig) through nested captures. Allow shareable, worker-safe, non-suspending `Key` callbacks to capture immutable values. Reject a hash function that captures an exclusive C handle and reject native-only work on CPU workers, including cleanup calls. Use [atomic reference counts](src/runtime.c) for shared owners.

```sh
printf '200 100 -199 0\n' | flint run
```

- [x] With `concurrency: 2`, get `taxes=26,13,-25,0` even when the [harness forces out-of-order completion](tests/task_map.c). Count at most two active calls through cleanup. Reject zero and negative limits even on empty input.
- [x] Run [nested joins with one worker](tests/tasks.py). [Refuse a launch after another child starts](tests/pool.c). Cancel and join the admitted child before releasing its borrowed input. [Report failure](src/task_scope.c) without reading an uninitialized result or manufacturing a value.

## 0.8 · Serve concurrent SQLite lookups

- [x] Build [lookup](examples/lookup/src/main.fl) with a [loopback TCP client and server](src/lookup.c), a [socket and timer event loop](src/reactor.c) and a [separate blocking budget](DESIGN.md#moving-a-blocking-read-can-still-strand-the-caller).
- [x] Reserve an [owner thread](src/owner.c) for each connection and its cleanup. Pass requests and owned results across the boundary. Keep live statements on their owner.
- [x] [Check suspension bounds](src/contracts.zig) through indirect calls, stored callbacks and statement finalizers.

```sh
flint run -- --self-test
```

- [x] [Send ten requests](tests/lookup.py) on an ephemeral port. Hold one query behind a barrier, cancel it after entry and let the other nine succeed on a separate connection. Release the barrier and verify `ok=9 cancelled=1 live_statements=0` on both backends.
- [x] [Verify that cancellation waits for C and cleanup](tests/owner.c). Run with one CPU permit and a full blocking queue. Reserve completion capacity before accepting work. Publish [thread, stack, admission and cancellation measurements](bench/lookup.md).

## 0.8.1 · Infer private function placement

- [x] [Infer native-only placement](src/contracts.zig) independently of suspension through private calls, aliases, recursion and forwarded callbacks. Keep public functions, C exports and fixed callback slots worker-safe by default.
- [x] Reject native-only work and captures at worker boundaries. Verify that watch and editor diagnostics follow an edit that introduces blocking I/O and clear when the edit is undone.
- [x] Remove redundant private annotations from batch, directory, lookup, sales and tiles. Run the examples with both backends and keep explicit public contracts.

## 0.9 · Host a Flint extension in C

- [x] Build [clock](examples/clock/src/api.fl) as a Flint library with a generated header. The [C host](examples/clock/host.c) owns a runtime instance and registers a SQLite `hour()` function backed by an owned, fixed clock record.

```sh
flint build --lib --header
make run
```

- [x] Link the host with the library and SQLite using [Make](examples/clock/Makefile). Run `SELECT hour()` after registering 9, replacing it with 17 and rejecting a replacement with arity −2. Verify `hours=9,17,17 destroyed=3` after close. Count each destruction separately, including the one before registration returns.
- [x] Require [explicit runtime admission](DESIGN.md#a-c-callback-enters-the-runtime-that-registered-it). Bind the context to its runtime and owner thread. Under the [runtime lock](src/host.c), check admission and count admitted calls. [Test nested permit borrowing and saturation](tests/host.c). On closure or saturation, [report `SQLITE_ABORT`](examples/clock/clock_sqlite.h) without entering Flint. Reject suspending exports.
- [x] [Pause the adapter before admission](tests/clock.c) and close at zero admitted calls. Keep the context, runtime and code live while it resumes and reports `SQLITE_ABORT`. Drain dispatches and admitted calls and release the registration before [unloading and reloading the library](tests/clock.py).
- [x] Check library edits in watch and editor sessions. Publish [library, host and cleanup measurements](bench/clock.md).

## 0.9.1 · Keep callbacks worker-safe and build outputs consistent

- [x] Reject `io.read_line()` in a [managed clock callback](tests/clock.py), directly or through a private helper, even without `flint/task`. Check placement independently of `@no_suspend`. Test both backends, watch and editor recovery. Keep ordinary serial I/O working.
- [x] Preserve the last successful archive, shared library and header if [publication](src/exports.zig) fails. Force a failure at the last rename and verify that C callers can still use both previous libraries. Retry successfully without another source edit.
- [x] Change an export and rebuild without `--header`. [Refresh the existing generated header](tests/exports.py) so it cannot advertise the previous interface. A fresh build without `--header` must still omit it.
- [x] Build a project named `aarch64-linux-musl` for the host and ARM64 [in both orders](tests/arm64.py). Run both outputs and verify that neither replaces the other.

## 0.10.0 · Create and run a project with the installed compiler

Start outside the Flint checkout with only the released compiler and its documented prerequisites. Follow [Cargo new](https://doc.rust-lang.org/cargo/commands/cargo-new.html) and [Cargo init](https://doc.rust-lang.org/cargo/commands/cargo-init.html) for directory and source handling.

```sh
flint new hello
cd hello
flint check
flint run
```

- [x] Require a new directory for [`flint new <path>`](src/scaffold.zig). Write `flint.toml` with the directory name and version `0.1.0`, plus `src/main.fl`. Verify that the sequence above prints `Hello, world!` and exits successfully.
- [x] Let `flint init [path]` default to the current directory. Reuse existing `src/main.fl` or `src/api.fl`. Ask for an explicit target when ambiguous. Refuse an existing manifest and never overwrite source files or unrelated content.
- [x] Support `--bin` (default for empty projects), `--lib` and `--name` on both commands. Share name validation with the compiler and diagnose invalid names before writing files. Build the library template with `flint build --lib --header` and [call its export from C](tests/projects.py).
- [x] Ignore `build/` without discarding existing ignore rules. [Initialize Git](src/vcs.zig) outside existing repositories by default. Test `--vcs git`, `--vcs none` and creation inside a parent repository.
- [x] Reuse editor checks for `flint check` and `flint check --lib` without linking or publishing. Make `flint clean` remove only generated project outputs and succeed when repeated. [Verify a clean rebuild](tests/clean.py).
- [x] Return success for `--help` and `--version`. Show [command-specific usage](src/main.zig) on errors. When the manifest is missing, name `flint.toml` and suggest `flint init`.

## 0.11.0 · Shorten the time from edit to runnable output

- [x] Repeat the [receipt and clock measurements](bench/linking.md) before and after each change. Separate checking, code generation, linking and publication. Measure unchanged restarts separately from edits that change behaviour.
- [x] Skip linking only when the inputs and published outputs still match. Test [changed C dependencies, toolchain switches, missing or replaced outputs and concurrent builds](tests/relink.py) and [target switches](tests/target_switch.py). Verify that `flint run` executes its own revision.
- [x] Compare [GNU ld, LLD and mold](bench/linkers.py) on identical inputs. Include process startup, publication and a correctness check of each result. Record which linkers are available and retain a working default without extra dependencies.
- [x] If linking still dominates, evaluate [executable patching](DESIGN.md#each-executable-needs-its-own-history) against the fastest correct full link. Publish the [decision and evidence](bench/linking.md#keep-patching-experimental). Keep the full-link fallback even if patching wins.

## 0.12.0 · Compare build speed and runtime across seven languages

- [x] Benchmark Flint against Zig 0.17.1, Rust, OCaml, Gleam, [Blood](https://github.com/anomalyco/blood) and [Roc](https://www.roc-lang.org/). [Pin compiler, build tool, backend and runtime versions](bench/compare/method.md). Record flags, safety checks, CPU limits and cache policies on the same machine.
- [x] Implement equivalent receipt calculators, generated multi-module function chains and a batch tax calculation. Use the same inputs, dependency graph and edits. Check output and exit status against [shared fixtures](bench/seven.py) before accepting timings.
- [x] Time clean development and optimized builds, unchanged restarts, a private function edit and a public signature change through runnable output. Report [check-only and resident workflows](bench/compare/summary.csv) separately where supported. Exclude dependency downloads from timed builds.
- [x] Measure startup through exit separately from sustained batch throughput. Include cleanup, peak memory and deployed size. Distinguish application files from required runtimes such as the BEAM VM for Gleam.
- [x] Publish sources, one reproduction command, [raw samples](bench/compare/samples.csv) and median and p95 results per workload. Shuffle run order and document warm-ups and sample counts. Report failures, unsupported cases and regressions alongside wins. Use the [results](bench/compare/README.md) to prioritize the next performance work.

## 0.13.0 · Optimize signed countdowns without changing arithmetic

- [x] Freeze the [batch source](bench/compare/flint.py) and v0.12.0 compiler as controls. Record a second countdown, an ascending loop, negative remainder and accumulator overflow, including the first failing location.
- [x] Track inclusive signed `Int` [ranges](src/ranges.zig) through verified Owned IR. Narrow comparisons on each edge, transfer simultaneous arguments and enclose all incoming ranges at joins. Compute bounds in wider arithmetic.
- [x] In [release LLVM output](src/llvm_backend.zig), omit only proven redundant checks. Use unsigned division or remainder only with a nonnegative dividend and positive divisor. Preserve evaluation order and checked fallbacks.
- [x] Guard small, pure, direct self-tail [countdowns](src/countdown.zig) once at entry. Prove the decrement on every recursive edge, keep negative inputs on the original path and limit specialization to one profitable copy.
- [x] Compare the interpreter and both backends on [boundaries, generated inputs, joins, argument swaps and deep recursion](tests/ranges.py). Inspect optimized code and run debug and optimized suites with Zig 0.17.1, [ARM64 under QEMU](tests/arm64.py) and tiles.
- [x] Publish [raw samples, medians and p95](bench/ranges.md) for v0.12.0, local proofs and guarded loops across at least 20 shuffled rounds. Measure batch time, incremental cost per item, release build time, size, receipt and chain controls. Repeat matched Zig ReleaseSafe, Blood and Roc runs separately. Aim for 25% less batch time and investigate repeatable regressions above 5%.

## 0.14.0 · Use generic data in structured tasks

- [x] Declare and match [generic user types](tests/generic_types.py) across modules, including recursive trees. Diagnose wrong arity, unbound variables and [unbounded expansion](src/specialize.zig).
- [x] Generalize ordered `map`, `map_limit`, `try_map`, `try_map_limit` and homogeneous `all` and `try_all` groups. Allow different input and output types and [typed child failures](src/task.fl). Preserve existing integer callers.
- [x] Return typed child results from `scope`, `start` and `await`. Keep [handles private to their scope](src/task_rights.zig) and require one await or discard on every path.
- [x] Check worker inputs, captures, results and errors for unsafe resources. Release owned values exactly once on success, refusal, cancellation, [competing failures](tests/task_map.c) and [discard](tests/task_scope.c).
- [x] Process [source records concurrently](tests/generic_tasks.py) and preserve source-order diagnostics. Test mixed task signatures in one executable, one and multiple workers, both backends, ARM64 under QEMU, SQLite lookup on x86-64 and sanitizer builds. Measure [task overhead against 0.13.0](bench/tasks.md).

## 0.15.0 · Build the compiler's standard library

- [x] Add bytes, checked slices, UTF-8 decoding, string utilities, buffered writers and string keys. Measure [allocation and throughput on compiler-sized inputs](bench/stdlib.md).
- [x] Support arguments, paths, file and directory operations and subprocesses. [Keep blocking work off CPU workers](tests/stdlib.py) and test [filesystem failures](tests/fs.c) and [subprocess cleanup](tests/process.c).

## 0.16.0 · Parse Flint projects in Flint

- [x] Implement the [lexer, parser, module resolution and diagnostics in Flint](compiler/src). Compare [tokens, trees, source positions and errors with Zig](tests/frontend.py) on the front end itself, all seven examples and malformed inputs.
- [x] Measure [throughput and memory with serial and parallel parsing](bench/frontend.md). Preserve the first diagnostic in path order with one, two and four workers.

## 0.16.1 · Stream tokens and close front-end parity gaps

- [x] Replace whole-file token lists with [bounded lookahead](compiler/src/lexer.fl). Preserve token spelling, tree structure and diagnostic order. Measure early failures and dense valid input against 0.16.0.
- [x] Match Zig's diagnostic precedence, manifest size boundary and handling of unrelated non-UTF-8 filenames. [Test serial and parallel parsing](tests/frontend.py).
- [x] [Profile allocations](bench/frontend_alloc.py) and publish a repeatable [Zig versus Flint comparison](bench/frontend.md) of parsing and resolution without dump formatting. Investigate time above 3× or peak memory above 1.5× Zig, without treating the ratios as release gates.

## 0.16.2 · Reduce allocation overhead

- [x] Emit immutable string literals and share fieldless constructors, including empty lists, in both native backends.
- [x] Read lexer bytes without allocating intermediate results. Preserve bounds checks and `bytes.get` behaviour.
- [x] Validate ownership, worker sharing and C library unloading. Check x86-64 and ARM64 output, run sanitizers and compare diagnostics and trees with Zig.
- [x] Publish [allocation counts, throughput, peak memory and executable sizes](bench/frontend.md) against 0.16.1. The generated project took 30.4% less time and used 38.4% less peak memory, beating the 25% and 30% targets.

## 0.16.3 · Give the compiler typed syntax trees

- [x] Replace string tags and positional child lists with [typed declarations, expressions, patterns and source locations](compiler/src/syntax.fl). Preserve the Zig tree and diagnostic comparisons.
- [x] Retain project names, C headers and link libraries for code generation. [Measure allocations, throughput and peak memory](bench/frontend.md). The generated project took 6.0% less time and used 4.7% more peak memory than 0.16.2.

## 0.16.4 · Reduce temporary values in the front end

- [x] Build lexer cursors directly, share punctuation literals and reuse unchanged parser results.
- [x] Pack constructor tags into the runtime header and skip wildcard field reads. Verify both backends, ARM64 under QEMU and diagnostic parity with Zig.
- [x] [Measure against 0.16.3](bench/frontend.md). Median time fell 30.9% on 257 files and 31.8% on the dense block.

## 0.16.5 · Avoid unnecessary reference counts and result boxes

- [x] Borrow live inputs to string comparisons and byte reads. Borrow intermediate fields only while their owner stays alive. Verify ownership and preserve transfers to callers, closures and tasks.
- [x] Avoid temporary `Result` boxes when slicing bytes and validating UTF-8 for token spelling. Keep bounds checks, diagnostics and public interfaces unchanged.
- [x] [Compare LLVM output with Zig, Rust and Clang](bench/llvm.md). Keep `-O2` and describe runtime reads and return values to LLVM.
- [x] Skip copies and drops for immortal literals and fieldless constructors in both backends. Keep ownership checks at joins where any input could come from the heap.
- [x] Check development and release builds on x86-64 and ARM64 Linux under QEMU, including the separate static musl target. Match Zig on 1,211 differential inputs and run address and undefined behaviour sanitizers.
- [x] [Measure allocations, time and peak memory against 0.16.4](bench/frontend.md). Median time fell 27.0% on 257 files and 35.1% on the dense block, exceeding the 20% and 25% targets.

## 0.17.0 · Compile Flint programs in Flint

- [x] Check types and contracts, specialize reachable functions and verify typed Core. [Compare with Zig](tests/bootstrap.py) on receipt arithmetic, rejected programs, generic data, closures, tasks and recursion.
- [x] Lower ownership, emit LLVM and reuse Clang, the linker and the C runtime. [Build the compiler from its own source](USING_FLINT.md#compile-a-project-with-the-compiler-written-in-flint) without invoking Zig, then compile and run `receipt` and `batch` with the rebuilt compiler.

## 0.17.1 · Stabilize the Flint compiler before benchmarking it

- [x] Accept `fn same(x, y) { x == y }` and check its operands at each call, as Zig does. Annotated type variables still need a comparator.
- [x] Check project functions that `main` never calls. Reject worker data that cannot be shared, task scopes, `True()` and arms after `Nil`.
- [x] [Mark last uses in one backward pass](compiler/src/live.fl) and walk blocks without a stack frame per statement. Compile 100,000 statements in one function.
- [x] [Check arithmetic inline](compiler/src/llvm.fl) and share constructors without fields. Compare results and traps with Zig on both sides of each limit.

## 0.18.0 · Bootstrap and compare both compilers

- [x] [Build stage 1](tests/bootstrap.py) with Zig's Flint compiler. Have Flint rebuild itself twice without invoking that compiler. Compare normalized stage 2 and 3 output and run the same conformance suite.
- [x] Publish [matched compilation and generated-program benchmarks](bench/bootstrap.md), including phase times, peak memory, medians and p95. List remaining dependencies and parity gaps before deciding whether to switch defaults. Keep `flint` as the default.

## 0.18.1 · Close the largest bootstrap performance gaps

- [x] Link a [precompiled host runtime](compiler/build-runtime.sh) and retain the source-only bootstrap path.
- [x] [Propagate changed contracts to their dependants](compiler/src/contracts.fl) without rescanning unrelated functions. Check both declaration orders and preserve diagnostics.
- [x] [Share closures without captures](compiler/src/llvm.fl) and [repeat the matched comparison](bench/bootstrap.md) against Zig.

## 0.18.2 · Reduce temporary list allocations

- [x] [Map four items per temporary block](src/list.fl) while preserving callback order, shared tails and bounded stack use. Exercise [managed results](tests/bootstrap.py) and [long lists](tests/sales.py).
- [x] Write [LLVM arguments](compiler/src/llvm.fl) directly and [sum per-row taxes](examples/sales/src/main.fl) without building intermediate lists.
- [x] [Compare runtime, allocation traffic and peak memory](bench/bootstrap.md) on the unchanged list program and a large input.

## 0.18.3 · Reduce peak memory and reference counting

- [x] [Reuse writer storage and skip the final decrement for exclusive owners](src/runtime.c). Check shared snapshots and concurrent releases.
- [x] [Borrow live string operands](compiler/src/llvm.fl) when neither side can consume the other’s owner.
- [x] [Stream LLVM and reuse per-function storage](src/llvm_backend.zig). [Measure](bench/bootstrap.md) the compiler and Clang separately and check [32 MiB of output](bench/programs/stream/src/main.fl) with both compilers.

## 0.18.4 · Reduce LLVM size and input buffering

- [x] [Reuse completed shareability proofs](compiler/src/contracts.fl) within a compilation and [check generic arguments at every use](tests/bootstrap.py).
- [x] [Emit LLVM phi nodes only for multiple live predecessors](src/llvm_backend.zig) and [check nested joins after arithmetic guards](tests/integration.py). Keep private functions internal unless C calls them.
- [x] [Pool repeated strings and diagnostic paths](compiler/src/llvm.fl) without mixing their layouts. [Measure clean builds and Clang memory](bench/bootstrap.md) at `-O2`.
- [x] [Read files and subprocess output into the final byte buffer](src/runtime.c). [Check every byte](bench/read.c) and compare peak memory. Skip unowned fields when releasing boxes.

## 0.18.5 · Reduce ownership and allocation costs

- [x] Borrow callbacks that stay live through a call in the [Zig](src/llvm_backend.zig) and [self-hosted](compiler/src/llvm.fl) LLVM backends. Keep the consuming path for final calls and [nested calls](tests/bootstrap.py) that move the callback during argument evaluation.
- [x] [Transfer fields from exclusive boxes](src/runtime.c) and [check shared and aliased fields](tests/runtime.c). Inline tag and borrowed field reads after pattern guards.
- [x] Add [list.map_fold](src/list.fl) (renamed `map_reduce` in 0.20) for explicit single-pass traversal. [Test callback order and shared tails](tests/sales.py) and use it in [dependency ordering](compiler/src/groups.fl).
- [x] [Reuse signatures across contract checks](compiler/src/contracts.fl). [Compare allocations, clean builds and list workloads](bench/bootstrap.md) against 0.18.4.

## 0.19.0 · Check unsaved Flint projects

Open [receipt](examples/receipt), rename `calculate_tax` across both unsaved files and check the result before saving. Introduce a type error, fix it and verify that the diagnostic clears. A separate CLI build must still see only saved sources. Use [Gleam’s language server](https://github.com/gleam-lang/gleam/tree/main/language-server) and [Tree-sitter support](https://github.com/gleam-lang/tree-sitter-gleam) as editor benchmarks. Keep Flint’s grammar independent.

- [x] Build [Flint’s own Tree-sitter grammar](tree-sitter-flint) with highlighting, local scopes and symbol tags. Parse all compiler, library and example files. Test callback contracts, task groups, subtraction and negative patterns.
- [x] Check the grammar against [compiler fixtures](tree-sitter-flint/test/fixtures.py). Test recovery during incomplete edits. Add indentation, folds, text objects and Markdown highlighting in documentation comments. Keep structural editing available without a server.
- [x] Implement [`flint lsp`](src/lsp.zig) over standard input and output. Discover application and library projects, reuse the resident checker and track all open documents by version. Reconcile saves, closes, file changes and manifest edits without linking or writing build outputs.
- [x] Implement [`front --lsp`](compiler/src/lsp.fl) in Flint. Run the same editor tests at every bootstrap stage without build tools on the search path. Keep C imports and export ABI checks in `flint`.
- [x] Reuse checked bodies, contracts and verified specializations in the [Flint editor](compiler/src/editor.fl). Reduce [Zig cache](src/cache.zig) eviction and hashing costs. Coalesce consecutive queued edits to the same document in both servers.
- [x] [Test versioned diagnostics](tests/lsp.py) with UTF-16 ranges and severity. [Measure edit latency and peak memory](bench/editor.md) on four projects.

## 0.19.1 · Navigate source and improve diagnostics

- [x] Cancel obsolete checks between phases, suppress their results and keep unaffected declarations available while typing incomplete code. Link duplicate declarations to their original locations.
- [x] Index source spans, definitions, references, inferred types and documentation across modules in [Zig](src/navigation.zig) and [Flint](compiler/src/navigation.fl). Support hover, go to definition and type definition, find references, occurrence highlighting, document outlines, workspace symbol search, direct call hierarchy and folding. Navigate into the standard library in both servers and original C headers in `flint lsp`.

## 0.19.2 · Complete names and explain types

- [x] Complete local names, qualified calls, constructors and imports in [Zig](src/assist.zig) and [Flint](compiler/src/assist.fl). Offer automatic imports and signature help for named calls.
- [x] Supply semantic tokens and optional inlay hints for inferred types, borrows, transfers and retains. Explain callback contract violations and worker placement restrictions. [Test both servers](tests/lsp.py) against unsaved edits.

## 0.19.3 · Format Flint source

- [x] Share a comment-preserving formatter across `flint fmt`, `flint fmt --check` and format on save in [Zig](src/format.zig) and [Flint](compiler/src/format.fl). [Check that a second pass makes no changes](tests/format.py) and [run the formatted receipt program](tests/bootstrap.py) with both compilers.

## 0.19.4 · Rename and refactor across files

- [x] [Rename symbols across files](tests/lsp.py) without changing shadowed names. Offer fixes for missing imports and case arms, unused imports and missing functions or types. Add inferred annotations, extract bindings and functions and convert between pipelines and nested calls without changing evaluation order in [Zig](src/refactor.zig) and [Flint](compiler/src/refactor.fl).

## 0.19.5 · Verify editor integrations and tune latency

- [x] Test the [receipt workflow](USING_FLINT.md#try-unsaved-changes) in [Neovim](USING_FLINT.md#neovim), [Helix](USING_FLINT.md#helix), [Zed](editors/zed) and [VS Code](editors/vscode). Supply setup instructions, `.fl` detection and snippets. Include a VS Code extension with a TextMate grammar and server restart command.
- [x] Publish [end-to-end latency and peak memory](bench/editor.md) for receipt, the compiler, a large generated project and a project with C imports. Include incomplete syntax, multiple unsaved files and public signature changes. Expose checking costs and invalidation reasons on demand. Report startup separately from warm median and p95. Aim for warm p95 below 5 ms for hover and definition, 10 ms from edit to diagnostics, 20 ms for completion, 50 ms for references and 100 ms for rename.

## 0.19.6 · Reduce diagnostic latency

- [x] [Promote checked dependencies](compiler/src/editor.fl) when returning to a caller. [Reuse verified specializations](compiler/src/specialize.fl) while concrete calls match, and recheck worker transfers against current type definitions.
- [x] Keep [checked Core](src/resident_core.zig) in memory for editor sessions. Reuse [contracts](src/contracts.zig) and [specialization plans](src/specialize.zig) for unchanged dependencies. [Check header contents and include candidates](src/c_probes.zig) before skipping Clang.
- [x] [Measure](bench/editor.md) unchanged text and the first two caller edits after changing an unsaved dependency. [Test](tests/lsp.py) changes to visibility, suspension, worker transfers and result types.

## 0.20.0 · Match Gleam behaviour in native Flint programs

Start with the [63-lesson audit](GLEAM_COMPATIBILITY.md), pinned to Gleam 1.20.0 and `gleam_stdlib` 1.3.2. On 0.19.6, `flint check` and `front --check` accepted the same **5/19 focused examples and 5/63 lessons** after [the runner](tests/gleam.py) rewrote imports and supplied public return types. With the same imported `.fl` wrapper but unchanged source, both accepted **0/19 and 1/63**. Only *Documentation comments* passed. The wrapper never calls the lesson.

The release target is **19/19 focused examples and 61/63 lesson behaviours** on both compilers, including the portable fallback in lesson 63. Report the two foreign-only lessons separately. Passing the tour alone doesn’t establish language compatibility.

**Flint only loads `.fl` files.** Don’t load `.gleam` files, resolve Gleam packages or add a compatibility mode. Migrate the self-hosted compiler, tools, library, examples, benchmarks, tests and documentation with each breaking change. Remove superseded APIs and compiler paths. Keep Flint-specific extensions for native capabilities such as C interop and structured tasks.

### 1. Make the compatibility suite measure real programs

- [x] Build and run all 19 focused examples with Zig and self-hosted stage 3. Check native output and exit status. Both compilers accept 59/63 complete lessons with only the imports adapted and diagnose lesson 60 before execution. Use `--annotate` separately to compare older compilers.
- [x] Pin [63 `.fl` fixtures and outcomes](tests/tour) offline. Fail on missing fixtures, crashes, unexpected passes and regressions. Test commented counterexamples independently.
- [x] Run [61 portable tour behaviours](tests/gleam.py) through typed clients, including two libraries without `main`. Compare returned values, output, [evaluation order](tests/semantics_calls.fl) and expected failures. Check random outcomes by range and branch, and dictionary entries without assuming order. Prefer specific compile-time diagnostics for proven errors. Keep runtime coverage for input-dependent failures.
- [x] Add [parser, type-checker and multi-module probes](tests/bootstrap.py) based on Gleam 1.20.0. [Separate syntax, types, execution, diagnostics and library coverage](GLEAM_COMPATIBILITY.md) and document differences between native Flint, JavaScript and Erlang.

### 2. Resolve Flint imports and infer public interfaces

- [x] Handle aliases, discarded qualifiers, selective imports of values, constructors and types, renames, qualified access, collisions and visibility in `.fl` modules. Test nested paths and reject ambiguous names.
- [x] Infer omitted public parameters and returns, including recursive groups, higher-order functions and unconstrained generic results. Invalidate callers when an inferred interface changes.
- [x] Support local annotations, type holes, transparent generic aliases and private or public constants. Check constant dependencies, cycles, list spreads, concatenation and function values. A block ending in `let` returns the assigned value.
- [x] Support record updates in constants alongside record expressions. Preserve field labels in `echo` output.
- [x] Accept any result from a public, zero-argument `main`. Release the result at the process boundary and use [explicit exit status](src/process.fl) in the compiler and examples.
- [x] Warn on uses of `@deprecated` functions, constants, types and individual variants in the CLI and editor.
- [x] Preserve module and declaration docs (`////`, `///`) in [editor hovers](tests/lsp.py), support `@internal` within the project and test reserved names, shadowing and named discards.

### 3. Implement expressions and observable behaviour

- [x] Add `echo` as a value-preserving expression and pipeline step, including `as` messages, source locations and inspection of nested values.
- [x] Implement `assert` and `let assert` with lazy optional messages. Evaluate operands once, report the failing expression and test cleanup on failure.
- [x] Reject false assertions, impossible assertion patterns and always-false guards in [both checkers](GLEAM_COMPATIBILITY.md#language-semantics). Follow simple pure helpers across imports, variant tags and signed integer ranges. Test shadowing, checked arithmetic, dynamic failures and [diagnostic updates after helper body edits](tests/lsp.py).
- [x] Implement `todo` and `panic` with optional messages and test cleanup on failure.
- [x] Support separators, binary, octal and hex integers, decimal and scientific floats, negative literals, dotted arithmetic and comparisons. Test precedence, negative division, remainder, signed zero and precision limits. Return zero for division and remainder by zero throughout the interpreter and native backends. Update [arithmetic](tests/arithmetic.py), [range analysis](tests/ranges.py) and [bootstrap](tests/bootstrap.py) expectations together. Document native integer bounds and diagnose unsupported values rather than silently wrapping.
- [x] Implement `!`, short-circuit `&&` and `||`, single-hole captures and pipes into a non-first argument. Check skipped effects and reject multiple holes.
- [x] Support `<>` concatenation and structural `==`/`!=` for generic data, including nested lists, tuples, variants and bytes. Test deep structures and equal values with distinct storage. Reject functions and native handles.
- [x] Implement Unicode scalar escapes in strings and patterns and reject invalid escapes.
- [x] Test consistent dictionary hashes, including signed zero and colliding keys.
- [x] Compare and hash bit arrays by length and contents, including unaligned views and partial bytes.
- [x] Support declaration labels distinct from parameter names, reordered and shorthand arguments and constructor labels. Check duplicate, unknown and missing arguments. Evaluate reordered arguments in declaration order.
- [x] Test anonymous functions, returned functions, `|> echo` and [Gleam’s arity rules](https://github.com/gleam-lang/gleam/blob/v1.20.0/compiler-core/src/type_/pipe.rs). [Trace side effects](tests/semantics_calls.fl) at capture creation and invocation.
- [x] Complete `use` with bare functions, zero or multiple bindings, annotations and destructuring. Check callback arity and scope. Exercise callbacks invoked zero, once or repeatedly, including escaping closures and nested `use`.

### 4. Complete data types and pattern matching

- [x] Add tuples in types, expressions and patterns, exhaustive `let` destructuring, unnamed list tails, literal string prefixes with suffix bindings, `as` aliases, multiple subjects, alternatives and boolean guards. Require compatible bindings across alternatives. Continue matching after failed guards and exclude guarded rows from coverage.
- [x] Add nested numeric tuple access, labelled record construction and patterns, rest patterns, field access on known receivers, fields common to variants, variant narrowing and immutable updates. Test generic fields, shorthand, spreads, inaccessible fields and updates that would invalidate the type.
- [x] Hide opaque constructors, fields and patterns outside the defining module.
- [x] Support [named string prefixes and guard expressions](tests/semantics_patterns.fl). Diagnose redundant arms, including overlapping prefixes and multiple subjects. Flint treats unreachable arms as errors.
- [x] Implement bit arrays in expressions, constants and patterns. Cover unaligned segments, concatenation, binary tails, sizes and units, signed integers, floats, byte order, UTF strings and codepoints. [Test dynamic sizes, invalid encodings, truncation, short input and out-of-bounds reads](tests/bit_arrays.fl) on both architectures.

### 5. Supply the Gleam library surface and define native boundaries

Use the [1.3.2 public API](https://hexdocs.pm/gleam_stdlib/1.3.2/) as the behavioural reference for `flint/` modules. Replace two-argument `string.concat` with `<>` or `string.append` and use `string.concat` for lists.

- [x] Implement positional `io.println`, `bool.to_string`, `int.{parse, to_string, max, min, clamp, random, absolute_value, remainder}`, `string.{append, reverse, drop_start, drop_end}`, `list.{map, fold, filter, find, repeat}` and `result.{try, map, unwrap}`. Return `Error(Nil)` for invalid integers. Test grapheme boundaries and early exit from `list.find`.
- [x] Add `bytes_tree.new`, `string_tree.new` and `option.{type Option, Some, None}`.
- [x] Add `float.{max, ceiling}`.
- [x] Implement all 21 [dictionary functions](src/dict.fl). Match labels, callback argument order and duplicate keys. Migrate dictionaries and sets from explicit key policies to structural equality and hashing.
- [x] Supply all 353 public functions across the 19 pinned modules. Compare signatures and constructors, run [shared library clients](tests/bootstrap.py) and document [native differences](GLEAM_COMPATIBILITY.md#portable-standard-library), including the five string-key decoder signatures.
- [x] Test the portable function body from lesson 63 in Flint. Classify lessons 61–62 as foreign-only. Keep native bindings explicit through Flint’s C interface. Don’t implement Erlang or JavaScript target selection or linking.

### 6. Optimize the work behind pipelines

Both [Zig](src/parser.zig) and [Flint](compiler/src/expr.fl) already lower simple pipes to calls. On 0.19.6, `x |> plus(3) |> plus(7)` and `plus(plus(x, 3), 7)` with runtime input produced byte-identical Zig Core, Owned IR and release executables, and identical self-hosted LLVM before and after `opt -O2`. LLVM inlined both calls and kept the two overflow checks. Use ordinary calls as the control. No special pipeline instruction is needed.

- [x] Lower reordered pipes through a single temporary for the input. Use the same path for [immediately applied captures](bench/bootstrap.md#immediate-captures-cost-the-same-as-direct-calls-in-020). Check evaluation order, failures, tail calls and closure ownership against handwritten calls.
- [x] Specialize known `list.fold` and `list.map_reduce` callbacks in [Zig](src/specialize.zig) and [Flint](compiler/src/fold.fl). Pass scalar captures directly, preserve tail calls and compare [ownership and allocations with handwritten loops](bench/bootstrap.md#known-callbacks-and-safe-list-fusion). Keep dynamic callbacks and managed captures on the general path.
- [x] Benchmark `map`/`filter`/`fold` against [explicit `map_reduce`](bench/bootstrap.md#explicit-map_reduce-saves-two-intermediate-lists). The single pass saved 1,462,500 allocations on 650,000 items but changed output and panic order in the controls.
- [x] Fuse a total scalar `map`, `filter` or `map` then `filter` into `fold`. Preserve [effect order and the first trap](tests/bootstrap.py) when stages cannot move. `@noescape` alone is insufficient.
- [x] Lower known `Result` and `Option` map chains to branches and SSA joins. Keep escaping results boxed. Compare with [handwritten `case`](bench/bootstrap.md#result-and-option-chains) and [test](tests/bootstrap.py) early errors, skipped callbacks and cleanup. Don’t assume arbitrary `use` callbacks run once.
- [x] Share outer tag reads and identical literal or prefix comparisons (including their length checks) across arms without moving guards. Eliminate [temporary tuples and records](bench/bootstrap.md#match-tests-and-temporary-aggregates) used only for projections. Preserve field effects, failures and escaping boxes.
- [x] Lower direct `<>` and `string.append` chains to one sized allocation. Use bounds-checked, byte-aligned loads and stores for 8-, 16-, 32- and 64-bit numbers. [Measure both loops](bench/bootstrap.md#string-chains-and-aligned-bit-segments) and check shared strings, effect order, truncation and unaligned views.
- [x] Eliminate intermediate results and tails in [fixed-width integer matches](bench/bootstrap.md#fixed-width-bit-matches). Check the prefix length once and keep the backing bytes alive when a tail escapes.
- [x] Share [byte-length checks across distinct literals and prefixes](bench/bootstrap.md#shared-string-length-checks) in both LLVM backends. Preserve guard order and check embedded zeros and UTF-8.
- [x] Require matched before/after runs on both compilers. Record [allocation counts, peak memory, runtime, code size, clean builds](bench/bootstrap.md#0200-pipeline-and-nested-call-parity) and [edit latency](bench/editor.md#0200-measurements-across-four-projects). Include effectful and failing controls. Keep only measured wins that preserve behaviour, regardless of whether the source uses pipes or nested calls.

### 7. Ship both compilers and tools together

- [x] Extend the interpreter, native backends, both formatters and language servers, [Tree-sitter](tree-sitter-flint) and [editor integrations](editors) alongside each feature. Check [formatting round trips](tests/format.py), diagnostics, completion, rename and navigation across [aliases, labels and patterns](tests/lsp.py). Test stale interfaces after unsaved edits.
- [x] Run the [portable corpus](tests/gleam.py) in development and release builds on x86-64 and ARM64. Build the migrated compiler with the updated Zig compiler, then rebuild without Zig and compare stages 2 and 3. Run the migrated examples and publish the [compatibility matrix](GLEAM_COMPATIBILITY.md#0200-release-verification-matrix) with the release. Keep every native exception visible rather than counting skipped tests as passes.

## 0.21.0 · Catch mistakes in Flint programs with `flint lint`

Start with [tiles](examples/tiles/src/main.fl). In a scratch copy, replace the `case` that handles `array.set` with a bare `array.set(pixels, index, colour)` followed by `Board(next, selection, pixels)`. Verify that `flint check` accepts the edit even though it discards the updated pixels and ignores bounds errors. Require **one `discarded_result` warning** at the call, with help explaining how to handle `Ok` and `Error`. Restore the original and verify the warning clears. Build and run the restored example.

Use [Gleam’s conventions](https://gleam.run/documentation/conventions-patterns-and-anti-patterns/) as a source of ideas. Define each rule against Flint’s `.fl` syntax, standard library and native behaviour. Keep formatting in `flint fmt` and language errors in `flint check`. Lint settings must never suppress type, ownership, task or ABI errors.

### 1. Collect diagnostics without building an executable

- [x] Add `flint lint` and `flint lint --lib` to the [CLI](src/main.zig). Reuse [check-only compilation](src/compiler.zig) for project discovery, import resolution and type checking. Implement `front --lint` for projects the [self-hosted checker](compiler/src/check.fl) supports. Report findings only in project sources, once per source occurrence, regardless of how many callers or specializations use a function. Don’t link or publish build outputs.
- [x] Run syntax rules on source declarations. Collect resolved call targets, inferred types and pattern coverage during checking, before lowering loses the distinction between a discarded expression and a binding. Preserve source ranges through pipes and `use`. Skip rules that lack reliable facts after an error. Compare fresh and cached checks.
- [x] Give each rule a stable ID, group, default level and explanation. Report the file, range, level, ID, reason and suggested action. Sort by path, source position and ID. Return success for warnings alone and failure for denied findings, invalid configuration or compiler errors. Keep ordinary check and build behaviour unchanged.

### 2. Start with mistakes the checker can identify precisely

| Rule | Default | Report | Leave alone |
| --- | --- | --- | --- |
| `discarded_result` | Warn | A non-final, unbound expression of type `Result` | Returned, matched, passed along or explicitly discarded results |
| `discarded_update` | Warn | A discarded collection returned by `flint/array.set_or_keep` or `flint/dict.insert` | Same-named user functions and updates already covered by `discarded_result` |
| `unused_import` | Warn | An import or selective binding with no resolved uses | References in signatures, patterns and qualified calls |
| `wildcard_variant` | Allow | A final `_` standing for one remaining visible constructor of a closed custom type | Open-ended inputs, opaque types, guards and partial payload matches |
| `missing_annotation` | Allow | Missing parameter or return types on module functions, including inferred public interfaces | Anonymous functions and signatures the compiler already rejects |
| `unqualified_value_import` | Allow | Selective imports of functions or constants | Types, constructors and module aliases |

- [x] Test each rule with a triggering example and a similar valid program. Cover shadowing, renamed imports, nested blocks, callback returns and pipelines. For `wildcard_variant`, add a constructor after replacing `_` with an explicit arm and verify the compiler reports the missing case.
- [x] [Evaluate library panics, check-then-assert, redundant matches and naming conventions](bench/lint.md#four-candidate-rules-stay-disabled) separately. Document exceptions before enabling a rule. Require allocation or runtime measurements before recommending a performance rewrite. Don’t infer that a callback is pure or that the runtime can reuse a collection from syntax alone.

### 3. Make lint policy reproducible locally and in CI

- [x] Support `allow`, `warn` and `deny` for groups and rule IDs in `[lint]` in `flint.toml`. Apply defaults, manifest groups, manifest rules and then command-line overrides in order. Reject unknown names and levels with their location. Document each rule with a `.fl` example, a correction and a reason to allow it.
- [x] Test `flint lint --warn pedantic` with the opt-in rules above. Make `flint lint --deny warnings` fail on every enabled warning without enabling allowed rules. Run both commands against the same fixture and check output, exit status and unchanged source files.

### 4. Share findings and safe fixes with editors

- [x] Publish the same IDs and ranges from both language servers. Recheck unsaved sources, affected callers and manifest changes. Extend [editor tests](tests/lsp.py) to cover stale diagnostics, cancellation, UTF-16 positions and clearing a warning without saving.
- [x] Share edits between `flint lint --fix` and editor actions. Start with [unused import removal](src/quickfix.zig) and [inferred annotations](src/refactor.zig) where the type can be written in scope. Skip overlapping edits and edits that lose comments. Recheck proposed changes before writing, refuse stale files and verify a second pass changes nothing. Never guess how to handle an error or silently discard it.

### 5. Validate defaults on real Flint code

- [x] Run shared fixtures through Zig and the [bootstrap stages](tests/bootstrap.py). Compare IDs, levels, ranges, exit status and fixed sources on supported projects. Test native-only boundaries separately, including `flint lint --lib` on [clock](examples/clock). List unsupported cases explicitly.
- [x] Lint the self-hosted compiler, standard library and examples. [Report findings by rule](bench/lint.md), review false positives and narrow noisy rules or keep them opt-in. Compare cold lint time with `flint check` and measure warm edit latency and peak memory on the [editor workloads](bench/editor.md). Publish the results before making warnings a CI gate.

## 0.22.0 · Run Flint natively on Windows 10 and 11

Start from the [Windows backend proposal](proposals/windows-backend.md). Target `x86_64-windows-msvc` exclusively through the self-hosted compiler (`front`, installed as `flint.exe` on Windows) using Clang, `lld-link` and the Windows SDK / Visual Studio Build Tools. Because [compiler/src/llvm.fl](compiler/src/llvm.fl) emits target-neutral LLVM IR with no `target triple`, Windows needs neither Zig nor a COFF/Win64 port of the Zig compiler.

The release target is bootstrapping `flint.exe` from Linux-emitted `front.ll` on Windows 10/11, matching stage 2 and stage 3 self-builds natively without Zig, passing the C runtime tests, [bootstrap](tests/bootstrap.py), [LSP](tests/lsp.py) and [Gleam compatibility](tests/gleam.py) suites, and running `receipt`, `batch`, `directory`, `clock`, `lookup` and `tiles` natively on `windows-latest`.

### 1. Build the Win32 C runtime PAL and bootstrap stage 1 without Zig

The [integrated Windows run](https://github.com/iainh/flint/actions/runs/53074666318) passed on the combined Windows and 0.21 sources. The [live Zed check](#deferred-editor-checks) is deferred beyond 0.22.0.

- [x] Share the C17 runtime and use [Windows thread primitives](src/pal_thread.h), UTF-8 arguments, binary stdio, system randomness and non-blocking pipe reads. Exercise these paths in the [Win32 runtime tests](tests/windows.c).
- [x] Separate the [Windows filesystem](src/fs_win.c) and [process](src/process_win.c) implementations from [POSIX file operations](src/fs_posix.c) and [process launch](src/process_posix.c). Test long Unicode paths, drive and UNC roots, argument quoting, handle inheritance, environment access and stable `FileNotFound` errors.
- [x] Package [runtime archives](compiler/build-runtime.ps1) with `llvm-lib`, check the Windows C ABI and [link](compiler/src/link.fl) with Clang and `lld-link`. Start programs under the build lock, replace running executables and clean only recognized build outputs.
- [x] Emit `front.ll` on Linux and [bootstrap all three stages](.github/workflows/windows.yml) on Windows without Zig. Compare each stage’s LLVM byte for byte. Run the C tests and [exercise `new`, `check`, `fmt`, `clean`, `build`, `run`, `receipt`, `batch` and `directory`](tests/windows.py).

### 2. Support Windows LSP, editors and `watch`

- [x] Normalize `file:///c%3A/...` and `file:///C:/...` to the same drive path in [editor_path.fl](compiler/src/editor_path.fl). [Test](tests/bootstrap.py) drive and UNC paths, escaped separators, Unicode and Linux paths independently of the host OS.
- [x] Stop [project discovery](compiler/src/lsp.fl) at drive roots, recognize `.exe`, `.dll` and `.dll.lib` outputs in [watch mode](compiler/src/main.fl) and run [language server](tests/lsp.py) and [watch](tests/windows.py) checks on Windows.
- [x] Verify live diagnostics, hover, completion, formatting and cross-file rename in [VS Code](editors/vscode) on Windows. The [extension host test](tests/vscode.js) edits two unsaved files in a temporary copy of receipt.

### 3. Export Windows DLLs, port example networking and add Windows CI

- [x] Inspect symbols with `llvm-nm`, [link and publish](compiler/src/link.fl) the DLL and import library without a POSIX shell. Build the [clock host](examples/clock/build.ps1) and verify DLL unload, reload and `SQLITE_ABORT` behaviour.
- [x] Port [lookup](examples/lookup/c) to Winsock2. Verify `ok=9 cancelled=1 live_statements=0` and run [tiles](examples/tiles) with software OpenGL on Windows.
- [x] Run C runtime tests, three bootstrap stages, conformance, LSP, Gleam compatibility and examples in the [Windows workflow](.github/workflows/windows.yml). Check `.exe` and PE/COFF outputs.
- [x] Verify binary stdout and `LLVMRelocDefault` in the optional [flint-llvm.exe helper](compiler/emit.cpp) on Windows. The [native helper test](https://github.com/iainh/flint/actions/runs/53074666318/job/164350060644) compared file and pipe output, then linked and ran the COFF object. Bootstrap uses Clang directly.

## 0.23.0 · Add channels, actors and supervision inside task scopes

Start from the [concurrency API proposal](proposals/concurrency-api.md) and [DESIGN §§17–24](DESIGN.md#17-structured-concurrency). Keep Gleam’s message-passing ergonomics (`|>` builders, `use` scoping, typed send handles, composable selectors and OTP supervision trees) while anchoring every task, actor and supervisor in a lexical `task.Scope` or supervisor-owned `ChildScope` with bounded direction-typed MPMC mailboxes, two-endpoint `ReplyCell`s, ticket-counted resumable actors and zero-copy ownership transfer.

The release requires heterogeneous groups, timeouts, races, selection, scoped actors, native owners, Perceus reuse and supervision restarts on both compilers. The [lookup example](examples/lookup/src/main.fl) is an end-to-end release check. It owns its SQLite bindings and C dependencies. Neither compiler needs a SQLite module, an automatic import or a lookup intrinsic.

### 1. Complete unified task failures, heterogeneous groups, deadlines, racing and blocking offload

- [x] Let `task.scope` return any body value and `task.await` return the child's value directly. Propagate outer cancellation through intermediate calls and joins. Track ownership before entry, after entry, on completion and on abnormal exit in [scopes](src/task_scope.c) and [maps](src/task_map.c).
- [x] Return `TaskFailure` and `TryTaskFailure(e)` from [task operations](src/task.fl), retaining `RuntimeFailure` as an alias. Return heterogeneous tuples from `all` and `try_all`. Check [mixed signatures](tests/generic_tasks.py), application errors and recursive transfer of `TimeoutOutcome(a)` in [both compilers](tests/tasks.py).
- [x] Add `race`, `race_ok`, `is_cancelled`, `yield` and monotonic `with_timeout`. Test branch order, losing-branch cancellation and outer expiry during inner cleanup. Share the [reactor](src/reactor.c) across lookup and the [timer service](src/timer_service.c). [Test](tests/timer_service.c) cancellation during expiry and deadlines beyond `INT_MAX` ms and near `INT64_MAX` ns.
- [x] Bound [blocking work](src/blocking_pool.c) by threads, admitted jobs and captured bytes. Reserve completion storage before submission and drop refused captures on the submitting thread. [Test](tests/blocking_pool.c) a gated writer with one CPU permit, two simultaneous reads, capacity recovery and cancellation during a native call.
- [x] Distinguish cancellation before [callback entry](src/task_scope.c) from failure after entry. The shim releases inputs on refusal. Once the callback starts, it owns them. Both paths leave the output untouched and return `FL_ABNORMAL`. [Check scalar and managed inputs](tests/task_scope.c) under ASan and [cancel a `String -> String` map after entry](tests/tasks.py) on both compilers.
- [x] Replace the thread-local abnormal flag with [three-state `FlCallStatus`](src/task_failure.h) in [Zig](src/task_cancel.zig) and [Flint](compiler/src/task_await.fl). Keep two-state `FlInvokeStatus` at the [runtime boundary](src/task_scope.c). [Test indirect `@no_suspend` callbacks](tests/tasks.py) with cancellation before submission and after entry on both compilers. [Check single release and untouched outputs](tests/task_scope.c) under ASan.
- [x] Verify failure layouts and [native teardown reports on both compilers](tests/tasks.py). Preserve [cancelled siblings' cleanup failures](tests/task_scope.c) alongside typed errors or in place of a race winner or local timeout. [Order reports by input](tests/task_map.c) and deduplicate repeated occurrences without merging independent failures with the same code.

### 2. Add bounded channels, two-endpoint reply cells and single-arbiter selection

- [x] Add [bounded channels and one-shot replies](src/channel.fl) with separate send and receive ends. Support direct handoff at zero capacity. Distinguish a full channel waiter list from a shortage of replacement workers. Release [external objects](src/runtime.c) and notify waiters outside locks.
- [x] Let [selectors](src/select.fl) reuse events and commit one branch under a shared [arbiter](src/channel.c). Reserve all waiter slots before registration. Reject self-rendezvous and distinguish closed channels from a live timer or token.
- [x] [Test](tests/channel.c) registration, timer expiry, delayed notification, reply retirement and cancellation during a transfer. Exercise more waiting producers than worker stacks. Check inherited deadlines and exhausted replacement capacity [on both compilers](tests/channels.py).

### 3. Add resumable scoped actors and compiler-recognized native owners

- [x] Run lexical-right checks in [Zig](src/task_rights.zig) and [Flint](compiler/src/task_rights.fl) across all user modules, including projects without a `flint/task` import. [Test](tests/tasks.py) that projects cannot supply any of the five compiler-owned concurrency modules.
- [x] Check stored `select.map` and `select.select_map` transforms in [Zig](src/contracts.zig) and [Flint](compiler/src/contracts.fl). [Reject captures of other selectors](tests/channels.py) while allowing repeated waits with captured strings.
- [x] Add [scoped one-way receivers](src/actor.fl) with [transfer checks for state, messages and handler captures](tests/tasks.py), bounded FIFO mailboxes and `try_send`. Reserve a reusable scheduling ticket at launch. Process one message at a time, yielding after 32. [Test shutdown](tests/actor.c) during publication, active delivery, self-stop and checked `on_stop` cleanup.
- [x] Add [`send` and `send_within`](src/actor.fl) with FIFO admission, bounded waiters and cancellation. [Reject direct and aliased waits on the handler’s own mailbox](tests/tasks.py). [Test shutdown with parked senders and exhausted replacement capacity](tests/actor.c).
- [x] [Check self-deadlock](tests/supervisor.py) after resolving a supervisor `Name`: a handler that calls, or waits to send, through the `Name` of its own current generation gets the `SelfDeadlock` error instead of waiting on itself.
- [x] Verify [conditional Perceus reuse](bench/tasks.md) with exclusive state and shared snapshots, and check mutually referencing actors for leaks.
- [x] Add a distinct `server` builder with calls and messages in one FIFO. Share one deadline across admission and reply. Add `call`, `try_call`, `submit`, `try_take`, `await_ticket` and `cancel_ticket`. Reject `try_call` in `@no_suspend` callbacks. Follow the [shutdown protocol](proposals/concurrency-api.md#shutdown-ordering-call-linearization-and-perceus-reuse): close admission before `ReplyAndStop`, wake unread callers before waiting on the active handler and finish all drops before publishing `Stopped`.
- [x] Lend [`actor.NativeLoop`, `actor.RequestCancel`, `actor.WakeTarget` and `actor.NativeInterrupt`](src/actor.fl) as `@scoped` loans to positional `(init_arg, loop)` setup callbacks. Require `start_native` to be called directly with its own scope. In [Zig](src/contracts.zig) and [Flint](compiler/src/contracts.fl), reject suspension in setup and handlers, non-transferable init values and requests, and loans that are returned, stored, sent or captured across threads ([tests](tests/tasks.py)).
- [x] Run [native owners](src/native_owner.c) on dedicated threads. Publish `Live` on the first dispatch entry and map earlier exits to `StartError`, keeping each teardown report as its own occurrence. The launcher propagates ambient cancellation and a single joiner retires the owner: external shutdown stops admission, marks queued requests interrupted, calls the registered `NativeInterrupt` at most once outside locks and publishes `Closed` before dropping queued requests. Unread completions stay readable until taken or the last handle drops. Qualify `RequestId` by owner and generation and count unread completions against capacity. Let a handler end its owner with `DispatchCompletedAndStop` or `DispatchFailedAndStop`, closing admission with that reply. [Test](tests/native_owner.c) every pre-readiness exit, late setup and teardown failures, aborts, stale and foreign ids and aliases racing shutdown under ASan and TSan, and the [Flint API on both compilers](tests/tasks.py).

### 4. Add scoped supervision trees and benchmark work stealing

- [x] Give each supervised `ChildScope` generation one primary child. Restart independent recoverable exits, including native teardown errors and [checked entry refusals after cleanup](tests/actor.c). Keep guard faults and native memory corruption process-fatal.
  - [x] [`flint/supervisor`](src/supervisor.fl) ships `start_child_receiver`, `start_child_server`, all three strategies with `Temporary` exclusion, startup and `started_replacements` rollback, intensity escalation, cancellable backoff, `Factory` and generation-checked `named_worker` bindings, [tested](tests/supervisor.py) on both compilers.
  - [x] [`start_child_native`](src/supervisor.fl) starts a native owner as a generation's primary, rolls back on refused setup, restarts with its siblings and records teardown reports from every stopped generation [on both compilers](tests/supervisor.py).
  - [x] Let `DispatchFailedAndStop` end dispatch independently. [Verify](tests/supervisor.py) that teardown failure restarts a transient native child, rejects stale handles and preserves each generation’s report without restarting during shutdown.
- [x] [Test](tests/supervisor.py) concurrent `actor.call` traffic across child restarts and reverse-order scope shutdown with zero stale-generation commits.
- [x] [Benchmark the shared queue](bench/tasks.md#ready-cpu-jobs-and-external-submissions) on unstarted CPU jobs, excluding pinned continuations. Keep the current queue unless per-worker Chase–Lev deques improve throughput without increasing worker or external submission delays.

### 5. Validate native ownership with the SQLite lookup example

- [x] Check thread ownership in the [SQLite test shim](tests/sqlite.c). [Exercise concurrent connections](tests/owner.c) with an injected close failure on one connection and a genuine `SQLITE_BUSY` on the other. Use the live statement, finalize it and retry the close successfully.
- [x] Keep `sqlite3` in the [example manifest](examples/lookup/flint.toml). Add an [example-local connection provider](examples/lookup/c/connection.c) that retains ownership on `SQLITE_BUSY` and records numeric close failures on normal and abnormal exits.
- [x] Migrate [lookup.exchange](examples/lookup/src/lookup.fl) from handwritten C owner loops to two `actor.start_native_with_wake` owners with interrupt hooks. Keep the loopback driver in the example, borrow its loop and wake both request paths on conversion failure.
- [x] Run [lookup](tests/lookup.py) on both compilers. Require `retries > 0`, `ok=9 cancelled=1 live_statements=0`, gated callback cancellation and clean shutdown after an injected driver failure. [Measure cancellation-to-finalization latency](bench/lookup.md).

## 0.23.1 · Fix Windows supervision, long task blocks and recursive retries

- [x] Keep the full child index or managed supervisor label in the [task scope](src/task_scope.c). On 64-bit Windows, a C `long` loses the upper 32 bits of the label pointer. The [restart intensity test](tests/supervisor.py) reads the label after the children stop.
- [x] Run the [task suite](tests/tasks.py) in [Windows CI](.github/workflows/windows.yml) alongside the supervisor and channel tests. Cover checked callback returns, cancellation, actor shutdown, native owners and teardown reports in development and release builds.
- [x] Walk long blocks in the [self-hosted task passes](compiler/src/task_await.fl) without growing the stack or scanning the same prefix repeatedly. [Compile and run](tests/bootstrap.py) 100,000 statements and a scope with 20,000 statements before `task.await`.
- [x] Keep recursive calls in tail position when a `case` arm returns the result of a function that can suspend. The [Zig task pass](src/task_cancel.zig) now carries the checked result through empty joins, as the self-hosted compiler already did. [Retry a rejected actor call](tests/supervisor.py) 250,000 times in development and release builds.
- [x] Keep tasks that poll with `task.yield()` from blocking the work they wait for. In the [worker pool](src/pool.c), a yielding task gives its CPU permit to the next thread in line and starts queued work on another thread, adding up to `FLINT_MAX_WAIT_THREADS` when none is idle. [Test](tests/pool.c) a task polling for one that yielded to it, work queued behind twelve polling tasks and a parked job resuming among them. [Retry actor calls](tests/supervisor.py) across restarts without a timed pause.
- [x] Test [supervised restarts](tests/supervisor.py) without timed pauses. Wait for the supervisor to process a transient child's normal exit before checking that it stayed stopped. Refuse a handler at checked entry and verify that cleanup finishes before its replacement starts.
- [x] Test [native owner](tests/tasks.py) wakes through a live reactor and verify that only shutdown calls the interrupt callback. Run the [C protocol suite](tests/native_owner.c) with one and four workers on Linux and Windows.
- [x] Exercise Winsock readiness, rearming, partial reads and half-close in the [reactor suite](tests/reactor.c). Apply lint fixes on save in the [live VS Code check](tests/vscode.js) on both platforms.

## 0.24.0 · Integrate and validate compiler performance improvements

Reuse the changes from the separate performance checkout, including its `bench/bootstrap.py` harness, `bench/llvm-pipeline.md` measurements and regression tests. Compare the integrated compiler with its immediate predecessor on the same sources and hardware.

- [x] Integrate numeric and length lowering, LLVM attributes and metadata in both backends. Check boundary values, overflow and generated code with both compilers.
- [x] Remove redundant reference-count updates for borrowed reads, dictionary lookups and moves from uniquely owned fields. Check ownership with shared snapshots, final releases and cancellation paths.
- [x] Integrate faster diagnostics, contract imports and recursive type comparisons. Compare clean and incremental results after edits, errors and reversions.
- [x] Install and discover the optional ThinLTO helper and stream LLVM output from the self-hosted compiler. Verify fallback without the helper, small builds that bypass ThinLTO and byte-identical LLVM across all three bootstrap stages. Keep release ThinLTO at `-O2`.
- [x] Repeat clean build time, peak RSS, reference-count and application runtime measurements. Use the same fixed input with the helper and streaming each on and off. Publish the results with the bitwise, floating-point and immutable-data workloads.

Ownership tests pass with shared snapshots, final releases and cancellation. Loops don't borrow the lists they consume. A prototype that did [raised peak memory by 18–30%](bench/llvm-pipeline.md#loops-dont-borrow-their-lists) without a clear gain in speed.

With the work below, against 0.23.1 on the same source, clean self-builds take 12.46 s instead of 13.54 s, and self-compilation makes 94.7 million reference-count updates instead of 172.1 million. [Some builds are slower](bench/llvm-pipeline.md). These figures predate the last library ports out of C. Release ThinLTO stays at `-O2`: an earlier comparison found that `-O1` saved 6.9% on clean self-builds but slowed the floating-point workload by 38%.

### Make ordinary code allocate less

Work in this order. The proposals measured Flint 0.22.0 on the compiler's own parser. Measure each change again on the 0.24 compilers, and don't add savings from different baselines.

- [x] [Eliminate known closure allocations](proposals/closure-elimination.md) in standalone `result.try` calls, including `use`. Check skipped callbacks, evaluation order and managed captures. Measure fold allocations separately from per-item reference counts.
- [x] [Pass fields directly across branches](proposals/ghc-optimizations.md) and inline small producers into immediate matches. Check `lexer.comments` and `expr.named` for temporary boxes, duplicated work, failed guards and bounded stack use.
- [x] [Specialize recursive state](proposals/ghc-optimizations.md#split-recursive-state-into-worker-arguments) into worker arguments. Start with flat scalar records. Compare with handwritten loops and preserve shared snapshots before extending this to managed fields.
- [x] [Transfer an owned field](proposals/field-transfer.md) even when a match reads scalar siblings after it. Then evaluate [grouped transfer](proposals/field-transfer.md#transfer-several-fields-with-one-parent-release), measuring exclusive records and retained snapshots separately.
- [x] [Infer borrowed parameters](proposals/borrow-inference.md) for direct private readers, whatever they return. Compare with inlining before ownership analysis. Require the same per-byte reference counts with and without a helper. Verify tail calls and rebuild callers when a body edit changes ownership.
- [x] Finish [borrowing projected fields](proposals/field-projection-borrowing.md). Cover nested literal tests in the Zig compiler and explicit patterns in the self-hosted compiler. Retain escaping children before releasing the root.
- [x] [Specialize higher-order helpers](proposals/higher-order-specialization.md) through wrappers and unchanged recursive arguments in release builds. Keep the library rules for incremental builds, which can't see what other callers pass.
- [x] [Return a private function's `Result` in registers](proposals/ghc-optimizations.md#which-other-ghc-passes-fit-flint) to callers that only take it apart. Build the box for every other use.
- [x] [Match several values and call small functions](proposals/demand-analysis.md#what-024-does-instead) without building a tuple or `Result` that is taken apart at once. Keep the box when something else reads it. Preserve evaluation order and traps in unused operands. Leave the full demand analysis until a measured case needs it.
- [x] [Transfer exclusive closure captures and borrow repeated reads](proposals/closure-ownership.md) for the closures that remain. Preserve shared environments, escaping captures and worker cleanup. Measure each compiler against its own baseline.

### Move standard library policy out of C

Use the [runtime reduction proposal](proposals/reducing-c-runtime.md) to evaluate each port independently. Improve ordinary Flint expressions before adding a specialized API. Keep the native implementation when the replacement changes behaviour or loses on representative workloads.

- [x] Eliminate the temporary `Result` in an immediate `case bytes.get` without changing bounds errors. Measure allocations separately from borrowed reads.
- [x] [Port path operations](src/path.fl) and compare both compilers and interpreters. [Test both platforms' rules](tests/bootstrap.py) on every host.
- [x] [Parse integers and `task.read_ints` input](proposals/reducing-c-runtime.md#phase-2-let-the-parser-consume-tokens-directly) in Flint and delete `src/batch.c`.
- [x] [Port strings and their Unicode rules](bench/strings.md) to Flint and delete `src/string.c`.
- [x] [Move bit array segments and byte scans](proposals/reducing-c-runtime.md#phase-3-make-bitarray-the-binary-builder) into Flint.
- [x] [Move tokenization into Flint](proposals/reducing-c-runtime.md#phase-2-let-the-parser-consume-tokens-directly) for `task.read_ints`. [Check](tests/batch.py) error order, overflow and 100,000 numbers. The line scan is Flint too, and takes 1.3 to 5 times as long per line as the SIMD version did.
- [x] [Use ordinary `BitArray` construction](proposals/reducing-c-runtime.md#phase-3-make-bitarray-the-binary-builder) for the base16 and base64 codecs. Appends grow in place at aligned and unaligned widths, and [shared snapshots](tests/bit_array.c) keep their bits. `string.length` counts graphemes without allocating and reads static tables.
- [x] [Format and parse Floats](src/decimal.fl), [inspect values](src/inspect.fl) and [compare and hash them](proposals/reducing-c-runtime.md#equality-and-hashing-walk-values-in-flint) in Flint.
- [x] [Share filesystem policy](proposals/reducing-c-runtime.md#phase-4-share-platform-policy-without-leaking-handles) while keeping OS handles native. Verify filtering, ordering, invalid names and cleanup before deleting either implementation.

## After 0.24 · Make the Flint that replaced C fast

- [ ] [Compile a Flint byte scan to 16-byte steps](proposals/reducing-c-runtime.md#vectorize-byte-loops-in-the-compilers) in both compilers. Start with `bytes.skip_ascii_line`, `string.compare` and equality of bit arrays, which 0.24 moved out of C. Match or beat the C that they replaced, on lines from 0 to 1,000 bytes. Leave word and space scans scalar unless real parsing gets faster. Check every stopping offset around a vector boundary, never read past the end, and time it on ARM64.

- [ ] Format integers as fast as [the C that 0.24 removed](bench/conversions.md). `int.to_string` takes 5 to 10 times as long. Write pairs of digits, and fix what the loop costs in the compilers before adding an API.

## Deferred editor checks

- [ ] Verify live diagnostics, hover, completion, formatting and cross-file rename in [Zed on Windows](editors/zed/README.md#check-the-receipt-project) using the receipt project. Record the Zed and Flint versions tested.
- [ ] Verify highlighting, keyword completion, snippets, live diagnostics, hover, completion, navigation and formatting in [Notepad++ with NppLspClient](editors/notepad++/README.md#check-the-receipt-project) using the receipt project. Record the Notepad++, NppLspClient and Flint versions tested.

## What measurements can change

The [design experiments](DESIGN.md#what-the-prototype-must-demonstrate) use other tools and prototypes. They don't measure Flint. The [speed targets](DESIGN.md#7-what-counts-as-ultra-fast), including a private edit to a runnable executable in under 10 ms, are aspirations. **Publishing measurements is a gate. Hitting a particular time isn't.**

Record the machine, toolchain, corpus and cache state. Separate cold builds, warm disk-cache builds, resident edits through executable publication and editor diagnostics. Report median and p95 wall time, link time, repeated work, peak memory, executable size and application runtime including cleanup.

- After 0.2, consider [executable patching](DESIGN.md#each-executable-needs-its-own-history) only if full links dominate representative edits and a prototype improves end-to-end times. Compare alternating edits, interrupted writes and concurrent readers with fresh links. Keep a full-link fallback. No release depends on patching.
- After 0.5, compare arrays and vectors on undo histories and C calls. Require exclusive access along the entire path before reusing storage. Compare explicit service records with `needs` before adding syntax.
- After 0.7, measure blocked threads, stack memory, admission failures and cancellation through final cleanup. Compare native waits, operation records and fibres before committing to a suspension mechanism. Keep stack exhaustion fatal where cleanup cannot be guaranteed.
