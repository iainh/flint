# Using Flint

This guide covers installing, building, editor setup and validation. The [README](README.md) gives an overview.

Flint runs on x86-64 and ARM64 Linux with glibc. On both architectures, development builds emit ELF objects directly and reuse machine code across builds. Release builds optimize the whole program with LLVM. The [Windows port](#bootstrap-flint-on-windows) uses the self-hosted compiler and Clang. The [design](DESIGN.md) describes the longer-term language. The [roadmap](ROADMAP.md) tracks what works today.

New to Flint? Follow [Writing Flint](WRITING_FLINT.md) to build a command-line program that converts minutes to hours and minutes.

## Create your first project

On Windows, [install Flint and the Windows toolchain](#bootstrap-flint-on-windows). On Linux, install Git, a C compiler available as `cc` and the libc development files. On x86-64 Linux, put the [released `flint` binary](https://github.com/iainh/flint/releases/latest) on your `PATH`. On ARM64 Linux, [build Flint from source](#run-the-receipt-calculator). Install Clang 15 or later for release builds and C imports.

```sh
flint new hello
cd hello
flint check
flint run
```

Expect `Hello, world!`. `flint check` checks the project without linking or writing build outputs. `flint run` builds and runs it. Use `flint clean` to remove generated outputs and `flint <command> --help` for command usage.

Run `flint fmt` from the project root to format `.fl` files under `src/`. It keeps comments and string literals, uses two spaces per indentation level and prints each changed path. A syntax error stops the command before it writes any files. For CI, `flint fmt --check` lists files that need formatting and exits with status 1 without changing them. The compiler written in Flint supports `front --fmt` and `front --fmt --check`.

Run `flint lint` to find likely mistakes that `flint check` accepts, such as ignoring a `Result`. Warnings exit with status 0. Use `flint lint --deny warnings` to fail CI on warnings. Run `flint lint --fix` to remove unused imports or `flint lint --warn missing_annotation --fix` to add inferred types as well. Both language servers offer the same fixes. See the [lint rules](LINT.md) for examples and `[lint]` settings in `flint.toml`.

`flint new` requires a new directory. In an existing directory, run `flint init` or pass a path to `flint init`. It preserves existing sources and refuses to replace `flint.toml`. If both `src/main.fl` and `src/api.fl` exist, choose `--bin` or `--lib` explicitly. Both commands take the project name from the directory unless you pass `--name`. They ignore `build/` and initialize Git unless already inside a repository. Use `--vcs none` to skip Git or `--vcs git` to request a repository explicitly.

For a C library, run `flint new maths --lib`. In `maths`, run `flint check --lib` and `flint build --lib --header`. The sample exports `flint_add` in `build/maths.h`. See [calling Flint from C](#call-c-or-export-a-library).

## Run the receipt calculator

Install [Zig 0.17.1](https://ziglang.org/download/), a system C compiler available as `cc` and the libc development files. Start at the repository root:

```sh
zig build -Doptimize=fast
export PATH="$PWD/zig-out/bin:$PATH"
cd examples/receipt
printf '200\n' | flint run
```

Expect `tax=26 total=226`. The input is a signed decimal number of cents. Invalid input exits with status 1. Arithmetic traps print the source location and exit with status 70.

`flint build --timings` reports nanoseconds on stderr and writes `build/receipt` and `build/program.o`. `flint run` checks the current project and runs the executable it verified, even if another build replaces the file. If the sources change during linking, rerun the command. `flint interpret` evaluates the checked Core program without linking. `flint core` and `flint owned` print the two verified forms.

In a block, `-1` at the start of a new line starts a separate expression. If `count()` returns 5, a line containing `count()` followed by a line containing `-1` now gives −1. Write `count() - 1` for subtraction. Inline `count()-1` and a continuation line starting with `- 1` or `-x` still subtract.

## Match binary data

Use `<<...>>` to construct a `BitArray` or match fields in one. A size can refer to an earlier field. Here the first byte gives the payload length in bytes:

```flint
fn unpack(data: BitArray) {
  case data {
    <<n, payload:bytes-size(n), rest:bits>> -> Ok(#(payload, rest))
    _ -> Error(Nil)
  }
}
```

`bits` accepts any remaining length. `bytes` requires whole bytes. Short input and malformed UTF codepoints fail the pattern and let the next arm run. Tails and [byte slices](src/bit_array.fl) share the original buffer. See [the examples](tests/bit_arrays.fl) for signed fields, byte order, floats and UTF encodings.

## Read source files and run tools

Use `flint/args` to get the program arguments after `--`. `args.all()` omits the executable name and returns an error for invalid UTF-8. The [path functions](src/path.fl) work on names without touching the filesystem. [File operations](src/fs.fl) read and write arbitrary bytes. `fs.list` sorts names by byte value so a directory walk can report diagnostics in a predictable order.

Use `fs.read_limit(path, limit)` when the input must be smaller than `limit` bytes. It returns `Error("StreamTooLong")` as soon as it reads that many bytes. `fs.entries_with_suffix(dir, ".fl")` returns directories and regular `.fl` files in path order. It skips unrelated filenames before checking UTF-8.

```flint
import flint/bytes
import flint/fs
import flint/io
import flint/path

@native_only pub fn main() -> Nil {
  case fs.read(path.join("src", "main.fl")) {
    Ok(source) -> io.println_int(bytes.length(source))
    Error(message) -> io.println(message)
  }
}
```

This program prints its own size in bytes. `bytes.slice` can split a UTF-8 character. `string.byte_slice` rejects that range. Use `string.slice` for positions and lengths in grapheme clusters. `bytes.decode` returns one Unicode scalar and the next byte offset.

Use `bytes.get(data, i)` for a `Result`. Release builds don't allocate one when a `case` takes it apart at once. `bytes.get_or(data, i, -1)` never does. It returns 0 through 255 for a valid offset and the supplied fallback otherwise. The Flint lexer uses −1 so it can distinguish the end of input from a zero byte.

Use `dict.new()` for a dictionary of identifiers and a [writer](src/writer.fl) to build output one piece at a time. Each `writer.write` returns a new value, so you can reuse a saved prefix without changing it.

`process.run("cc", ["-c", "my file.c"])` passes the filename as one argument without a shell. It reads stdin from `/dev/null` and captures both output streams as bytes in memory. [The result](src/process.fl) distinguishes launch errors from exit codes and negative signal numbers. Use `flint run` for arguments, filesystem access and subprocesses. These operations require native execution and cannot run on CPU workers.

## Process a batch on CPU workers

From `examples/batch`, run:

```sh
printf '200 100 -199 0\n' | flint run
printf '200 100 -199 0\n' | FLINT_WORKERS=1 flint run --release
```

Both commands print `taxes=26,13,-25,0`. The [driver](examples/batch/src/main.fl) reads signed integers separated by whitespace until EOF. It prints nothing until all the taxes are ready. `concurrency: 2` limits the batch to two active callbacks, including cleanup. `FLINT_WORKERS` sets the process-wide CPU budget (1–256). A worker waiting for a child can run that child itself, so nested calls work with one permit.

Import `flint/task` in an executable. The [task API](src/task.fl) lets `task.map(items, work)` turn a `List(a)` into a `Result(List(b), task.RuntimeFailure)`. Results follow input order. `task.all { first(), second() }` returns `Result(#(a, b), task.RuntimeFailure)`, a tuple in expression order whose elements keep their own types. `task.try_all` needs every expression to return a `Result` with one shared error type and returns `Result(#(a, b), task.TryTaskFailure(e))`. `task.map_limit(items, work, concurrency: n)` rejects a non-positive limit even for `[]`.

Choose how to handle application errors. If `parse` returns `Result(Module, Diagnostic)`, `task.map(sources, parse)` keeps every result so you can [print diagnostics in source order](tests/generic_tasks.py). `task.try_map(sources, parse)` returns `Result(List(Module), task.TryTaskFailure(Diagnostic))`. The first observed error stops new work. The group waits for running callbacks before returning `Error(task.TryChildFailed(diagnostic, []))`. `try_map_limit` and `try_all` follow the same rule. Runtime problems, such as an invalid limit, arrive as `task.TaskFailure(Some(cause), teardown)`, which `task.RuntimeFailure` names; the `try_` variants wrap it in `TryRuntimeFailed`.

For dependent work, use `task.scope(fn(s) { ... })`. Bind each `task.start(s, fn() { ... })` to a local name. Children in one scope can return different types. For a child returning `String`, `task.await` returns the `String` itself. If the child can’t produce it, the body stops at that `await` and the scope returns `Error(task.TaskFailure(..))` after joining every child. A body returning `a` makes the scope return `Result(a, task.RuntimeFailure)`. Every branch must await or discard each handle exactly once. The scope still joins discarded children. See the [dependent calculation](tests/tasks.py).

When a group stops, for example because a `try_map` sibling failed, its running callbacks and every nested scope or map inside them stop too. Code can't catch that stop, and each level releases what it holds on the way out. A long loop can poll `task.is_cancelled()` or call `task.yield()`, which returns only while the task may keep running.

`task.race(first, second)` returns the first value either branch produces, then cancels and joins the other. `task.race_ok` waits for the first `Ok` and returns `Error(task.AllBranchesFailed(errors, []))` with both errors in branch order when neither succeeds. `task.with_timeout(body, within: ms)` returns `Ok(task.Completed(value))` or `Ok(task.TimedOut)`. An enclosing timeout with an earlier or equal deadline wins, and only it reports `TimedOut`. `task.blocking(work)` runs `@native_only @no_suspend` work, such as a blocking C call, on a bounded pool while the worker's CPU permit serves other tasks. When that pool is full, the work never starts and the result is `TaskWaitCapacityFull`.

The blocking pool defaults to 16 threads (`FLINT_BLOCKING_THREADS`), 64 queued or running jobs combined (`FLINT_BLOCKING_JOBS`) and 64 MiB of captured inputs (`FLINT_BLOCKING_BYTES`, in bytes). Each job reserves its capture budget until it finishes. The runtime rounds each allocation up to a power of two, counts shared values once per reference and skips immortal constants. This limit excludes results and memory allocated inside the callback.

Workers can exchange strings, lists, arrays and user-defined data. Flint rejects SQLite handles, task rights and functions inside worker inputs, outputs and errors. Worker callbacks can capture values that Flint can prove safe to share.

Tasks can also pass values while they run. [`flint/channel`](src/channel.fl) gives `channel.bounded(capacity: n)` a `Sender(a)` and a `Receiver(a)`. Any number of tasks can share either end. `send` waits while `n` values are buffered and `receive` waits while none are; `capacity: 0` hands each value straight to a receiver. Closing or dropping the last `Sender` lets receivers drain the buffer and then see `ReceiveClosed`. Dropping the last `Receiver` releases what is buffered. `channel.oneshot()` makes a `Reply(a)` that a task answers once and an `Awaiter(a)` that takes the answer with `await_reply(wait, within: ms)`. [`flint/select`](src/select.fl) waits for the first of several `on_receive`, `on_send`, `after` and `on_token` events, as in `select.new() |> select.select_map(select.on_receive(rx), wrap) |> select.wait`, and commits exactly one. Channel and reply payloads must be safe to share, like worker data. A waiting worker lends its CPU permit; up to `FLINT_MAX_WAIT_THREADS` (default 64) replacement threads keep the rest of the program running, and a wait that would need another returns a `*WaitCapacityFull` error instead. If a task's group stops while it waits, the wait doesn't return, as with `task.await`.

Use a [scoped receiver](src/actor.fl) when one handler owns state across messages. Build it with `actor.receiver(initial, on_message: handle)` and start it with `actor.start(builder, in: scope)`. `actor.send` waits for mailbox space, `actor.send_within` sets a time limit in milliseconds and `actor.try_send` returns immediately. Success means the mailbox accepted the message. When the scope body returns, the scope closes the mailbox, drops unread messages and waits for cleanup.

For request–reply, build `actor.server(initial, on_message: handle, on_call: answer)` and launch it with `actor.start_server(builder, in: scope)`. The resulting `Address` supports `actor.call(to: addr, request: query, within: 1000)`; use `actor.mailbox_of(addr)` for one-way sends. Messages and requests share one FIFO. The request handler returns `Reply(state, value)`, `ReplyAndStop(state, value)` or `FailAndStop(state, error)`. One call deadline covers admission and the reply; timeout does not undo an admitted request. `try_call` probes admission once but still waits for the reply. In `@no_suspend` code, use `submit` instead, then `try_take` or `await_ticket` elsewhere. Ticket aliases share one reply claim; a wait timeout or `cancel_ticket` retires it for all aliases without retracting the request. See the [runnable server and ticket examples](src/actor.fl).

To restart actors after failures, start a [supervisor](src/supervisor.fl) in the same scope: `supervisor.new(supervisor.OneForOne) |> supervisor.add(child) |> supervisor.start(in: scope)`. Each start callback gets its own `ChildScope` and starts one actor with `supervisor.start_child_receiver` or `start_child_server`. `OneForOne`, `RestForOne` and `OneForAll` choose which children restart; `Permanent`, `Transient` and `Temporary` choose which exits restart a child. A `supervisor.new_name("till")` bound with `named_worker` or `named_receiver` follows restarts: between generations, sends and calls return the `Restarting` error instead of reaching the old actor. Too many restarts within `max_restarts` stop the tree and fail the scope with `TaskSupervisorEscalated`. `start_factory` starts children on demand with `spawn_child` and `stop_child`. See [restarting the till](WRITING_FLINT.md#restart-the-till-when-it-fails).

In programs that import `flint/task`, standard I/O can block the last CPU worker. Flint infers `@native_only` for private helpers such as `print_taxes` and for private functions that call them. Mark public callers such as `main` explicitly. Passing `print_taxes` to a worker-safe callback slot would still fail even inside a native-only function. The Core interpreter and `--lib` do not run tasks.

## Serve ten concurrent SQLite lookups

Install Clang and the SQLite development package. From `examples/lookup`, run:

```sh
FLINT_WORKERS=1 flint run -- --self-test
FLINT_WORKERS=1 flint run --release -- --self-test
```

Both commands print `ok=9 cancelled=1 live_statements=0`. The first `--` ends Flint's options. The [driver](examples/lookup/src/main.fl) uses `args.matches` to check for exactly one program argument.

The [lookup example](examples/lookup/src/lookup.fl) starts two `actor.start_native_with_wake` owners inside a task scope. Each opens, uses and closes its own [SQLite connection](examples/lookup/c/connection.c) on one thread. Both notify the same [loopback TCP driver](examples/lookup/c/lookup_shim.c) when results arrive. SQLite is a dependency of the example alone.

A timer requests cancellation while one query waits inside SQLite. The other nine clients must receive the right names before the driver releases that query. The owner finalizes its statement before reporting cancellation. If the driver fails, scope shutdown interrupts the blocked query and joins both owners.

`lookup.exchange` accepts 1–64 integer keys, a zero-based cancellation index and a batch converter that maps keys on `flint/task`. It returns replies in input order, the live statement count, the number of full-queue retries and the time from cancellation to observed finalization in nanoseconds. Invalid indices, missing rows and runtime failures return `Error(Nil)`. This is a test fixture, not a general database server.

The public `main` needs `@native_only` because it waits for socket events. The key conversion runs on a CPU worker via `flint/task`, so its captures must be safe to share and cannot be `@native_only`. See the [measurements](bench/lookup.md) for thread counts and cancellation times.

## Cross-compile the calculator for ARM64 Linux

Keep Zig 0.17.1 and Clang 15 or later with AArch64 support on `PATH`. Install `qemu-user` to run ARM64 binaries on x86-64. From `examples/receipt`:

```sh
flint build --release --target aarch64-linux-musl
printf '200\n' | qemu-aarch64 build/aarch64-linux-musl/release/receipt
```

Expect `tax=26 total=226`. You can copy `receipt` to ARM64 Linux and run it directly. Flint embeds the ARM64 runtime and uses `zig cc` to link musl statically. The first link can take longer while Zig builds its libc cache. The target machine needs neither Flint nor a dynamic loader.

The `aarch64-linux-musl` target supports release executables and scalar C imports from local and musl headers. External link libraries, `--lib` and `flint run` remain host-only. Run `flint build` without `--target` to return to the host architecture. The host output stays in `build/receipt` and both targets can share the cache directory.

If the project itself is named `aarch64-linux-musl`, the host executable occupies `build/aarch64-linux-musl`. Flint puts the ARM64 executable in `build/.targets/aarch64-linux-musl/release/` instead. If an older cross-build already created a directory at the host path, move it aside before building for the host.

## Look up a user in SQLite

Install Clang and the SQLite development files (`clang` and `libsqlite3-dev` on Debian). With `flint` on your path, run these commands from the repository root:

```sh
cd examples/directory
printf '7\n' | flint run
printf '8\n' | flint run
```

Expect `Ada`, then `not found`. Each run seeds a temporary file, reopens it for a parameterized query and removes it before printing. The [query](examples/directory/src/main.fl) uses `use` to pass the rest of the block as a callback. `x |> f(y)` calls `f(x, y)`. The [providers](examples/directory/src/sqlite.fl) declare `@scoped pub opaque type` handles and finalize the statement and close the connection on success and error. A closure can keep copied text but cannot keep the statement.

`@borrow` parameters and `@noescape` callbacks cannot escape through the result or a retaining call. `@native_only` restricts where a function can run. `@no_suspend` rules out suspending calls. The two checks also apply to callbacks passed through `result.try` and `result.map_error`.

## Run the sales report with both backends

Use Clang 15 or later for `--release`. With the SQLite development files installed, start at the repository root:

```sh
cd examples/sales
flint run
flint run --release
```

Both commands print `rows=3 net=101 tax=14`. The [report](examples/sales/src/main.fl) copies the first column into a `List(Int)` with `sqlite.query_ints` and closes the database. It then calculates 13% on each sale, truncating towards zero. The three tax amounts are 26, −25 and 13. Taxing the net instead would give 13.

Use `[first, ..rest]` to prepend an item or match a non-empty list. The new list shares its tail with `rest`. Import `flint/list` for `map`, `reverse`, `fold` and `fold_right`. `map` calls its function from left to right. Both folds pass the accumulator first. `fold_right` visits the last item first.

If you only need a total, calculate each value inside the fold. The [sales report](examples/sales/src/main.fl) uses `list.fold(rows, 0, fn(total, amount) { total + amount * 13 / 100 })` to avoid a temporary list of taxes. Keep `map` and `fold` separate when every transformation must finish before the first fold step runs.

## Speed up large release builds

`flint build --release`, `flint run --release` and the self-hosted compiler’s `--build` use LLVM. For native builds with at least 4 MiB of LLVM IR, Flint can optimize four partitions with two concurrent ThinLTO jobs. Install LLD for Clang and use matching LLVM versions.

For [lower peak compiler memory](bench/native/README.md) on native builds below 4 MiB of IR, run `zig build llvm` and put `zig-out/bin` on `PATH`. Both compilers can then use `flint-llvm` to optimize the module at `-O2` and emit a position-independent object. The self-hosted compiler needs the packaged runtime (`sh compiler/build-runtime.sh`) and `cc` for this path. The helper links LLVM statically and adds about 39 MiB to the toolchain, not to each program.

Native `zig build` installs `flint-thinlto` for [faster partition preparation](bench/bootstrap.md) when it can build the helper. Both compilers try `PATH` first. `flint` then checks beside its executable. `front` checks its toolchain root and `zig-out/bin` under that root. If the helper is missing or fails, both compilers try `llvm-extract`, `llvm-split` and `opt` instead.

Building either optional helper requires a C++ compiler (`CXX` or `c++`), `llvm-config` and LLVM development headers and libraries. We tested LLVM 19. Run `zig build thinlto` to require the partition helper and report build failures. Cross-compilation and builds without compatible tools use whole-module Clang `-O2`.

ThinLTO reuses optimized partitions in `build/.flint-cache` when their code and dependencies still match. LLD periodically prunes its entries to a 256 MiB target. Both compilers rebuild constant data and run a full link even on a cache hit. `flint clean` clears both development and release caches.

Flint drops an arithmetic check only when it can prove the operation safe. For example, in a countdown from a nonnegative `i`, `(i % 10000) * 13` fits in `Int`, but adding it to an unknown total still needs an overflow check. Eligible countdowns test the sign once and keep the signed path for negative inputs. See the [countdown measurements](bench/ranges.md).

## Undo a tile edit

Install the [raylib 5.5](https://github.com/raysan5/raylib/wiki/Working-on-GNU-Linux) headers and shared library where Clang and the system loader can find them. With an X11 display and OpenGL available, run these commands from the repository root:

```sh
cd examples/tiles
flint run
```

Click two blank tiles to paint them blue. Press **U** to undo the second click. Paint a third tile. The first and third tiles should now be blue, and the second should stay blank. Click a blue tile to clear it. Press **Escape** to close the window.

The [editor](examples/tiles/src/main.fl) stores tile colours in `Dict(Int, Int)`, selected positions in `Set(Int)` and the frame in `Array(Int)`. Each edit saves all three roots. Undo restores the previous roots. The [raylib adapter](examples/tiles/c/tiles.c) draws the 48-tile bitmask and polls input on the native main thread.

Import `flint/array` for `array.new(length, initial)`, `length`, `get` and `set`. Non-positive lengths give an empty array. Indices start at zero. Reads return `Ok(value)` and edits return `Ok(updated_array)`. Both return `Error(Nil)` outside the array. An edit copies a shared buffer so older versions keep their values.

Use `array.set_or_keep(items, index, value)` when you want the updated array on success and the original array on a bounds error. If this call is the last use of an unshared array, native code can update one slot in place. Keeping `items` for a separate `Error` branch forces a copy even on success.

Import `flint/dict` or `flint/set` and start with `dict.new()` or `set.new()`. Each `insert` or `delete` returns a new collection. Use `dict.get` for a `Result` or `set.contains` for a `Bool`. Keys use structural equality and hashing, so two independently built values can identify the same entry. For a custom comparison such as matching users by ID, use the ID as the key.

`dict.from_list([#("Ada", 1), #("Ada", 2)])` keeps the last value, so `dict.get` returns `Ok(2)` for `"Ada"`. `dict.merge(left, right)` prefers the right value. Use `dict.combine(left, right, fn(old, new) { old + new })` to decide how to combine duplicates. `dict.to_list` and `dict.fold` make no guarantee about traversal order. See the [dictionary functions](src/dict.fl) and [snapshot tests](tests/persistent.py).

## Call C or export a library

Declare headers and libraries in `[c.name]` sections as in the [directory manifest](examples/directory/flint.toml). Import `c/name` for raw C calls such as `unsafe { sqlite.sqlite3_libversion_number() }`, or wrap a C shim in a project module with `@scoped pub opaque type` handles as in [examples/directory/src/sqlite.fl](examples/directory/src/sqlite.fl). Raw calls make their caller native-only. Flint infers this for private helpers. Public callers must declare `@native_only`.

A section can also compile C files and discover installed libraries ([C dependencies](proposals/c-dependencies.md)). Paths are relative to `flint.toml` and must stay inside the project. Arrays may span lines and end with a comma:

```toml
[c.transport]
headers = ["c/transport.h"]
sources = ["c/transport.c"]
include_dirs = ["c/include"]
defines = ["WIRE_V2", "BUFFER=4096"]

[c.sqlite]
headers = ["sqlite3.h"]
pkg_config = "sqlite3"
min_version = "3.35.0"
provider = "bundled"

[c.sqlite.bundled]
sources = ["vendor/sqlite/sqlite3.c"]
include_dirs = ["vendor/sqlite"]
link = ["m", "pthread"]
```

`include_dirs` and `defines` apply to that section's header import and C files only. `pkg_config` runs `PKG_CONFIG` (default `pkg-config`) and appends `link` names after its libraries. A section with a `[c.name.bundled]` child uses the installed library by default. `provider = "bundled"`, `--c-provider sqlite=bundled` and `--system-libs` choose a recipe for `build`, `run`, `check` and `watch`. Flint never falls back to the other recipe. `CLANG`, `CC`, `CPPFLAGS`, `CFLAGS` and `LDFLAGS` apply to native builds, except options that change the target ABI or output. `--verbose` prints the selected tools, providers, module versions and commands. `--lib` and `--target aarch64-linux-musl` accept only `headers` and `link`.

Clang checks header dependencies on each build. Raw calls support signed integers up to 64 bits, unsigned integers up to 32 bits, booleans and `void` results. Narrowing uses C conversions. Pointers, floating-point values, variadic calls and retained callbacks are outside this interface. Use `flint run` for foreign calls; the Core interpreter cannot execute them.

To call Flint from C, put a declaration such as `@export(c, "negative") pub fn below(n: Int) -> Bool { n < 0 }` in `src/api.fl`. Run `flint build --lib --header`. For a project named `probe`, this produces `build/probe.h`, `build/libprobe.a` and `build/libprobe.so`. No `main` is required. The [C caller test](tests/exports.py) shows how to link both forms. Parameters accept `Int` and `Bool` (`int64_t` and `_Bool`); a `Nil` result maps to `void`. Each library defines only its exported names, so one program can link several Flint libraries. An export can't reuse the name of a C function that the library calls itself, such as an imported function or `mkostemp` in the SQLite support code.

Use `--header` to create the header. Later library builds refresh it even if you omit the flag. Keep hand-written headers outside `build/`. Flint restores the previous libraries if a replacement fails. Wait for the build to finish before linking a host because the three files change one at a time.

## Host a Flint clock in SQLite

Install GNU Make, a C compiler, binutils and the SQLite development files. From `examples/clock`, run:

```sh
flint build --lib --header
make run
```

The [C host](examples/clock/host.c) prints `hours=9,17,17 destroyed=3`. It registers a fixed clock showing 9, replaces it with one showing 17 and tries an invalid registration. SQLite destroys the rejected context before returning and keeps the second clock. Closing the database releases that clock. Each registration has its own destruction counter.

The [Flint library](examples/clock/src/api.fl) exports a factory that takes an `Int` and a reader that borrows the resulting record and returns an `Int`. Both must be worker-safe and cannot suspend through C. This first managed interface supports one record type per library, with one constructor and one or more `Int` or `Bool` fields. Use a non-reserved C identifier for the project name. Flint uses it to prefix the runtime functions and opaque types in the generated header. Link with `-pthread`.

The runtime holds a CPU permit while the factory or reader runs. Keep standard I/O in the host. A callback that calls `io.read_line()` through a helper can still block the last permit, even with `@no_suspend`. Flint rejects that call when checking the library.

The host creates a runtime with a positive CPU permit count. A checked call writes its output only on success. Nested calls on the same thread and runtime borrow the current permit. If admission has closed, the permit budget is full or the context belongs to another runtime or thread, the [SQLite adapter](examples/clock/clock_sqlite.h) reports `SQLITE_ABORT` without calling Flint. The adapter gives SQLite ownership on both successful and failed registration.

**Keep the runtime, context and code live until every dispatch returns.** A zero active count excludes callbacks that haven't reached admission yet. Close admission, stop dispatching queries, let outstanding calls return and close SQLite on the owner thread. Its destructor can drop the context after admission closes. Free the runtime only after all contexts and calls have drained, then unload the library. See the [shutdown test](tests/clock.c) and [library measurements](bench/clock.md).

Use `flint watch --lib --header` to rebuild the library after a save or `flint watch --stdio --lib --header` to request builds by line. `flint editor --lib` checks unsaved library edits without producing files. Run `make run` again to relink the host with a changed archive.

## Try an incremental build

In `examples/receipt`, run `flint build --timings`, change `13` to `15` in `src/pricing.fl` and run the command again. On the first such edit, `checked` and `generated` should each list only `fl_pricing_calculate_tax`. Input `200` now gives `tax=30 total=230`. Restore `13` to reuse the earlier result.

`checked` lists functions that needed fresh Core checks and lowering. In development, `generated` lists functions that needed machine code. In release builds, it lists all functions submitted to LLVM, including those in cached partitions. Each build still checks capture contracts, infers and specializes types, verifies IR, inserts ownership operations and assembles an object. Delete `build/.flint-cache` between processes to force a cold build. Treat that directory like other executable build products: only reuse it from trusted sources.

An unchanged development build can skip linking with the [supported system GCC and GNU ld layout](src/link_cache.zig). Flint checks the source, object, tools, system dependencies and published files. A hit leaves output timestamps alone, so Make can reuse a C host too. Look for `link_ns=0` and `bytes_written=0`. Source edits, C imports, custom compiler wrappers, other toolchains and release builds still use a full link. See the [link measurements](bench/linking.md) for timings and limits.

`check_ns` includes parsing and resolution, imports, callback contracts, specialization and semantic checks. `ownership_ns` includes IR verification on native builds. `publish_ns` includes `link_ns`, the time spent running external link tools. Don't add these subtotals to their parents.

`flint watch` builds immediately and checks Flint sources and the manifest every 100 ms. It checks C headers and retries failed links about once a second. A failed build reports the error and leaves the previous executable intact. `flint watch --stdio` instead builds once per input line and writes one JSON report per build.

`flint editor` uses the same [Zig compiler module](src/compiler.zig) with a private memory cache. Send one JSON object per line to check an unsaved file or `{}` to check disk sources. Each request starts from disk and neither links nor writes files. For example, these two requests report a type error and then check the saved calculator:

```sh
flint editor <<'EOF'
{"path":"src/pricing.fl","text":"pub fn calculate_tax(amount: Int) -> Int { False }"}
{}
EOF
```

## Check unsaved files in an editor

Put `flint` on your `PATH` and open the folder containing `flint.toml`. Choose [Neovim](#neovim), [Helix](#helix), [Zed](#zed), [VS Code](#vs-code) or [Notepad++](#notepad). All five setups start `flint lsp` for `.fl` files by default.

### Neovim

Add this to `init.lua` in Neovim 0.11 or later:

```lua
vim.filetype.add({ extension = { fl = 'flint' } })
vim.lsp.config('flint', {
  cmd = { 'flint', 'lsp' },
  filetypes = { 'flint' },
  root_markers = { 'flint.toml' },
})
vim.lsp.enable('flint')
```

To use the [server written in Flint](compiler/src/lsp.fl), set `cmd = { 'front', '--lsp' }`.

To format on save, add this after `vim.lsp.enable('flint')`:

```lua
vim.api.nvim_create_autocmd('BufWritePre', {
  pattern = '*.fl',
  callback = function(event)
    vim.lsp.buf.format({ bufnr = event.buf, name = 'flint', async = false })
  end,
})
```

In insert mode, press `Ctrl-X Ctrl-O` to request completion. To see inferred types and ownership hints in the current buffer, run `:lua vim.lsp.inlay_hint.enable(true, { bufnr = 0 })`. Use `false` to hide them.

For a function snippet, save this as `after/ftplugin/flint.lua` in your Neovim configuration. Press `Ctrl-G f` in insert mode and use `Tab` to move between fields.

```lua
vim.keymap.set('i', '<C-g>f', function()
  vim.snippet.expand('fn ${1:name}(${2:x}: Int) -> Int {\n  ${0:x}\n}')
end, { buffer = true })
```

### Helix

Add this to `~/.config/helix/languages.toml` on Linux or to `.helix/languages.toml` for one project:

```toml
[language-server.flint]
command = "flint"
args = ["lsp"]

[[language]]
name = "flint"
scope = "source.flint"
file-types = ["fl"]
roots = ["flint.toml"]
comment-tokens = "//"
indent = { tab-width = 2, unit = "  " }
language-servers = ["flint"]
```

To format on save, add `auto-format = true` under `[[language]]`. Both editors format only the open buffer and leave it unchanged if it has a syntax error.

To use the server written in Flint, set `command = "front"` and `args = ["--lsp"]`. Run `hx --health flint` to check that Helix finds the executable. Restart Helix, open `examples/receipt/src/main.fl` and press `gd` on `calculate_tax` to jump to `pricing.fl`. Diagnostics and navigation work without a Tree-sitter grammar.

In insert mode, press `Ctrl-X` to request completion. Run `:set-option lsp.display-inlay-hints true` to show hints or use `false` to hide them.

For a simple function template, add this macro to the project’s `.helix/config.toml`. On a blank line in normal mode, press `Space` then `;`. This binding applies to all file types in the project.

```toml
[keys.normal.space]
";" = "@ifn name(x: Int) -<gt> Int { x }<esc>"
```

### Zed

Follow the [Zed setup](editors/zed) to prepare the Tree-sitter grammar and install the development extension. Open a `.fl` file and check that the language selector says **Flint**. Type `fn`, `main` or `case` to try the snippets.

### VS Code

Install the [Flint extension](editors/vscode) with **Extensions: Install from VSIX…** and open a trusted project. The extension includes TextMate highlighting and `fn`, `type` and `case` snippets. To switch to the self-hosted server, set `flint.server` to `front` and run **Flint: Restart Language Server**.

### Notepad++

On Windows, follow the [Notepad++ setup](editors/notepad++) to import the highlighting, keyword completion and snippet files and configure the third-party NppLspClient plugin to run `flint.exe lsp`. Open the project with **File > Open Folder as Workspace…** so the server finds `flint.toml`. NppLspClient has no rename command.

### Try unsaved changes

For `front lsp` (also `front --lsp`), put `front` on your `PATH` or use the absolute path to `compiler/build/front` from a source checkout. The server runs its own parser, checker and verifier. Projects with C imports also need Clang to read headers. Use `front check --lib` to validate the exported C interface against the runtime.

Open both [receipt](examples/receipt/src) files. Change `pricing.calculate_tax` to `pricing.new_tax` in `main.fl`. The server reports the unknown name. Change the declaration in `pricing.fl` to `new_tax` and the error clears, even if neither file is saved. A separate `flint build` still uses the saved files.

The server finds the nearest manifest for each local file. A project with `src/api.fl` and no `src/main.fl` uses library checks. Open documents override disk contents until you close them. The server reads other files on each check and requests file notifications from clients that support dynamic registration. It never links or writes build outputs. As with `flint check`, projects with C imports need Clang.

Both servers accept full-document changes and report the first compiler error per project with UTF-16 positions. If your editor supports related locations, a duplicate declaration points back to the first declaration. The servers check for newer versions of the same document between compiler phases and before publishing diagnostics. A request or an edit to another document keeps its place in the queue.

In the unsaved example above, go to definition on `new_tax` to jump to `pricing.fl`. Hover over `tax` to see its inferred type. Both servers also support type definitions, references, occurrence highlighting, document outlines, workspace symbols, direct callers and callees, and folding.

Both servers reuse unchanged declarations and standard library data across edits. Rename and find references check the declaring module and its direct importers, including closed files. You can still navigate intact declarations while typing an incomplete function, though some inferred types may be missing.

To inspect the last completed check in Neovim, run this in an open Flint buffer:

```vim
:lua vim.lsp.buf_request(0, 'flint/checkStats', { textDocument = vim.lsp.util.make_text_document_params() }, function(err, result) vim.print(err or result) end)
```

The request reads the project’s last result without triggering another check. `elapsedNs` measures server time before publishing diagnostics, `ok` reports success and `parsedFiles` counts fresh parses. Read `checked` with `unit`: Zig counts functions that missed the body cache, while Flint counts project modules submitted for checking. `reason` explains what the server reused, why it had to recheck work or where it stopped. An unopened file returns `null`.

Both servers keep checked dependencies in memory. Changing an imported declaration can invalidate its callers even when the editor sends no new text for those files. The Zig server can also reuse C declarations with the host system Clang on Linux. It checks header contents and include paths, including missing files. Custom drivers, include path overrides and unsupported preprocessor directives fall back to Clang. See the [diagnostic measurements](bench/editor.md).

Type `pricing.` to complete public functions and constructors. Both servers also complete locals and import paths. Selecting a suggestion from a missing module can add the import and qualify the name in your buffer. Signature help tracks the active argument in nested calls and pipelines. It uses named declarations, so it can’t show the signature of an inferred local callback. An incomplete block can also hide local suggestions if the parser can’t recover its scope.

Editors that support semantic tokens can distinguish types, constructors, functions and variables. Optional hints show inferred types after bindings and ownership before uses. In `string.append(text, text)`, if this is the last use of `text`, the first argument **retains** a reference and the second **transfers** the original. A **borrow** observes the value without taking ownership. These hints describe source-level uses. The compiler may optimize away copies, and the Zig server omits uncertain transfers across branches and closures.

For standard library definitions, keep the archive’s `src/` beside the executables or the Zig installation’s `lib/flint/` beside `bin/`. Compiler intrinsics such as `flint/io` have no source file. Only `flint lsp` can jump to an imported C function’s original header. See the [editor timings](bench/editor.md) and [Tree-sitter setup](tree-sitter-flint).

### Rename and refactor

Place the cursor on `calculate_tax` in [receipt](examples/receipt/src/main.fl). Press `grn` in Neovim or `Space r` in Helix and enter `sales_tax`. The editor updates the declaration in `pricing.fl` and the call in `main.fl`. Rename follows resolved references, leaving shadowed names, comments and strings alone. It skips external declarations and rejects conflicting names. Fix syntax errors first so the server can find every reference.

Press `gra` in Neovim or `Space a` in Helix for code actions. Both servers offer these edits:

- On a qualified name, add a missing import. On an unused import, remove it.
- On `case`, add missing arms for simple patterns. On an unknown local function or type name, create a declaration. Replace placeholder bodies with your implementation.
- On a function name or parameter, insert its inferred type when the server can express it in the signature. `let` bindings and patterns only support hints.
- Select a complete expression to extract a binding or private function. The binding stays in a block at the original evaluation site. The function takes the selected expression’s local variables as arguments.
- Select a complete call or pipeline to switch between forms such as `sub(tap(8), tap(3))` and `tap(8) |> sub(tap(3))`. Both evaluate `tap(8)` first, exactly once.

## Write a project

Use a `flint.toml` with a quoted `name` and optional `version`, as in [receipt](examples/receipt/flint.toml). Put `pub fn main()` in `src/main.fl`. It takes no arguments and can return any type. The shell ignores the return value, including integers. To report a failure, import `flint/process` and call `process.set_exit_status(1)`. Execution continues and the last status wins. Normal completion defaults to zero. Import `src/shop/price.fl` as `import shop/price` and call its public functions as `price.name(...)`.

Use `as` to rename a module or a selected name. Import a type with `type` and its constructors separately. For example, this program prints `Ada`:

```flint
import flint/io.{println as show} as _
import flint/option.{type Option as Maybe, Some, None}

type Guest = Maybe(String)
const guest: Guest = Some("Ada")

pub fn main() {
  let name: Maybe(_) = guest
  case name { Some(text) -> show(text) None -> show("Visitor") }
}
```

`as _` drops the module qualifier and keeps the selected names. `Guest` is another name for `Option(String)`, so it needs no conversion. The `_` in `Maybe(_)` asks Flint to infer the element type. A block ending in `let` returns the assigned value, even when the pattern unpacks it. Use `pub const` or `pub type` to make a constant or alias available to importers.

Flint infers omitted parameter and return types, including on public functions and `main`. Module functions such as `pub fn id(x) { x }` can take a different type at each call. A local `let f = id` fixes one type for `f`. Match variants with `case`, including `Ok(value)` and `Error(reason)` for `Result`. The [receipt source](examples/receipt/src/main.fl) shows the I/O, integer and string modules.

Constructors take up to 64 fields. Labels let you pass them by name and read them back with `.`. In `by amount`, callers use `by:` and the function body uses `amount`.

```flint
type Stock { Stock(name: String, count: Int) }

fn restock(item: Stock, by amount: Int) {
  Stock(..item, count: item.count + amount)
}

fn example() {
  let name = "tea"
  let old = Stock(count: 2, name:)
  let new = restock(old, by: 3)
  let Stock(count:, ..) = new
  #(old.count, count).1
}
```

`name:` is shorthand for `name: name`. Put positional arguments first. Labelled arguments can follow in any order, but Flint evaluates them in declaration order. An update evaluates its base once and leaves the original unchanged. In a pattern, `..` skips the remaining fields. Tuple indices start at zero, so the example returns `5`.

Use `pub opaque type Box(a) { Wrap(value: a) }` to export the type while keeping its representation private. Only the defining module can construct, unpack or update a `Box` or read its fields. Export functions such as `new` and `read` for callers.

Put `@deprecated("Use new instead")` before a function, constant, type or individual variant. The compiler and editor warn at each use without rejecting the program. Deprecate either the whole type or individual variants, not both.

`Int` ranges from −9,223,372,036,854,775,808 to 9,223,372,036,854,775,807. Write `1_000`, `0b1111`, `0o17` or `0xF`. Out-of-range literals fail to compile and integer overflow traps at runtime. `Float` uses IEEE 754 binary64. Write a decimal point even with an exponent (`3.0e-4`) and use dotted operators such as `+.`, `*.`, `/.` and `<=.`. Import `flint/float` for `float.max` and `float.ceiling`. The operators `/`, `%` and `/.` return zero for a zero divisor. Use `int.remainder` to get `Error(Nil)` instead.

`==` and `!=` compare the contents of lists, tuples, records and variants, including nested values. `-0.0 == 0.0` is true. Functions and native handles have no structural equality, even inside a record.

`int.parse` returns `Result(Int, Nil)`. Use `result.unwrap(int.parse(text), 0)` for a default or match `Error(Nil)` to report a problem. `string.drop_start`, `string.drop_end` and `string.reverse` count Unicode grapheme clusters, so combining accents stay with their letters. `string.byte_length` and `string.byte_slice` still use bytes.

Join two strings with `a <> b` or `string.append(a, b)`. Use `string.concat(parts)` for a list. `list.map_fold` returns both the final state and a list of mapped values. Use `list.map_reduce` when you only need the accumulator. See the [portable library notes](GLEAM_COMPATIBILITY.md#portable-standard-library) for native differences.

In strings and string patterns, `"\u{1F600}"` means `"😀"`. Use one to six hexadecimal digits for a Unicode scalar. Flint rejects surrogate values and values above `10FFFF`.

Use `let #(code, path) = response` to unpack a tuple. A `let` pattern must match every possible value of its type. For a mismatch you want to handle, use `case`:

```flint
fn route(method: String, path: String) -> String {
  case method, path {
    "GET", "/items/" <> id | "HEAD", "/items/" <> id if id != "" -> id
    _, _ -> "not found"
  }
}
```

Each alternative must bind the same names at the same types. In `"id:" as label <> rest as whole`, `label` binds the prefix, `rest` the suffix and `whole` the original string. A name starting with `_` discards the value and cannot be read later.

If the guard fails, matching continues. Guards can use field and tuple access, comparisons, arithmetic, `<>`, `!`, `&&` and `||`, but cannot call functions. The boolean operators `&&` and `||` skip their right operand when the left determines the answer. Flint rejects unreachable arms.

Use `let assert [first, ..] = items as "expected an item"` when a mismatch should stop the program. Use `assert first > 0` to check a boolean condition. Both forms evaluate the subject once and the optional `as` message only on failure. A runtime failure prints the file, line, expression and any message to stderr and exits with status 70.

Flint rejects an assertion or guard if it can prove the check cannot succeed when reached. For example, `assert n >= 0` followed by `assert n < 0` fails at compile time. So does `let assert Error(_) = Ok(4)`. The compiler follows local bindings, short-circuit operators and simple pure helpers across project modules without running user code. Use `panic` for a branch that deliberately stops execution.

`panic as "invalid state"` stops the program immediately. `todo` marks unfinished code and produces a warning even if that branch never runs. Both fit any result type, accept an optional string message and exit with status 70 if reached. Use `Result` for errors the caller can handle.

Use one `_` in a call to create a function: `let inc = add(1, _)`. The other arguments run on each invocation. In a pipeline, the hole selects the input position: `2 |> sub(9, _)` calls `sub(9, 2)`. Flint evaluates the pipe input first, exactly once. Without a hole, `x |> f(y)` calls `f(x, y)` if `f` takes two arguments. If `f` takes one, Flint calls `f(y)` and passes `x` to the returned function.

`use` passes the rest of the block as the final callback argument. For example, `use x, y <- pair` followed by `x + y` means `pair(fn(x, y) { x + y })`. Use `use <- run` for a callback with no parameters or `use #(x, y): #(Int, Int) <- read` for one tuple parameter. The provider decides whether and how often to invoke the callback.

Use `echo` to inspect a value without changing it. For example, `items |> echo as "before" |> list.reverse` prints the source file, line number and `before` to stderr, then the list on the next line. It passes the original list to `list.reverse`. In `echo x + 1`, Flint prints the sum. An optional `as` message must be a string and runs after the value.

`echo` prints nested lists, tuples and variants. Native handles and unsupported layouts appear as `<opaque>`. Flint limits the type description to 64 levels and 4,096 bytes, and prints `...` for values nested 256 levels deep. Like `io.println_error`, `echo` cannot run on CPU workers.

Declare type parameters after the type name: `pub type Tree(a) { Leaf(a) Branch(Tree(a), Tree(a)) }`. A `Tree(String)` has strings at its leaves. Each recursive branch keeps the same element type. Flint rejects definitions that require an unbounded set of types, such as `type Bad(a) { More(Bad(List(a))) }`.

## Compile a project with the compiler written in Flint

The [compiler written in Flint](compiler/src/main.fl) is called `front`. The default `flint` command still uses Zig. You can use the same project commands with `front`, including `new`, `init`, `fmt`, `check`, `lint`, `build`, `run`, `clean`, `watch`, `editor`, `lsp` and `interpret`. Native builds support task scopes, fallible task maps, C imports and exported libraries. `front build --lib --header` produces a static archive, a shared library and a C header.

`front build` caches checked modules and individual LLVM functions under `build/.flint-cache`. `front build --release` reuses checked modules but optimizes the program as a whole. `front build --timings` reports the declarations checked and functions generated. They can differ because LLVM only needs reachable standard library bodies and calls runtime intrinsics directly. `front clean` and `flint clean` both recognize these cache files.

For ARM64 Linux, use `front build --release --target aarch64-linux-musl`. This uses `zig cc` as the cross C toolchain and keeps the target output separate from the host build. As with `flint`, cross-builds don’t support external libraries or `--lib`.

Install Clang 15 or later and the libc development files. Keep `front` alongside the extracted `src/`, `compiler/` and `build/` directories. From the root of the Linux archive, build a second compiler, then use it to compile the calculator:

```sh
(cd compiler && ../front --build)
(cd examples/receipt && ../../compiler/build/front --build)
echo 200 | examples/receipt/build/receipt
```

Expect `tax=26 total=226`. Neither build calls Zig or `flint`. `front` reads the project's `flint.toml` and `src/`, checks types and contracts, specializes reachable functions and verifies [typed Core](compiler/src/core.fl). It checks every project module but loads only the standard library modules needed by imports and language syntax, including their dependencies. The editor still indexes the full library. `front` tracks last uses while emitting LLVM, then compiles the IR and links the C runtime. A successful build replaces `build/<project name>`.

Use `front --build --timings` to print phase times in nanoseconds to standard error after a successful build. See the [matched build and program benchmarks](bench/bootstrap.md) for what each phase measures and why `flint` remains the default.

Use `front check` to stop after verification, `front core` to print specialized expression trees, `front owned` to see ownership operations or `front --llvm` to print the generated IR. These commands leave the build directory untouched. `front interpret` evaluates Core without a native build. Use `front run` for native calls such as C imports and task execution. The [conformance tests](tests/bootstrap.py) compare selected Core operations, diagnostics and program behaviour with Zig. The two compilers use different IR representations and can report errors in different orders.

For parsing alone, use `--tree` to see the syntax after Flint rewrites pipes, lists and callbacks. Use `--tokens` for raw spelling and locations. A `+` before a token kind marks a preceding line break. Both dumps prefix values with their byte lengths so embedded newlines are unambiguous. Lines and columns start at one and count Unicode scalars. Synthetic flags with no source location use `0 0`.

To build from a source checkout, run `zig build -Doptimize=fast`, then `(cd compiler && ../zig-out/bin/flint build --release)`. Run `sh compiler/build-runtime.sh` at the repository root to precompile the C runtime for your host. The archive includes this object. **Rerun the script after changing the runtime, its headers or `compiler/support.c`.** Remove `build/front-runtime.o` to compile from C sources on every build instead.

Run `compiler/build/front` from a project directory. The default is `--parallel`. Set `FLINT_WORKERS` to limit CPU workers or use `--serial` to bypass the worker pool. Both report the first parse error in path order.

The parser reads tokens on demand from a snapshot of each file. It can reject a malformed declaration without scanning the rest of the file. Valid projects still need memory for their syntax trees. See [how Flint compares with Zig](bench/frontend.md).

## Bootstrap Flint on Windows

Flint targets `x86_64-windows-msvc` on Windows 10 and 11 through the self-hosted compiler, installed as `flint.exe`. Install [LLVM for Windows](https://github.com/llvm/llvm-project/releases) with Clang, `lld-link`, `llvm-lib` and `llvm-nm`, plus the C++ build tools and Windows SDK from Visual Studio Build Tools. You don’t need Zig.

Download the `windows-x86_64.zip` archive from the [latest GitHub release](https://github.com/iainh/flint/releases/latest) and extract the whole archive. From the extracted directory in PowerShell, run:

```powershell
$env:Path = "$PWD\compiler\build;$env:Path"
flint --version
cd examples/receipt
echo 200 | flint run
```

Check that `flint --version` matches the release you downloaded and the example prints `tax=26 total=226`. Keep `compiler/build/flint.exe` in place so it can find `src/` and the runtime archives. The [Windows workflow](.github/workflows/windows.yml) tests the extracted compiler, native examples and VS Code. Live Zed verification on Windows is [deferred](ROADMAP.md#deferred-editor-checks).

### Build the Windows compiler from source

Emit the compiler's LLVM on Linux with `(cd compiler && ./build/front --llvm) > front.ll`, then copy `front.ll` to a checkout on Windows. In PowerShell at the repository root, package the runtime and link stage 1:

```powershell
pwsh compiler/build-runtime.ps1
New-Item -ItemType Directory -Force compiler/build | Out-Null
clang --target=x86_64-pc-windows-msvc -O2 -fuse-ld=lld "-Wl,/OPT:REF" "-Wl,/STACK:8388608" -Wno-override-module front.ll build/front-runtime.lib -lbcrypt -lshell32 -lws2_32 -o compiler/build/flint.exe
cd compiler
./build/flint.exe --build
./build/front.exe --build
Copy-Item build/front.exe build/flint.exe -Force
$env:Path = "$PWD\build;$env:Path"
cd ..
flint --version
```

The two `--build` commands build stages 2 and 3 natively. Each stage’s `--llvm` output should match `front.ll` byte for byte. Keep `flint.exe` in `compiler/build` so it can find `src/` and the runtime archives. The `Path` change lasts for the current PowerShell session.

`build` publishes `build/<name>.exe`, and `run` starts the program while holding the build lock. If a program is still running, Flint renames its locked executable to `.flint-old-*` and replaces it. `clean` removes these leftovers. `build --lib --header` produces `<name>.dll`, its import library `<name>.dll.lib` and a header, with no static archive. The DLL exports only the generated API.

Build caches are off on Windows, so every build starts from source. Pass `CPPFLAGS` and `LDFLAGS` to locate C libraries, for example from vcpkg. Flint finds tools such as `pkg-config` by searching `PATH` for `.exe` files, so a `.bat` wrapper won't work. `examples/clock/build.ps1` replaces the Makefile, and `examples/lookup` uses Winsock2. The task runtime shares one poller between `lookup` and the timers behind `task.with_timeout`: `epoll` on Linux and Winsock `select` on Windows, so task programs also link `ws2_32`. Run `python tests/windows.py compiler/build/front.exe` for the project command checks. Add `--examples` to also run `directory`, `lookup`, `clock` and `tiles`. `python tests/bootstrap.py --windows compiler/build/front.exe` runs the conformance suite with the one native compiler.

### Optional Windows LLVM helper

For `flint-llvm.exe`, use the full [LLVM 20.1.8 Windows x64 SDK](https://github.com/llvm/llvm-project/releases/download/llvmorg-20.1.8/clang%2Bllvm-20.1.8-x86_64-pc-windows-msvc.tar.xz). Set `LLVM_ROOT` to the extracted directory containing `include`, `lib` and `bin`. Open Visual Studio’s x64 Developer PowerShell so `cl.exe` matches the installed C++ headers. From the repository root, run:

```powershell
cl.exe /std:c++17 /O2 "/I$env:LLVM_ROOT/include" compiler/emit.cpp "$env:LLVM_ROOT/lib/LLVM-C.lib" /Fe:compiler/build/flint-llvm.exe /Focompiler/build/emit.obj
Copy-Item "$env:LLVM_ROOT/bin/LLVM-C.dll" compiler/build/ -Force
python tests/llvm_emit.py compiler/build/flint-llvm.exe
```

Keep `LLVM-C.dll` beside the helper. The test compares the COFF object written to disk with the binary output from a pipe, then links and runs it. If the helper is absent or fails, Flint uses Clang.

## Validate the compiler

The tests need Python 3, Clang, SQLite development files and GNU binutils (`ar`, `nm` and `objcopy`). The benchmark also needs GNU time at `/usr/bin/time`. Run these commands at the repository root:

```sh
zig build test
zig build test -Doptimize=fast
zig build -Doptimize=fast
python3 bench/clean.py zig-out/bin/flint
python3 bench/clean.py zig-out/bin/flint --compare
python3 bench/incremental.py zig-out/bin/flint
```

The Zig optimization setting controls the compiler itself. `--release` controls the program Flint builds.

`zig build test` runs the [Gleam behaviour suite](tests/gleam.py) offline. Both Zig and the self-hosted stage 3 compiler must run all 19 focused examples and cover [61 portable tour behaviours](GLEAM_COMPATIBILITY.md). The suite runs 60 and checks one proven assertion failure at compile time. It reports the two foreign-only lessons separately. `zig build test-arm64` also runs the suite on static ARM64 release binaries. See the [0.20.0 compatibility matrix](GLEAM_COMPATIBILITY.md#0200-release-verification-matrix) for development and release results on both architectures.

Pass `--gleam` to check the 19 original focused examples with Gleam 1.20.0. Use `--tour` with a separate tour checkout for a source-only audit. Only the test runner translates imports, and only `--annotate` supplies missing return types for comparisons with older compilers. Flint reads `.fl` files only.

```sh
python3 tests/gleam.py zig-out/bin/flint --gleam "$(command -v gleam)"
python3 tests/gleam.py compiler/build/front --front --tour ../language-tour
```

To repeat the bootstrap check from the extracted archive, run `python3 tests/bootstrap.py ./flint ./front`. The test builds stage 1 with `flint`, then stages 2 and 3 with the preceding `front`. Only `clang` and `ld` are on `PATH` for those two rebuilds. The test compares the LLVM each stage emits for the compiler and runs the same conformance suite on all three stages and the packaged `front`.

The [native compiler comparison](bench/native/README.md) charts both Flint compilers against Rust, Zig, OCaml, Roc, C++, Blood and Go across seven workloads, including access log processing and a write-back cache simulation. It covers clean release builds, compiler and program memory, executable size and execution time. The earlier [seven-language comparison](bench/compare/README.md) also covers development builds and Gleam. Those extra toolchains are optional for Flint development.

Run `zig build test-arm64` with `readelf` on `PATH`. The static binaries run directly on ARM64. On x86-64, install `qemu-aarch64` too. To repeat the receipt, signed arithmetic and C calling convention tests on another ARM64 machine, run `python3 tests/arm64.py zig-out/bin/flint --prepare build/arm-checks`. Copy the entire `build/arm-checks` directory to ARM64 Linux, preserving execute permissions, then run `python3 arm-checks/arm64.py --native` there.

The separate window tests need raylib, Xvfb, `xauth`, `xdotool`, ImageMagick's `import` and software OpenGL. Run them before releasing:

```sh
zig build test-tiles
zig build test-tiles -Doptimize=fast
xvfb-run -a python3 bench/clean.py zig-out/bin/flint --tiles
```

See the [tile measurements](bench/tiles.md) and [earlier backend comparison](bench/backends.md) for timings and executable sizes.

## Licence

Flint uses the [Apache License 2.0 with LLVM Exceptions](LICENSE) (`Apache-2.0 WITH LLVM-exception`).

You can choose your own licence for programs you write in Flint. If the compiler embeds parts of Flint’s runtime or standard library in your binary, you can distribute that binary without including Flint’s licence or notices for those embedded parts. Third-party dependencies retain their own licence terms.
