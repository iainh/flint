# Flint language and compiler design

Flint has four goals: **Gleam syntax, native binaries, excellent C interoperability (FFI) and very fast builds**.

Sections 1–10 contain the [original proposal](https://ampcode.com/threads/T-01a2bf2e-eb34-759e-9f26-de2c5760bf26). [Section 11](#11-lessons-from-ocaml-and-oxcaml) adds findings from OCaml and OxCaml. [Section 12](#12-memory-management-for-flint) compares five memory models and recommends a first prototype. [Section 13](#13-compiler-architecture) describes incremental compilation, native code generation and [linker benchmarks](#how-mold-lld-and-gnu-ld-compare). [Section 14](#14-intermediate-representation) describes how to verify control flow and ownership before generating code. [Section 15](#15-type-system) proposes rules for type inference and scoped resources. [Section 16](#16-traits-interfaces-and-effects) compares traits, explicit interfaces and checked service requirements.

[Section 17](#17-structured-concurrency) proposes concurrent task groups, bounded collection processing and cancellation rules. [Section 18](#18-runtime-and-scheduler) describes how to schedule those tasks across CPU workers, blocking C calls and nonblocking I/O. [Section 19](#19-fibres-and-continuations) compares ways to suspend a task and resume it safely. [Section 20](#20-growing-and-segmented-stacks) compares ways to grow a fibre stack and reclaim unused pages. [Section 21](#21-stack-exhaustion-and-cleanup) examines when a task can clean up after a call runs out of stack space.

[Section 22](#22-iterative-reference-counting) examines how to release shared data without recursion and how pausing cleanup affects latency and memory reuse. [Section 23](#23-allocation-and-memory-reuse) compares array layouts, allocator costs and the lifetimes of buffers passed to C. [Section 24](#24-persistent-collections) examines how vectors and dictionaries share storage across versions and how to merge dictionaries that compare keys differently.

The language rules, memory model, compiler architecture, runtime and milestones are proposals, not settled decisions. The code and commands illustrate how Flint could work. Section 1 reports results from other projects. Sections 6 and 11–24 record experiments with existing tools, libraries and small prototypes. Section 7 gives proposed targets and sample timing reports. **None of these figures measure Flint.**

**For implementation, follow the [release roadmap](ROADMAP.md) and sections 11–24 where they differ from the original proposal.** Section 10's milestones are historical. Start with runnable native programs and ordinary links. Verify incremental compilation against clean builds before considering [executable patching](#each-executable-needs-its-own-history). It remains optional. [Integer checks](#compare-backends-at-arithmetic-boundaries) apply in both build modes. Public functions, including `main`, can omit parameter and return types. See the current [SQLite](#a-serial-sqlite-query-returns-owned-text) and [clock](#forward-services-when-the-callback-runs) examples.

---

I think there's room for a language that feels like **Gleam to write, Zig to deploy, and a scripting language to iterate on.**

The interesting opportunity is that Gleam's simplicity gives us a substantial head start on compilation speed. We can design the language and compiler together, avoiding many of the things that make Rust, Zig and C++ expensive to compile in the first place.

Let's give it a working name: **Flint**.

## 1. What we should steal

The C++ compiler you're thinking of is **FTLC (Faster Than Light Compiler)**, released on December 25, 2026. It's particularly interesting alongside the recent release of Blood.

| Language | What I'd borrow | What I'd leave behind |
|---|---|---|
| [Gleam](https://gleam.run/) | Syntax, algebraic data types, pattern matching, pipelines, type inference, excellent errors | Dependence on BEAM or JavaScript |
| [Zig](https://ziglang.org/) | C interoperability, cross-compilation, incremental linking, native backends | Pervasive allocator management and unrestricted `comptime` |
| [Blood](https://github.com/anomalyco/blood) | Ownership without lifetime parameters, incremental checking, structured concurrency, replaceable services | The breadth and complexity of its language surface |
| [FTLC](https://github.com/rysana-os/ftlc) | Integrated compilation, direct machine code generation, parallelism, precompiled runtime | Closed-world linking that prevents using prebuilt C libraries |

### FTLC is genuinely interesting

[Daniel Lemire independently benchmarked FTLC](https://lemire.me/blog/2026/12/26/a-c-compiler-that-is-40-times-faster-than-gcc) against GCC 16.2, using a single core and disabling FTLC's build cache.

| Workload | GCC | FTLC | Speedup |
|---|---:|---:|---:|
| simdutf | 10.2 s | 220 ms | 46× |
| simdjson | 10.7 s | 410 ms | 26× |
| CRoaring | 18 s | 250 ms | 72× |
| All 13 libraries | 169 s | 4.1 s | 41× |
| Compiling FTLC itself | 483 s | 11.7 s | 41× |
| FTLC itself, FTLC using all cores | 483 s¹ | 2.3 s | 210× |

¹ The GCC comparison here is single-core.

The resulting programs were on average 8% slower than GCC's, although there were substantial outliers and compatibility failures.

What makes FTLC interesting is its willingness to reconsider the entire compilation process:

- One compiler process handles the whole build.
- Headers don't need to be repeatedly parsed for every translation unit.
- Machine code is generated directly.
- The compiler ships with precompiled runtime code.
- It parallelizes work within large translation units.
- It writes the executable itself.

However, [FTLC's current limitations](https://github.com/rysana-os/ftlc/blob/master/docs/differences.md) include an inability to link arbitrary prebuilt `.o`, `.a` and `.so` files. That's unacceptable for our language.

### Zig has solved a particularly important problem

[Zig's incremental compilation implementation](https://mlugg.co.uk/posts/incremental-compilation-internals/) is probably the most valuable piece of engineering to study.

It tracks dependencies at the level of individual declarations, types and values. Changing a function body can result in just that function being recompiled, with the new machine code patched directly into the executable.

Zig's developers have demonstrated roughly 30 ms incremental builds of a Tetris application, including external libraries, and approximately 250 ms incremental builds of the Zig compiler itself.

[Zig 0.17](https://ziglang.org/download/0.17.0/release-notes.html) also moves C translation into a separate package. That's a useful architectural decision: importing C should be a cacheable operation independent of ordinary language compilation.

### Blood is interesting for different reasons

Blood's [compiler architecture](https://github.com/anomalyco/blood/tree/dev/compiler) has separate native development backends for x86-64 and ARM64, alongside LLVM, a persistent compiler store and a query engine.

The project reports that checking a one-line change in its own 3.6-million-line codebase takes about 200 ms. That's a type-checking measurement, distinct from building a new executable.

I particularly like three of its ideas:

- Ownership checking without explicit lifetime parameters.
- Functions declaring which external services they need, making testing easier.
- A compiler that knows enough about dependencies to skip unaffected tests.

Blood is still early pre-alpha, and its ownership checker has acknowledged gaps. I'd borrow its design ambitions selectively.

## 2. What Flint would look like

I'd keep it almost indistinguishable from Gleam for ordinary programming.

```gleam
import flint/io
import flint/list
import flint/string

pub type User {
  User(id: Int, name: String, active: Bool)
}

pub fn active_names(users: List(User)) -> List(String) {
  users
  |> list.filter(fn(user) { user.active })
  |> list.map(fn(user) { user.name })
  |> list.sort(string.compare)
}

pub fn main() {
  [
    User(1, "Alice", True),
    User(2, "Bob", False),
    User(3, "Charlie", True),
  ]
  |> active_names
  |> list.each(io.println)
}
```

No semicolons. No classes. No inheritance. No explicit allocation. No lifetime annotations.

Compile it:

```sh
flint build
```

Run it:

```sh
flint run
```

Cross-compile it:

```sh
flint build --target aarch64-linux-musl
```

The output is a native executable. No VM installation, JIT or language runtime distribution required.

### Error handling stays Gleam-like

```gleam
import flint/file
import flint/json
import flint/result

pub fn load_config(path: String) -> Result(Config, ConfigError) {
  use contents <- result.try(
    file.read(path)
    |> result.map_error(FileError)
  )

  json.decode(contents, config_decoder)
  |> result.map_error(InvalidConfig)
}
```

I'd resist adding Rust's `?` operator initially. Gleam's existing `use` expression is remarkably useful once you start thinking about native resources.

## 3. C interoperability should feel like a language feature

This is where I'd really differentiate Flint.

Imagine adding SQLite to a project:

```toml
# flint.toml

name = "example"
version = "0.1.0"

[c.sqlite]
headers = ["sqlite3.h"]
link = ["sqlite3"]
```

Then:

```gleam
import c/sqlite
import flint/io

pub fn main() {
  let version = unsafe {
    sqlite.sqlite3_libversion_number()
  }

  io.debug(version)
}
```

No binding generator to run manually. No handwritten declaration of `sqlite3_libversion_number`. No separate build script.

The compiler imports the header into a typed module and caches it for the target architecture.

Your editor understands the declarations, shows documentation, completes function names and can jump to the original C header.

### Three levels of C interoperability

| Level | Purpose |
|---|---|
| Raw C imports | Direct access to existing headers and symbols |
| Safe Flint wrappers | Idiomatic APIs that manage ownership and errors |
| C exports | Write libraries in Flint that C and other languages can consume |

A safe SQLite wrapper might look like this to its callers:

```gleam
import sqlite

pub fn find_user(path: String, id: Int) {
  use db <- sqlite.with_connection(path)

  use statement <- sqlite.with_statement(
    db,
    "SELECT name FROM users WHERE id = ?",
  )

  use _ <- result.try(sqlite.bind_int(statement, 1, id))

  sqlite.query_string(statement)
}
```

The statement is finalized and the database connection is closed when their respective callbacks finish, including when an error is returned.

**Gleam's `use` syntax becomes the natural syntax for deterministic resource management.**

We'd add compiler-enforced rules that prevent scoped handles from escaping their scopes. Ordinary callbacks could still escape as they do in Gleam.

### Calling Flint from C should be equally easy

```gleam
@export(c, "calculate_total")
pub fn calculate_total(price: Float64, quantity: Int32) -> Float64 {
  price *. float.from_int32(quantity)
}
```

```sh
flint build --lib --header
```

The compiler produces:

```text
libexample.a
libexample.so
example.h
```

With a generated header:

```c
#include <stdint.h>

double calculate_total(double price, int32_t quantity);
```

The C ABI becomes a supported public interface. Flint's own internal calling convention remains free to evolve.

### The difficult part is ownership

C headers tell us what arguments a function takes. They generally don't tell us how long a pointer remains valid.

For example, SQLite's [`sqlite3_column_text`](https://www.sqlite.org/c3ref/column_blob.html) returns a pointer that can become invalid when the statement advances, resets or is finalized. Some type conversions can also invalidate it.

The compiler cannot reliably infer that from the header.

I'd support small, handwritten binding metadata files for this additional information, distributed with wrapper packages. Raw bindings would remain explicitly unsafe until someone has described and validated their semantics.

That gives us immediate access to the C ecosystem without pretending all C code is safe.

## 4. Memory management without making everyone a systems programmer

This is probably the biggest language design decision.

I'd explore **automatic reference counting, compiler-inferred ownership and reuse of uniquely owned values**.

The language would present immutable value semantics:

```gleam
let original = [1, 2, 3]

let updated =
  original
  |> list.map(fn(x) { x * 2 })
```

If the compiler can prove `original` is never used again and its storage isn't shared, it can reuse that storage where representations allow.

If the program uses both values:

```gleam
io.debug(original)
io.debug(updated)
```

The compiler preserves both.

The programmer always sees the same immutable semantics.

This borrows ideas from [Perceus](https://www.microsoft.com/en-us/research/publication/perceus-garbage-free-reference-counting-with-reuse/) and languages such as Koka and Roc.

| Value | Proposed representation |
|---|---|
| `Int` | Signed 64-bit integer |
| `Float` | IEEE 754 double |
| `Bool` | Small scalar |
| `String` | Immutable UTF-8 buffer |
| `List(a)` | Persistent list with shared tails |
| `Array(a)` | Contiguous storage with ownership-aware reuse |
| `Option(a)` | Tagged value, using spare representations when possible |
| `Result(a, e)` | Tagged union |
| Custom types | Inline where practical, boxed when necessary |
| Closures | Function pointer and captured environment |
| C handles | Opaque values with explicit ownership contracts |

I'd aim for:

- No tracing garbage collector in the initial runtime.
- No explicit lifetime parameters.
- No mandatory allocator arguments.
- No hidden deep copies as a general implementation strategy.
- Deterministic cleanup for scoped resources.

Reference counting isn't free. Shared values, cycles, recursive destruction and cross-thread ownership all need careful design. I'd initially restrict safe ways to construct reference cycles rather than introduce a cycle collector immediately.

The alternative is Blood-style static ownership throughout the language. That potentially gives us better predictability, but risks compromising the simplicity that makes Gleam attractive.

## 5. Design the language for compiler speed

The biggest advantage we have over FTLC is that we don't need to support C++.

We can eliminate entire categories of compiler work through language design.

| Feature | Decision |
|---|---|
| Function overloading | No |
| Implicit numeric conversions | No |
| User-defined operator overloading | No |
| Inheritance | No |
| Arbitrary compile-time execution | No |
| Textual includes | No |
| Circular module imports | No |
| Higher-kinded types | No, initially |
| Local type inference | Yes |
| Exhaustive pattern matching | Yes |
| Parametric polymorphism | Yes |
| Explicit public function signatures | Optional |
| Private function signatures | Inferred where possible |

Explicit signatures let callers check against a declaration before its body is available.

Consider:

```gleam
pub fn calculate_tax(amount: Int) -> Int {
  amount * 13 / 100
}
```

A compiler can understand the interface of this function without reading its implementation. It can type-check callers concurrently with the implementation.

Changing `13` to `15` does not require callers to be type-checked again.

Without annotations, solve the function’s recursive group first. Importers depend on that inferred interface, so a body edit can invalidate callers even if the declaration is unchanged.

### Generics need particular attention

I wouldn't automatically follow Zig and Rust into generating a completely separate implementation of every generic function for every concrete type.

Consider:

```gleam
pub fn identity(value: a) -> a {
  value
}
```

Most instantiations don't need unique machine code.

I'd investigate representation-based specialization, where generic functions can share implementations when their values have compatible representations and ownership operations.

Expensive specialization and inlining could be reserved for release builds when they deliver a measurable benefit.

## 6. The compiler

I'd write the initial compiler in **Zig**.

It gives us control over memory layout and allocation, good facilities for working with binary formats, straightforward C integration and a suitable environment for implementing native backends.

The compiler would have two build modes sharing a frontend.

| | Development | Release |
|---|---|---|
| Backend | Direct machine code | LLVM initially |
| Optimization | Cheap, local passes | Extensive |
| Linking | Incremental where supported | Optimizing linker |
| Debug information | Yes | Optional |
| Safety checks | Yes | Yes, unless explicitly disabled |
| Priority | Build latency | Execution speed |

### The development compiler

I'd start with:

1. A handwritten lexer and recursive-descent parser.
2. Compact, arena-allocated syntax trees using integer indices.
3. Interned identifiers and types.
4. A dependency graph of declarations.
5. A small typed intermediate representation.
6. Ownership analysis and reference-count insertion.
7. Direct x86-64 machine code generation.
8. ELF object emission and conventional linking initially.
9. Incremental executable patching once the fundamentals work.

Avoid serializing intermediate representations between compiler stages during a normal build. Keep the working data in memory and parallelize independent work.

The compiler should also ship with precompiled target-specific standard library and runtime components, borrowing FTLC's approach.

### Linking deserves its own performance budget

I ran a small experiment here in the Linux x86-64 orb using GCC 14.2, GNU ld and the system SQLite library.

The program opens a database, prepares a statement, executes a query, prints the result and closes the database. I checked the output on every run.

| Operation | Median | 95th percentile |
|---|---:|---:|
| Compile C and link | 38.23 ms | 46.52 ms |
| Relink an existing object file | 19.93 ms | 23.53 ms |
| Execute the resulting program | 1.17 ms | 1.47 ms |

These are 50 measured builds of each kind, with warm filesystem caches. They are a baseline for this machine, not measurements of Flint.

Even for this tiny program, invoking the conventional linking toolchain consumes almost 20 ms. If we want a 10 ms edit-to-executable experience, we'll eventually need to own the incremental linking process.

That's where Zig's work becomes particularly valuable.

## 7. What counts as ultra-fast?

I'd make compilation speed part of the language's acceptance criteria from the beginning.

These would be **design targets**, measured on a specified modern development machine with dependencies already available locally.

| Workload | Target |
|---|---:|
| Hello world, cold compiler process | < 10 ms |
| 1,000 lines, clean development build | < 20 ms |
| 10,000 lines | < 100 ms |
| 100,000 lines | < 500 ms |
| 1 million lines | < 5 s |
| Incremental private function change | < 10 ms |
| Incremental public interface change, typical project | < 100 ms |
| Editor diagnostics after a local edit | < 10 ms |

There would be a built-in command:

```sh
flint build --timings
```

With output along these lines:

```text
Build: development
Target: x86_64-linux
Source: 14,832 lines across 76 modules

Read sources           0.8 ms
Parse                  2.1 ms
Resolve                1.4 ms
Type check             5.2 ms
Ownership              2.3 ms
Generate code          8.7 ms
Link                   3.2 ms
                     ────────
Total                 23.7 ms
```

And an incremental build might report:

```text
Changed: src/pricing.fl:42

Functions rechecked       1
Functions regenerated     1
Modules invalidated       0
Executable patched      184 bytes

Total                   1.8 ms
```

Those are illustrative outputs, not benchmark results.

I'd also track runtime performance, peak compiler memory, executable size and correctness alongside compilation speed. FTLC's early results demonstrate why all four matter.

## 8. A few more things I'd borrow from Blood

### Structured concurrency

```gleam
import flint/task

pub fn load_dashboard(user_id: Int) {
  use scope <- task.scope()

  let profile = task.start(scope, fn() {
    fetch_profile(user_id)
  })

  let messages = task.start(scope, fn() {
    fetch_messages(user_id)
  })

  #(
    task.await(profile),
    task.await(messages),
  )
}
```

Tasks belong to a scope. They cannot silently outlive it.

### Explicit services

This is one place where I'd consider extending Gleam's syntax.

```gleam
pub fn greeting() -> String needs Clock {
  case clock.hour() {
    hour if hour < 12 -> "Good morning"
    hour if hour < 18 -> "Good afternoon"
    _ -> "Good evening"
  }
}
```

Then a test:

```gleam
pub fn morning_test() {
  use <- clock.provide(FixedClock(hour: 9))

  assert greeting() == "Good morning"
}
```

The compiler could resolve the service implementation statically where possible, avoiding a mocking framework.

I'd experiment with this after the core language works. An effect system can easily become more complicated than the problems it solves.

## 9. Existing native Gleam projects are worth studying

There are already a few projects heading in this direction.

- [Gig](https://github.com/schurhammer/gig) is a Gleam compiler written in Gleam that emits C, supports C externals and optionally uses the Boehm garbage collector.
- [Gleam in Gleam](https://github.com/quivent/gleam-in-gleam) is particularly interesting. Its authors report a self-hosting subset of Gleam with direct Linux x86-64 machine code generation, its own runtime and ELF writer.
- [Glust](https://github.com/glust-ecosystem/glust) reuses the upstream Gleam compiler frontend and generates Rust.

These demonstrate that native execution is achievable. I'd study their handling of pattern matching, closures, type representations and memory management before implementing our own.

I'd still make Flint an independent language. Precise numeric representations, native resource ownership, C interoperability and compilation performance should be fundamental design constraints.

## 10. What I'd build first

I'd resist starting with a grand language specification or a complete standard library.

The first milestone should be a small compiler that can build a useful native program.

| Milestone | Deliverable |
|---|---|
| 0 | Benchmark harness and representative source corpus |
| 1 | Functions, integers, arithmetic, `let`, `case` and direct x86-64 code generation |
| 2 | Strings, custom types, `Result`, pattern matching and modules |
| 3 | C header imports, system library linking and C exports |
| 4 | Closures, pipelines, `use`, generics and automatic memory management |
| 5 | Incremental compilation and executable patching |
| 6 | ARM64, cross-compilation and optimized release builds |

The first substantial demonstration should be a **SQLite-backed command-line application**. It exercises strings, error handling, C interoperability, memory ownership, resource cleanup and native linking without requiring a huge runtime.

After that, I'd try a native GUI application using a C library such as raylib or GTK.

---

The design principle I'd keep coming back to is:

> **Make functional programming the easiest way to write native software, and make compiling it cheap enough that nobody thinks about compilation.**

Gleam gives us the programming experience. Zig gives us the toolchain ambition. Blood gives us some promising approaches to ownership and testing. FTLC demonstrates how much conventional compiler architecture can be reconsidered.

I think that's a genuinely compelling combination.

## 11. Lessons from OCaml and OxCaml

Three ideas stand out for Flint: keep callers independent of function bodies during development, infer which values can escape a scope and build immutable lists without growing the call stack. The experiments below used the native OCaml 5.3.0 compiler (`ocamlopt`) on Linux x86-64. The proposals for Flint also draw on [OxCaml](https://oxcaml.org/), an extension of OCaml with additional type-system features.

### A stable type signature alone doesn't guarantee a cheap rebuild

OCaml compiles a module's public interface (`.mli`) into a `.cmi` file. Compiling its implementation (`.ml`) produces machine code (`.o`) and information for linking and cross-module optimization (`.cmx`). The [`-opaque` option](https://ocaml.org/manual/5.5/native.html) lets callers compile against the interface without relying on the implementation for optimization.

We tested the tax example from section 5 in two modules. The caller printed `Pricing.calculate_tax 200`. We changed the rate from 13% to 15%, recompiled only `Pricing` and tried to relink the original caller.

| Change | Default native build | `Pricing` compiled with `-opaque` |
|---|---|---|
| Initial build at 13% | Printed 26 | Printed 26 |
| Rate changed to 15%, signature unchanged | Linker rejected the old caller. Recompiling it produced 30. | Relinked and printed 30 with the caller's object file unchanged byte-for-byte. |
| Signature changed from `int -> int` to `float -> float` | Linker rejected the old caller | Linker rejected the old caller |

The default compiler had folded the result into the caller. The opaque build kept a call to `Pricing`. Both callers could keep the same type-checking result after the rate change, but only one could reuse its machine code.

**Proposal for Flint:** derive interfaces from public declarations so developers don't have to maintain separate interface files. Track dependencies per declaration. In development, avoid inlining across modules or folding a call using another module's function body. In release builds, allow both and record which implementations the optimizer used. A change to a calling convention or ownership contract must invalidate affected callers even if the source-level types look the same.

### Share generic code where the machine representations agree

OCaml's [uniform value representation](https://ocaml.org/docs/memory-representation) lets a generic function such as `identity` operate on a single machine word, whether it holds a tagged integer or a pointer. On a 64-bit target, the tag leaves 63 bits for an ordinary `int`. A floating-point value in this representation generally needs a heap box.

Flint could keep the full 64-bit `Int` proposed in section 4 and still share generic code. Start with a few representation classes: integer scalars, floating-point scalars, managed references, raw pointers and aggregates. Share an implementation only when the layout, calling convention and ownership operations it uses agree. For example, copying a managed reference may require a retain operation that copying a raw pointer doesn't, even when both fit in one register.

### Build immutable lists in forward order with bounded stack use

The natural recursive `map` still has work to do after its recursive call returns: it must attach the head to the new tail.

```gleam
pub fn map(items: List(a), transform: fn(a) -> b) -> List(b) {
  case items {
    [] -> []
    [first, ..rest] -> {
      let value = transform(first)
      [value, ..map(rest, transform)]
    }
  }
}
```

OCaml's [tail modulo constructor transformation](https://ocaml.org/manual/5.5/tail_mod_cons.html) allocates each output cell with room for its tail. The next iteration fills that slot. Only the generated code sees the unfinished cells. This avoids both a stack frame per element and a second list built in reverse order.

We mapped `succ` over one million integers with the OCaml stack limit deliberately set to 20,000 words. We measured the change in `Gc.allocated_bytes` around each map, excluding input construction, and checked the length and every element of each completed result.

| Implementation | Result | Bytes allocated during mapping |
|---|---|---:|
| Ordinary recursive `map` | Stack overflow | No completed measurement |
| `List.rev_map` followed by `List.rev` | Passed | 48,000,136 |
| Recursive `map` with `[@tail_mod_cons]` | Passed | 24,000,096 |
| Standard library `List.map` | Passed | 24,000,096 |

The transformation roughly halved allocation compared with reversing an accumulator. This measures total allocation, not peak memory or elapsed time. The stack overflow occurred under the test limit.

**Proposal for Flint:** apply the transformation automatically when the compiler can preserve evaluation order and keep unfinished cells private. It works even when the input is shared. Reusing uniquely owned input cells would be a separate optimization.

Keep a single owner of the private prefix. Evaluate each transform first. Initialize the new cell with that value and `[]` before linking it into the prefix. Transfer ownership into the link without a cancellation point. The cursor into the last cell borrows from the prefix. If allocation fails, drop the unlinked value separately. On failure or cancellation, end the cursor borrow and [release the prefix iteratively](#the-last-owner-starts-the-release-loop). Publish only the complete list.

Cancel during the third transform of five. Require two initialized cells released once each, no fourth call and no change to a shared input. A C model with address and undefined behaviour sanitizers freed prefixes of lengths zero through five in 50 runs per length. It tested initialized tails and traversal, not cancellation delivery.

### Passing native arguments and making a direct C call are separate decisions

OCaml's [native C interface](https://ocaml.org/manual/5.5/intfc.html) distinguishes argument representation (`[@@unboxed]`) from permission to skip runtime bookkeeping (`[@@noalloc]`). We called the C equivalent of section 3's export from OCaml:

```c
#include <stdint.h>

double calculate_total(double price, int32_t quantity) {
    return price * quantity;
}
```

| OCaml declaration attributes | Generated call on Linux x86-64 | Result for 2.75 and 3 |
|---|---|---:|
| `[@@unboxed]` | `call caml_c_call@PLT` | 8.25 |
| `[@@unboxed] [@@noalloc]` | `call calculate_total@PLT` | 8.25 |

The assembly shows that the second call bypassed the runtime helper. We didn't measure call latency. OCaml requires the primitive to avoid allocating on the OCaml heap, raising exceptions or releasing the domain lock for this fast path.

**Proposal for Flint:** derive the native calling convention from the C declaration and target ABI. Use trusted binding metadata for guarantees the header can't express. A scalar function such as `sqrt` is a candidate for a direct call. A blocking `read`, a `qsort` callback into Flint and a function that retains a pointer each need different handling. Benchmark eligible calls against equivalent C code.

### Check whether handles escape, including through closures

OxCaml's [modes](https://oxcaml.org/documentation/modes/intro) distinguish locality, uniqueness, linearity and portability. Locality answers a specific question: can a reference outlive its region? A function that promises not to retain an argument can accept a temporary value that the compiler may [allocate on a stack](https://oxcaml.org/documentation/stack-allocation/reference). That promise belongs in the compiled interface so callers can rely on it without inspecting the body.

Flint could infer locality inside functions and enforce it at `use` boundaries. The SQLite wrapper in section 3 can return an owned string. It should reject returning the connection itself:

```gleam
pub fn invalid(path: String) -> Result(sqlite.Connection, sqlite.Error) {
  use db <- sqlite.with_connection(path)
  Ok(db)
}
```

An illustrative diagnostic:

```text
error: Resource escapes its scope

  2 │   use db <- sqlite.with_connection(path)
    │       ── This connection closes when the callback returns.
  3 │   Ok(db)
    │      ^^ The caller would receive a closed connection.

Return a value read from the database instead.
```

Returning a closure that captures `db` would have the same problem. Locality alone can't protect a pointer from [`sqlite3_column_text`](https://www.sqlite.org/c3ref/column_blob.html): stepping or resetting the statement, or converting the column, can invalidate it inside the same scope. A safe wrapper must copy the data or prevent those operations while the borrow is live.

### Test reference counting against generational collection

OCaml's [generational garbage collector](https://ocaml.org/docs/garbage-collector) makes short-lived allocation cheap by copying survivors out of a small young heap. It also handles cycles. Reference counting can reclaim acyclic values promptly and expose opportunities for storage reuse, but shared values incur bookkeeping and cycles need a separate policy.

The first Flint prototype could keep scalars and small aggregates unboxed, stack-allocate eligible temporaries and use compiler-managed reference counting for escaping heap values. The compiler could remove redundant retains and releases and reuse uniquely owned storage. Scoped resources would still close deterministically through `use` under either memory model.

Before settling on a runtime, compare both approaches on short-lived list pipelines, shared persistent data and the SQLite application from section 10. Measure allocation, peak memory, execution time and latency as well as compile time. The `map` experiment compared list construction strategies within OCaml. It doesn't establish which memory manager would suit Flint better.

## 12. Memory management for Flint

**Prototype compiler-managed reference counting for immutable values and checked scopes for C resources.** Ordinary Flint code shouldn't need lifetime annotations. Keep generational garbage collection as an alternative until we know how often programs retain old versions of their data and what cleanup costs on those workloads.

These choices answer different questions. A memory manager decides when to reclaim storage. The type checker can prevent a borrowed handle from escaping, and a wrapper can close it at a predictable point, regardless of which memory manager Flint uses.

### What each language contributes

| Language | How it manages memory | What Flint could borrow | Trade-off |
|---|---|---|---|
| [OCaml 5](https://ocaml.org/manual/5.5/parallelism.html) | Each domain allocates small objects in a young heap. Domains pause together to copy survivors. Concurrent marking and sweeping reclaim older objects, including unreachable cycles. | Use cheap temporary allocation and unrestricted sharing as a baseline for closure-heavy programs. | The compiler must identify live roots. C code must account for moving objects. Collection costs depend on how much survives. |
| [OxCaml](https://oxcaml.org/documentation/modes/intro) | Retains garbage collection and checks how values can be used. Eligible local values can live on a [separate stack](https://oxcaml.org/documentation/stack-allocation/reference). | Infer locality for closures and scratch data. Record promises about borrowed arguments in public interfaces. | Locality doesn't imply exclusive access. [Uniqueness and one-shot closures](https://oxcaml.org/documentation/uniqueness/intro) require separate checks. |
| [Koka](https://github.com/koka-lang/koka/blob/v3.2.9/src/Backend/C/Parc.hs) | Perceus tracks live references, inserts retains and releases, and can reuse compatible storage when the last owner consumes it. | Start with a backwards pass over each function. Add reuse where it pays. | Sharing limits reuse. A final release can trigger substantial work. The [garbage-free guarantee](https://doi.org/10.1145/3453483.3454032) assumes cycle-free programs. |
| [Roc](https://github.com/roc-lang/roc/blob/23ebd0ab79719f589a42fc73aca69155209100a3/docs/langref/expressions.md#reference-counting) | Stores many values inline. Reference-counted buffers support in-place updates or shallow copies. The language excludes reference cycles by design. | Use contiguous buffers for `Array` and strings. Keep allocation policy behind a [host interface](https://github.com/roc-lang/roc/blob/23ebd0ab79719f589a42fc73aca69155209100a3/src/builtins/host_abi.zig). | A shared update can copy a large buffer. A tiny slice can keep the whole allocation alive. |
| [Blood](https://github.com/anomalyco/blood/blob/v0.0.26/docs/guide/ownership.md) | Ordinary buffers have one owner. Calls borrow, mutate exclusively or move. Explicit `Shared` handles use atomics. Linear resources must be consumed. | Track borrowed views until their last use. Give the wrapper sole responsibility for closing a handle. | [Inferred ownership summaries](https://github.com/anomalyco/blood/blob/v0.0.26/docs/features/ownership-spec.md) can make a body edit invalidate callers. The checker has [known gaps](https://github.com/anomalyco/blood/blob/v0.0.26/.github/SECURITY.md). |

We ran the following experiments on Linux x86-64. The OxCaml and Roc comparisons come from documentation and source code.

### A unique head can hide a shared tail

We compiled `xs.map(fn(x) x + 1)` with Koka 3.2.9, `-O2` and GCC 14.2. A C harness kept a reference to none, part or all of the input. It counted which generated `Cons` calls received reusable storage during the map, excluding input construction. It checked every output element and every retained original.

| Input cells | Original cells kept alive | Cells reused | Fresh output cells |
|---:|---|---:|---:|
| 17 | None | 17 | 0 |
| 17 | Last 13 | 4 | 13 |
| 17 | All | 0 | 17 |
| 100,000 | None | 100,000 | 0 |
| 100,000 | Last 75,000 | 25,000 | 75,000 |
| 100,000 | All | 0 | 100,000 |
| 1,000,000 | None | 1,000,000 | 0 |
| 1,000,000 | Last 750,000 | 250,000 | 750,000 |
| 1,000,000 | All | 0 | 1,000,000 |

Koka reused exactly the unshared prefix. In the 100,000-cell partial-sharing case, checking only the first cell would have allowed the map to overwrite 75,000 cells the caller still needed. Flint should check each linked `List` cell before reusing it unless the compiler can prove exclusivity for the whole list.

For a contiguous `Array`, check the backing allocation and the element layout instead. [Roc distinguishes two permissions](https://github.com/roc-lang/roc/blob/23ebd0ab79719f589a42fc73aca69155209100a3/src/builtins/list.zig#L487-L520): an exclusive slice can allow writes within its bounds without allowing the caller to resize or reuse the entire allocation.

Heap reuse doesn't guarantee bounded stack use. The million-element Koka map failed with an 8 MiB native stack and passed with 128 MiB, even when we linked the original object without counters. The generated machine code still made a recursive call. This result applies to this build. Flint should compile eligible traversals to loops and test destruction of long lists separately.

### Short-lived results change the cost of tracing

Native OCaml 5.3.0 `List.map succ` allocated 2,400,096 bytes for 100,000 integers in all three sharing cases. An empty map measured 96 bytes. These are changes in `Gc.allocated_bytes`. Koka's counters measured list cells only. Neither experiment measured elapsed time.

We then mapped the same 1,000-element input 1,000 times in OCaml and summed each result. We set the young heap to 262,144 words, forced a final minor collection and compared `Gc.quick_stat` counters. We checked the sum and every stored result. Promotion means that an object survived a young collection and moved to the older heap.

| Use of each result | Words allocated in young heap | Words promoted | Share promoted |
|---|---:|---:|---:|
| Sum and discard | 3,000,024 | 32,991 | 1.1% |
| Sum and keep | 3,000,024 | 3,000,024 | 100% |

The collector could discard most temporary data in bulk. Reference counting can avoid allocating some of that data in the first place, but it pays for count updates the compiler can't eliminate. The experiments don't establish a speed winner.

### A borrow can expire before its enclosing scope ends

Blood 0.0.26 accepted borrowing `v[0]`, reading its length and then pushing into the vector. Moving the length read after the push produced `live_view`. The push could invalidate the view even though the vector remained in scope.

The same distinction matters for SQLite. Resetting a statement invalidates pointers to its result columns but preserves its input bindings. We tested the input side with SQLite 3.46.1. A transient binding kept the original text after we changed the source. A second binding with a destructor survived two resets. Rebinding released the old value once, and finalization released the replacement once.

| Operation | Proposed safe default for Flint |
|---|---|
| Open a connection and prepare a statement | `use` lends opaque handles. Finalize the statement before closing the connection on success, error or structured cancellation. Reject escaping closures that capture either handle. |
| Read [`sqlite3_column_text`](https://www.sqlite.org/c3ref/column_blob.html) | Copy the byte count returned by `sqlite3_column_bytes` and validate UTF-8 before constructing a `String`. A future zero-copy view must prevent stepping, resetting, finalizing or incompatible conversions while the view is live. |
| [Bind input text](https://www.sqlite.org/c3ref/bind_blob.html) | Start with `SQLITE_TRANSIENT`. `SQLITE_STATIC` requires stable storage until the parameter is rebound or the statement is finalized. [Reset keeps bindings](https://www.sqlite.org/c3ref/reset.html). |
| Let C retain a callback | Require an owned registration, a matching release and a rule for calls already in flight. Reject scoped captures. Keep unknown contracts unsafe. |

Read the SQL type before converting. Distinguish no row, SQL `NULL`, empty text and conversion failure. Check `sqlite3_errcode` immediately on a suspect conversion result. SQLite 3.46.1 returned byte `0x80` for `SELECT CAST(X'80' AS TEXT)`. The text API must return `InvalidUtf8` for that byte. A bytes API can preserve it.

Reject interior zeros before calling a NUL-terminated API. For example, reject `safe\0.db` rather than opening `safe`. With `:memory:\0.db`, SQLite opened the in-memory database. Preserve interior zeros for APIs that honour explicit lengths: binding `A\0B` and selecting it back returned all three bytes. Use a blob for arbitrary binary data.

A non-moving heap helps, but a reference count can't see a raw pointer kept by C. Conversely, [an OCaml root](https://ocaml.org/manual/5.5/intfc.html) lets the collector update a managed reference when the object moves. It can't repair a pointer previously extracted from that object. Either runtime needs an explicit contract for foreign ownership.

### Keep ownership checks local to preserve fast builds

1. Track ownership per function and control-flow path. Transfer ownership at the last use, retain when two owners need the value and release remaining owned references on every exit. If reuse is uncertain, allocate. If a borrow might escape, require an owned result or reject the program.
2. Keep exported contracts stable. Ordinary functions may retain owned arguments. A scoped API must promise not to retain a borrow. Check the implementation against that promise so a violating edit fails in the callee without silently changing what callers may do. Reserve expensive specialization for release builds.
3. Start with acyclic ownership. Allow recursive types and functions, but avoid self-owning closure environments, general mutable reference cells and cyclic value initialization. Represent cyclic graphs with node IDs in an owned table.
4. Use non-atomic counts only for data the compiler proves stays on one thread. A unique root can have shared children. [Koka's runtime](https://github.com/koka-lang/koka/blob/v3.2.9/kklib/src/refcount.c) can traverse descendants when marking data shared. Measure that handoff cost. Keep thread-affine C resources out of worker captures even when tasks join before scope exit.

### What would change the recommendation

Compare the same programs under conservative reference counting, reference counting with reuse and a generational baseline. Include temporary pipelines, retained snapshots, deep final releases, worker handoffs and SQLite calls that fail. Record peak live memory, copied bytes, throughput, tail latency including cleanup, compiler time and callers rebuilt after a body edit.

Favour tracing if shared workloads dominate and it performs better, if programs routinely need arbitrary cycles or if release cascades miss the latency budget. Keep reference counting if it simplifies the C boundary and commonly avoids allocation without slowing development builds. **Scoped resources should close deterministically under either model.**

## 13. Compiler architecture

Build one Zig frontend that checks declarations independently. Give both backends the same typed functions with explicit ownership operations. Emit x86-64 or ARM64 machine code directly for development and use LLVM for optimized releases.

The [native encoder](src/native.zig) assigns registers and stack slots according to the host calling convention. It caches [function fragments](src/fragment.zig) with symbolic calls, addresses and source locations. The [Linux ELF writer](src/object.zig) resolves those events into relocations, line tables and unwind records. A macOS or Windows port needs its own ABI rules, object writer (Mach-O or COFF), runtime and linker integration. Keep those choices out of the CPU instruction encoder.

The test case is `calculate_tax` from section 5. Change the rate from 13% to 15%. The next launch should print 30 instead of 26 for an input of 200, without rechecking or regenerating the caller. **Under 10 ms from edit to executable is the target**, including the time to publish a runnable file.

### What makes a caller reusable

Derive public interfaces from declared and inferred types. A body that returns a `String` where it promised an `Int` fails the build in the callee. Infer signatures together for each mutually recursive group, then publish each signature separately.

As the OCaml experiment in section 11 showed, a stable signature alone doesn't protect the caller's machine code. In development, disable inlining and constant folding across independently cached functions, even within a module. If a caller embeds a constant, record its value as a dependency. For release builds, track any bodies the optimizer reads or rebuild the whole optimization unit.

| What a consumer reads | Example edit | What must change |
|---|---|---|
| Source contract: types, labels, constructors and scope promises | Add a constructor | Recheck affected matches for exhaustiveness, even if they never named the new case. |
| [Suspension and placement](#public-functions-may-suspend-unless-they-promise-otherwise) | Remove `@no_suspend`, change a callback-dependent bound or require a native-only thread | Recheck affected callers, callback conversions, cleanup and child placement. An edit that violates an unchanged promise fails in the callee. |
| [Worker access](#a-borrow-must-outlive-the-join-and-be-safe-on-the-worker) | Start invoking a callback concurrently | Require a shared-access contract in the declaration. Recheck callers against it even if the callback's machine type stays the same. |
| Representation: tags, field offsets, alignment and cleanup operations | Reorder tags | Regenerate code that reads changed tags even if every match remains exhaustive. |
| Calling convention and ownership transfer | Return a `Float` instead of an `Int` | Recheck callers. Even a caller that can print either type must now read XMM0 instead of RAX on Linux x86-64. A change from owned to borrowed also requires revisiting caller cleanup. |
| Implementation: instructions, constants and references | Change `13` to `15` | Rebuild the function and update the executable. Keep the caller's instructions if the entry point and calling convention still match. |

### One compiler library serves the CLI and editor

A one-shot build, a watch process and the language server should call the same Zig library. A resident process keeps parsed files, interned types, dependencies and recent machine code in memory. A clean build must still work without a server or cache.

1. Capture a revision of the manifest, package versions, sources, target, runtime and C toolchain. Unsaved buffers belong to the editor revision only. Treat file notifications as hints. Reconcile directory membership and contents after missed events, and retry if the inputs changed during a build.
2. Parse changed files in parallel. Start with a recursive-descent parser and an arena per file. Separate each declaration's header, body and source locations. A comment can move a diagnostic or debug line without changing the instructions.
3. Resolve imports and public headers before scheduling bodies. Report the path through an import cycle. Use a bounded worker pool for independent functions and inference groups. Share requests for the same calculation and detect dependency cycles before workers wait on each other.
4. Check all declarations in the selected package, including unused ones. Emit only functions reachable from entry points, C exports, callbacks and runtime roots. The editor can prioritize the open function and skip linking.
5. Cancel obsolete work between calculations. Serialize publication per output and verify the revision again before replacing a file. A failed build leaves the previous executable intact. `flint run` must report the error rather than launch that old file.

### Incremental checks follow the facts each calculation read

Identify a declaration by package, module path, namespace and name. Treat a rename as removal plus addition. Identify closures within their containing function and invalidate them if matching is ambiguous. Never persist a pointer, line number or arena index as a declaration identity.

A query is a calculation such as `lookup(scope, name)`, `signature(def)`, `check(group)`, `layout(type, target)`, `abi(def, shape, target)` or `emit(instance, backend, options)`. Cache its result fingerprint and the dependencies it read, in order, with their fingerprints. Read target details only where they matter. Changing CPU features shouldn't discard the parse tree.

```text
validate(key, revision):
  if already verified in this revision: return its fingerprint
  if key is an input: return its current content fingerprint
  if a compatible record exists:
    for (dependency, previous) in its original read order:
      if validate(dependency, revision) != previous: go to recompute
    mark verified; return the prior result fingerprint
  recompute:
    evaluate the query and record the reads it makes now
    replace the old reads even if the result stayed equal
    mark verified; return the new result fingerprint
```

This combines [rustc's ordered dependency checks](https://rustc-dev-guide.rust-lang.org/queries/incremental-compilation.html) with [Zig's separation of names, types and values](https://mlugg.co.uk/posts/incremental-compilation-internals/). Stop following the old reads at the first change. A different branch may no longer use a declaration that disappeared. If the new result equals the old one, consumers can reuse their work.

**A failed lookup is a dependency.** In a Python model, forgetting that a local name was absent left a call bound to `pricing` after a local definition appeared. Recording the miss fixed it. With seed 1729, 10,000 successive changes to the rate, name visibility, public type, passing mode and constructor list produced the same symbolic results as starting from an empty cache each time. This tested invalidation against the same evaluator. It didn't test the type system or measure compiler speed.

For watch builds, index readers by dependency. Start with changed inputs and propagate only changed results. Track failed checks and changes to symbol references. If a recursive group loses its last incoming path, retrace reachability from the roots as needed. Keep full validation available for recovery.

Persist versioned query records, interface summaries and relocatable code. Use stable encodings and include relevant compiler, runtime ABI, target and tool versions in cache keys. Write complete values before committing the index. Reload or recompute missing values and treat corrupt or incompatible entries as cache misses.

### Both backends consume the same checked program

Lower pipelines and `use` to calls and closures while retaining source locations. Resolve names, infer types and check match coverage. Compile matches into tests and branches that preserve source order and guards. Make `Result` error paths ordinary control flow so the compiler can insert cleanup on each exit.

Use a typed intermediate representation (IR) per function. Each value has one definition. Blocks take parameters for values arriving along different paths. Here's the edited tax function, assuming checked multiplication and signed division towards zero:

```text
entry(amount: i64):
  product, overflow = mul_checked_i64 amount, 15
  branch overflow, failed(), divide(product)
divide(n: i64):
  result = div_trunc_i64 n, 100
  return result
failed():
  trap integer_overflow
```

The divisor here is a non-zero constant. For general division, both backends must implement the same [mandatory traps](#compare-backends-at-arithmetic-boundaries).

Type-check generics once. Share code when layouts, calling conventions and required operations agree. Otherwise specialize by representation or pass a descriptor for operations such as equality and cleanup. Diagnose unbounded specialization if no uniform fallback exists.

After choosing layouts, compute last uses on each control-flow edge. Apply section 12's ownership rules, then verify each path consumes every owned value exactly once and that block arguments agree on ownership. Give escaping closures an owned environment and a cleanup routine. Use stack storage only after proving the closure can't escape. Convert self-tail calls to loops after arranging cleanup and simultaneous argument moves.

### Native code starts with relocatable functions

Start with the Linux x86-64 [System V ABI](https://gitlab.com/x86-psABIs/x86-64-ABI) for scalar calls. Describe hidden closure arguments and aggregate returns explicitly. Generate adapters where Flint and C conventions differ.

1. Select instructions into virtual registers. Record fixed operands, flags, register classes and registers a call may overwrite. Keep an overflow branch paired with the instruction that sets its flags.
2. Use linear-scan register allocation. Spill live values around calls as needed, resolve simultaneous moves at block edges, save callee-saved registers and align the stack before calls. Record frame changes for unwinding.
3. Encode bytes directly and resolve local branches after laying out blocks. Return instructions, read-only constants, symbolic references, alignment, source lines and unwind records together. Keep final load addresses out of cached fragments.
4. Pack fragments into ELF objects in deterministic order. Use relative references for local symbols and platform relocations for imports. Let the compiler driver and linker handle startup files, archives, shared libraries and position-independent executables. Ship precompiled runtime and standard library objects per target and ABI.

The experimental emitter produced this sequence for 15%. The entry jumps to the current body. `cqo` extends the signed product into RDX:RAX before division. The experiment used `ud2` to trap. Flint should also identify the source location.

```asm
calculate_tax: jmp  body
body:          imul rax, rdi, 15
               jo   overflow
               cqo
               mov  ecx, 100
               idiv rcx
               ret
overflow:      ud2
```

For release builds, translate the same checked IR to LLVM. Represent overflow and cleanup explicitly. Don't tell LLVM that signed overflow is impossible where Flint must detect it. Start with full release links. Cache optimized units only when their keys cover imported bodies, specialization choices and optimizer settings.

### C headers have their own dependencies

Run a Clang-based importer on a cache miss. Track the target, sysroot, compiler version, flags, macros, include order, transitive header contents and failed probes that could change header selection. Store declarations, source locations, sizes, alignment and field offsets. Reimport changed headers, then invalidate only consumers of changed facts. A changed archive or library path still requires a link even if declarations stayed identical.

Start with fixed-width scalars, pointers, opaque handles and simple functions. [Libclang](https://clang.llvm.org/docs/LibClang.html) exposes only part of Clang. For unsupported aggregates, bit-fields, variadic calls or function-like macros, use a checked C shim or report the unsupported binding. Validate lifetime metadata separately from prototypes. Generate export headers and adapters from the same ABI record. Test callbacks and errors in both directions, and prevent failures from unwinding across unprepared C frames.

### Each executable needs its own history

Let developers select [mold](https://github.com/rui314/mold), [LLD](https://lld.llvm.org/) or GNU ld through the compiler driver for Linux ELF builds. Use the selected linker for clean builds and whenever patching is unsafe. Include its identity, version and flags in the link cache key. Switching linkers requires a fresh executable and layout map, but compatible object files remain reusable.

For incremental development builds, reserve stable function entries and bounded spare space for code. Calls and function pointers target the entries. If a body outgrows its slot, move it, resolve references at the new address and redirect the entry. Check alignment, inbound references and branch range. A five-byte x86-64 relative jump uses a signed 32-bit displacement from the next instruction.

**The latest edit alone can't tell us what to write to a standby file.** We tested two functions with an input of 200, alternating between two executable files:

| Step | Expected tax, discount | Observed result |
|---|---|---|
| Start with identical files | 26, 6 | Both match. |
| Change tax and exchange the files | 30, 6 | The published file matches. The standby still contains 26, 6. |
| Change only discount in the standby and exchange again | 30, 10 | The new process prints **26, 10**. The tax edit disappeared. |
| Reconcile both functions against the desired state | 30, 10 | The output matches a fresh link. |

Track the layout version and installed generation **per file**, separately from query validation. Apply all changes since that file's generation, including deletions and metadata. Rebuild if the history expired or the layout changed. Comparing both slots against the desired state matched fresh GNU-linked bytes across eight successive edits.

Patch only a private staging file whose lifetime the compiler controls. Mark it invalid before writing. Update code, constants, relocations, symbols, debug lines, unwind tables and any build identifier together. Validate the result, close writable descriptors and recheck the revision before an atomic [rename or exchange](https://man7.org/linux/man-pages/man2/rename.2.html) on the same filesystem. Discard uncertain state after a crash. Atomic publication alone doesn't guarantee durability.

Use a fresh file if an older image is [still executing](https://man7.org/linux/man-pages/man2/open.2.html). A writable open doesn't rule out readers or mappings. Leave published files immutable when external readers, hard links or debuggers can outlive the build. Fall back to a full link for new imports, out-of-range branches, exhausted space or unsupported metadata changes. This updates future launches only.

**`flint run` launches its own successful build.** Under the output's publication lock, pin that exact file before another build can replace the path. On Linux, open the executable and launch by descriptor. Exclude its file identity from every writer's staging pool until launch succeeds or fails. Use a fresh staging file if exclusivity is uncertain. Never retry a failed launch by opening the latest path. If a revision loses the publication race before it can be pinned, report that it was superseded.

We held a descriptor for hello world, replaced the public path with a different executable and launched through the descriptor. Using a fresh staging file preserved hello world in 20 of 20 trials. Overwriting the retired file in place ran the other program in all 20 controls. The descriptor pins the file's identity, not its bytes.

### How mold, LLD and GNU ld compare

**Mold had the lowest median of the three full linkers on both inputs.** Even the small program took 18.444 ms through GCC with mold, above the entire incremental build budget. Try mold first for full Linux links and compare real projects before choosing a default.

This experiment differs from section 6. A small Python emitter generated a relocatable ELF64 function. A precompiled C host passed an integer through SQLite and called that function. The initial 19-byte body fit a 20-byte slot. A multiplier of 135 required 22 bytes, so the body moved within a reserved 64-byte region. The caller stayed unchanged. An existing process continued to return 26 while new launches returned 30 and then 270.

| Emit and publish method | SQLite host, median / p95 | Same host plus 16 MiB read-only padding, median / p95 |
|---|---:|---:|
| GCC driver and mold | 18.444 / 20.238 ms | 35.462 / 46.529 ms |
| GCC driver and LLD | 21.037 / 25.837 ms | 47.878 / 52.607 ms |
| GCC driver and GNU ld | 21.087 / 22.813 ms | 42.236 / 48.970 ms |
| Copy, patch and rename | 0.221 / 0.292 ms | 22.357 / 27.246 ms |
| Patch private standby and exchange | 0.052 / 0.074 ms | 0.057 / 0.088 ms |

We ran all five methods in shuffled order each round on a Linux x86-64 orb with two virtual CPUs and ext4. GCC 14.2 used `-fuse-ld=mold`, `-fuse-ld=lld` or `-fuse-ld=bfd` with identical input objects and build IDs disabled. The small executables measured 12,184 bytes with mold 2.37.1, 8,816 with LLD 19.1.7 and 16,720 with GNU ld 2.44. Both patch methods started from the GNU ld image.

Each method and size had five warm-ups and 50 timed updates. Rates cycled through 15, 135 and 13. We checked ten inputs per executable outside the timer. Eight separate boundary cases matched fresh GNU links byte for byte. Overflow trapped.

The timer included function emission and file publication. It excluded source discovery, frontend work, cache validation, debug updates, execution and durable writes. The patcher knew the offset and rewrote one reserved region. Padding exercises copying cost without adding a large project's symbol graph. **The 0.057 ms median measures a bounded update, not a Flint build.**

### Clean builds include linking and publication

Time a fresh compiler process from launch to publication of a runnable development executable, with no project cache, local dependencies and warm filesystem caches. Include source discovery, checks, debug information, object emission and a full link. Run the executable outside the timer and verify stdout and exit status. Use five warm-ups and 50 measured builds per case in shuffled order. Report median and p95 separately. Compare the median with [section 7's targets](#7-what-counts-as-ultra-fast) on a named reference machine.

Start with two single-module fixtures. Hello world prints `Hello, world!` and a newline. The 1,000-line fixture has one import, 249 four-line functions and a three-line `main`. Function 1 adds 1 to its input. Each subsequent function calls its predecessor, binds the result and adds its own index. Print function 249 applied to zero: `31125`. Keep all calls reachable. Add representative multi-module workloads before extrapolating from this chain.

| Workload | Flint target | C compile, link and publish, median / p95 | Prebuilt C object, link and publish, median / p95 |
|---|---:|---:|---:|
| Hello world | < 10 ms | 37.906 / 48.345 ms | 20.040 / 26.738 ms |
| 1,000 lines | < 20 ms | 123.328 / 150.908 ms | 21.030 / 29.786 ms |

These are C equivalents on a two-vCPU Linux x86-64 orb with GCC 14.2, `-O0 -g -ftrapv -fPIE -pie` and mold 2.37.1. Both columns include compiler driver startup and atomic rename. Neither isolates the linker. The earlier 18.444 ms result used a SQLite host. See the [Flint 0.1.0 measurements](bench/README.md) for the native compiler with GNU ld. Compare full-link paths on these fixtures before proposing a custom linker. Standby patching can't improve a first build.

### What the prototype must demonstrate

| Stage | Acceptance test |
|---|---|
| Clean compiler | Compile two modules to ordinary objects and call them from C. Check signed boundaries, spills, nested calls, stack alignment and backtraces. |
| Incremental frontend with full links | Replay edits, reversions, errors, deletions, layout changes and restarts. Compare diagnostics, locations and behaviour with clean builds. A rate edit must leave the caller's checked result and code untouched. |
| SQLite application | Import real headers and call both ways. Exercise closures, `Result` and failures during prepare, bind and step. Close each acquired handle once. |
| Optional executable patching | Alternate edits, grow bodies, remove symbols, interrupt writes and launch concurrent readers. Compare with fresh links and check debug locations and unwinding. |
| LLVM release | Compare results, traps, cleanup and C ABI behaviour with the development backend. Measure runtime and code size before adding specialization or another target. |

Report cold CLI builds, warm disk-cache builds, resident edit-to-executable time and editor diagnostics separately. Record median and p95 wall time, critical path, peak memory, queries repeated, reasons for invalidation, functions regenerated, bytes written and full-link fallbacks. Start with correct clean links and reusable callers. Use those measurements to decide when executable patching justifies its complexity.

## 14. Intermediate representation

Use **one typed control-flow graph per function, with two verified forms**. Core IR describes what the program computes. Owned IR makes transfers, borrows and cleanup explicit before either backend turns a string, a borrowed view or a statement handle into a pointer.

| Form | What it preserves | What the compiler checks |
|---|---|---|
| Typed syntax | Names, source locations, patterns, pipelines and `use` | Types, scope, match coverage and source-level restrictions on escaping values |
| Core IR per generic definition | Typed values, symbolic fields, closures, calls, checked arithmetic and control flow | Definitions, operand types, constructor tests and branch arguments |
| Owned IR per compatible representation | Layouts, passing modes, copies, loans, drops and cleanup paths | Every path respects ownership and resource contracts |
| Backend form | Native register constraints and fixups, or LLVM instructions and attributes | The lowering preserves the checked semantics and calling convention |

### A branch transfers each owner once

```gleam
pub fn pick(flag: Bool, a: String, b: String) -> String {
  case flag {
    True -> a
    False -> b
  }
}
```

Suppose the function receives two owned strings and returns one. An owner represents one obligation to transfer or release a value. Two owners can refer to the same allocation. Passing the same owner twice would require an explicit copy.

```text
entry(flag: Bool, a: own String, b: own String):
  branch flag, join(a, b), join(b, a)

join(keep: own String, spare: own String):
  drop spare
  return keep
```

Only one branch runs, so neither input needs an extra retain. `drop` discharges one obligation. Whether it frees the allocation depends on other owners.

We generated all 16 combinations of `(a,a)`, `(a,b)`, `(b,a)` and `(b,b)` on the two edges. A Python model checked ownership. LLVM 19.1.7 checked the generated IR. A C harness counted outstanding references without freeing storage so it could inspect a broken result safely.

| Check | Result |
|---|---|
| LLVM verifier | A direct translation gave one predecessor two different incoming values for the same `phi`. Splitting the edges into distinct predecessor blocks fixed that error. LLVM then accepted all 16 variants. |
| Ownership model | Rejected 12 variants that repeated one owner and omitted the other on at least one edge. Four preserved both owners. |
| Behaviour | Only one of those four returned the intended input for both flags. Passing `(a,b)` on both edges balanced the counts but returned the wrong string on false. Passing `(a,a)` on false returned a released value and leaked `b` for distinct inputs. |

The correct version passed 20 native trials at each of `-O0` and `-O2`. These covered both flags, distinct and shared allocations, and a loop swapping arguments at selected iteration counts from zero to 1,000,001. **Structural validity, ownership safety and the intended result need separate checks.**

### Blocks make control flow and effects explicit

Use static single assignment (SSA). Each instruction result or block parameter defines a value once. Its definition must be available on every path to each use. Every block ends with one terminator. The entry block takes the function arguments and has no predecessors. A separate loop header receives the next iteration's values through its back edge.

Adopt [MLIR's block argument convention](https://mlir.llvm.org/docs/LangRef/#blocks). Bind arguments simultaneously. For `loop(y, x)`, sequential register assignments could overwrite an input. The direct backend should schedule parallel moves after register allocation, breaking cycles with a temporary register or spill slot. LLVM needs distinct predecessor blocks where two edges from one block pass different values to the same `phi`.

| Operations | Rule |
|---|---|
| `const`, `construct`, `project`, `make_closure` | Keep nominal types and field identities until layout selection. Projecting a field doesn't transfer ownership. |
| `add_checked`, `mul_checked`, `div_trunc`, `compare` | Produce an explicit overflow flag for checked arithmetic. Guard exceptional division before executing it. |
| `call`, `call_closure`, `call_c` | Record the signature and passing modes. Preserve the order of observable effects. Internal calls distinguish [three outcomes](#only-the-immediate-caller-owns-a-refused-argument). |
| `jump`, `branch`, `switch_variant`, `return`, `fail`, `trap` | Check arguments on every edge. Only the matching edge may inspect a variant's payload. `fail` propagates a runtime cause after cleanup. `trap` is fatal. |
| `copy`, `borrow`, `end_borrow`, `drop`, `unpack`, `finish` | Make ownership actions explicit in Owned IR. A resource operation can consume an owner and still report an error. |

Evaluate arguments once, left to right. Bind the input of a pipeline once. As in [Gleam's `use`](https://tour.gleam.run/advanced-features/use/), the rest of the block becomes a callback. A callback can run zero, one or many times even if it never escapes. Replace `result.try` with branches only when a known contract guarantees equivalent behaviour.

Remove unused expressions only when they're pure and total. Preserve potential traps, releases, I/O and callbacks. Treat unknown C calls as effectful. Don't move a borrow or a uniqueness check across a call that could invalidate it.

### Check the guard before moving a payload

```gleam
pub fn display(input: Result(String, Int), fallback: String) -> String {
  case input {
    Ok(text) if text != "" -> text
    _ -> fallback
  }
}
```

Borrow the payload to test the guard. If the guard fails, the next alternative still needs the complete input. End the borrow before taking the winning branch.

```text
entry(r: own Result(String, Int), f: own String):
  switch_variant r, Ok: inspect(r, f), Error: miss(r, f)
inspect(ok: own Result.Ok, f1: own String):
  view = borrow ok.text
  nonempty = string_not_empty(view)
  end_borrow view
  branch nonempty, hit(ok, f1), miss(ok, f1)
hit(ok2: own Result.Ok, f2: own String):
  text = unpack ok2
  drop f2
  return text
miss(other: own Result(String, Int), f3: own String):
  drop other
  return f3
```

`Result.Ok` abbreviates the original type plus proof of its tag. The edge to `miss` forgets that proof. `unpack` transfers the payload of an inline value. For a shared heap object it may have to copy the payload before releasing the container. Knowing the tag doesn't prove unique ownership.

### Insert ownership backwards and verify it forwards

Use [Koka's backwards liveness analysis](https://github.com/koka-lang/koka/blob/v3.2.9/src/Backend/C/Parc.hs) to decide where to insert operations. Independently verify the result using [Swift's ownership SSA](https://github.com/swiftlang/swift/blob/main/docs/SIL/Ownership.md) distinction between observing and consuming a value.

1. Compute liveness backwards until loop inputs stabilize. Translate each destination parameter to the argument on that edge. If another use follows a consuming use on the same path, insert `copy` for a shareable value. Reject copying a unique handle.
2. Drop an unused owner on the edge where it becomes dead. Split the edge if neither adjacent block can run the drop unconditionally. Mutually exclusive uses don't need a copy.
3. Initially pass every live owner explicitly across block boundaries. Keep temporary loans local to a block. End and reborrow from a forwarded base only when valid. A scoped callback parameter borrows from its caller. If a view can't safely cross a boundary, copy it where the API permits or reject the program.
4. Verify each block starting with its owned parameters. Track new owners and loans by their base. Consume only live owners without active loans. Check each successor independently against the same outgoing state. Each owner must be consumed or forwarded once, including on loop back edges. A normal return consumes the result and leaves no outstanding obligations.

**A child running across a branch needs a durable loan.** On successful admission, record the borrowed base, access mode and responsible scope in the verifier's state. Forward that obligation through branches, loops, waits and failure edges. At a merge, protect every base that may still be on loan. Unlike a temporary loan, it can't end and restart at a block boundary while the child can still access the value.

The scope carries these obligations independently of result handles. On either exit from the scope body, forward the outstanding loans to the scope's join block. Keep each loan until the [mandatory join](#a-borrow-must-outlive-the-join-and-be-safe-on-the-worker) proves all borrowers finished cleanup. Reject a drop, move, overwrite or conflicting access before then, including through aliases. A refused launch creates no child loan. The verifier needs no new source-level token or runtime allocation per branch.

Measure argument counts and peak storage in wide functions before adding implicit cross-block ownership. Defer destructive reuse until the rules work without it. Only overwrite compatible storage after proving exclusivity for that node, and never expose a partially built value.

### Cancellation leaves an entered function without a value

Use the same [call outcomes](#only-the-immediate-caller-owns-a-refused-argument) on both backends from the first task prototype. A refusal before entry leaves prepared arguments with the caller. Once the callee accepts them, cancellation takes its **failed after entry** path. For example, a cancellation check in `total() -> Int` branches to cleanup and ends in `fail Cancelled`. It never fabricates an integer, returns an application `Error` or unwinds through C.

Register each provider's cleanup as soon as acquisition succeeds, before the next cancellation check. On failure, run cleanup for initialized owners in reverse acquisition order, [waiting at a borrowed frame](#cleanup-stops-at-the-frame-the-worker-still-borrows) when necessary. Each entered caller skips the normal result, cleans up its remaining owners and propagates the cause to the [task boundary](#the-scope-reports-runtime-failure-after-joining). Verify that `fail` leaves no unpaid obligations. This path is mandatory for cancellation even when [stack exhaustion is fatal](#21-stack-exhaustion-and-cleanup).

### Cleanup can fail after consuming a handle

For a statement, acquire a cleanup obligation only when preparation succeeds and yields a non-null statement. A connection follows a different rule. [SQLite can return a handle even on open failure](https://www.sqlite.org/c3ref/open.html). Register cleanup for every non-null connection immediately. On failure, copy the error, skip the callback and close the handle once. Opening `/dev/null/absent.db` with SQLite 3.46.1 returned `SQLITE_CANTOPEN` and a non-null handle. Closing it returned `SQLITE_OK`.

Route every success and recoverable error after statement acquisition through a common block:

```text
cleanup(stmt: own Statement, prior: own Result):
  status = finish stmt
  return combine(prior, status)
```

`finish` consumes `stmt` even when it reports an error. Preserve an earlier error as primary. If only cleanup fails, report that error and drop the unused successful payload. Never retry finalization on a consumed handle. Structured cancellation must take a cleanup path. Reserve `trap` for fatal process termination without a cleanup guarantee.

We ran a hand-written LLVM function and C helpers against SQLite 3.46.1 at `-O0` and `-O2`. In all seven cases, `sqlite3_next_stmt` found no remaining statement.

| Path | Finalizations per run | Observation |
|---|---:|---|
| Comment-only SQL or prepare error | 0 | Neither produced a live statement. |
| Bind out of range | 1 | Bind returned 25. Finalize returned 0. Returning only the cleanup status would hide the error. |
| Integer overflow during `step` | 1 | Step and finalize both returned 1. The handle was gone. |
| No row or SQL `NULL` | 1 | The wrapper distinguished the two outcomes. |
| Text with an embedded zero | 1 | All three bytes, `A`, zero and `7`, survived finalization. |

Read [column text and its byte length](https://www.sqlite.org/c3ref/column_blob.html), check conversion errors and copy before [finalization](https://www.sqlite.org/c3ref/finalize.html). The experiment tested copying. A zero-copy API would also have to prevent invalidation through aliases while a view is live.

### Compare backends at arithmetic boundaries

Signed `Int` addition, subtraction, multiplication and negation trap on overflow. Division truncates towards zero and traps on the minimum `Int` divided by −1. These semantics are mandatory in development and release, even when a later operation would bring the result back into range. The compiler may remove a check it proves redundant. Section 6's proposed switch to disable checks doesn't apply. Test both backends and modes at each boundary and its nearest valid neighbour, with optional diagnostics off as well as on.

Remainder (`%`) follows truncating division: −7 % 3 is −1. A zero divisor gives zero for `/`, `%` and `/.`, including negative floating-point zero. Both operands still evaluate. The minimum `Int` modulo −1 is zero. Handle that pair before emitting x86-64 `idiv` or LLVM `srem` so an unrepresentable quotient doesn't break a representable remainder.

For `amount * 15 / 100`, check multiplication even if the final result would fit. The section 13 emitter used `imul`, `jo` and `idiv`. Separate LLVM IR used [`llvm.smul.with.overflow.i64`](https://llvm.org/docs/LangRef.html#arithmetic-with-overflow-intrinsics), a conditional trap and `sdiv`. At `-O2`, LLVM replaced division by 100 with multiplication and shifts but kept the overflow branch.

The direct emitter and LLVM at `-O0` and `-O2` agreed with an independent integer calculation on 1,017 inputs. These included negative rounding and both signs of 614,891,469,123,651,720, the last safe magnitude. Each build trapped on the next magnitude in both directions and on both signed 64-bit extremes. This tests the proposed arithmetic semantics, not a shared Flint implementation.

Don't encode a required overflow check as `mul nsw`. [LLVM](https://llvm.org/docs/LangRef.html) can treat overflow as poison. Guard zero divisors and the minimum signed integer divided by −1 before `sdiv`.

### Keep IR storage local to each function

Share block, instruction and value storage between Core and Owned IR. A stage tag restricts legal operations. Use dense local indices, instruction ranges per block and operand and result ranges per instruction. Keep origins, names, large constants, signatures and edge arguments in side tables. Build predecessor and use lists on demand. Never mutate a cached generic body to specialize it.

Key Core IR by resolved body and contracts read. Key Owned IR by Core result, representation, ownership rules and layout dependencies. Key machine fragments by Owned result, target features, ABI, backend and code generation options. Use stable symbols and deterministic local numbering for fingerprints. Keep source maps separate so moving a comment can refresh debug information without changing instructions.

**Build a deterministic printer, verifier and small Core interpreter before an optimizer.** Compare selected values, traps, release counts and cleanup order across clean and incremental builds. Measure time per pass, peak storage, edge operands, copies inserted and functions rebuilt. Defer full memory SSA and a public serialized IR format until measurements justify them.

## 15. Type system

Keep **Gleam-style types and inference for ordinary code**. Separately check which resources a value needs after evaluation. This lets the compiler reject a closure that would read a closed handle without requiring lifetime annotations on ordinary functions.

### Two closures with the same type need different answers

```gleam
import vault

pub fn later() -> fn() -> Int {
  use h <- vault.with_handle()
  fn() { vault.read(h) }
}

pub fn snapshot() -> fn() -> Int {
  use h <- vault.with_handle()
  let n = vault.read(h)
  fn() { n }
}
```

Suppose `with_handle` closes `h` when its callback returns. Flint should reject `later` because the returned closure needs the handle when it runs. It should accept `snapshot` because the closure needs only an integer it already owns. Both functions return `fn() -> Int`.

We built both examples with Gleam 1.19.2's JavaScript target. An opaque `Handle` wrapping 42 prevented clients from calling its private constructor. Clients could still return the handle or capture it. Both closures returned 42 because the mock had no close operation. **Opacity controls construction and inspection. It doesn't impose a lifetime.**

In OCaml 5.3.0 we tried a stronger contract. The callback had to accept a handle for any region `'s`, while its result type `'a` had to be independent of that region:

```ocaml
type 'a job = { run : 's. 's handle -> 'a }
```

OCaml rejected returning the handle directly or inside `Some`. It accepted returning a closure over the handle and storing such a closure in an outer reference. We marked the mock handle closed after the callback. Both delayed reads raised the harness's `read after close` error. Reading immediately or capturing the integer instead returned 42. This shows the limit of checking only the visible result type in this encoding.

### Named types and aliases serve different purposes

| Feature | Proposed rule |
|---|---|
| Type identity | Support built-ins, named types, tuples, functions and type variables. Identify a named type by package, module and declaration. Check the number of type arguments and keep parameters invariant initially. |
| Wrappers and aliases | `pub type Usd { Usd(Int) }` and `pub type Cad { Cad(Int) }` define distinct types. `pub type Usd = Int` and `pub type Cad = Int` name the same type. Use a wrapper to enforce a distinction. |
| Visibility | Public variants allow construction and matching. An opaque type hides its constructors and fields outside its module. Track layout dependencies separately from source visibility. |
| Field access | Resolve fields on a known named type. A field must have a compatible type on every possible variant unless a pattern narrows the receiver first. Don't search the project for a matching label. |
| Numbers | Default integer and floating literals to `Int` and `Float`. Keep their operators distinct. Range-check literals in a fixed-width context. Require checked conversions for narrowing and signedness changes. Keep `Int`, `Int32`, C `size_t` and pointers distinct even when they fit in the same register. |
| Equality | Support primitives and data with a visible equality contract. Exclude closures and resource handles from safe structural equality. Pass an explicit comparator for unconstrained generic values. |
| Errors | Treat `Result(a, e)` as ordinary data. Unify error types through `result.try`. Use `map_error` or an explicit constructor when they differ. Don't widen the error type implicitly. |

Gleam rejected mixing distinct currency types but accepted matching aliases. It also accepted `pub fn same(x: a, y: a) -> Bool { x == y }`. Requiring a comparator in that last case is a proposed departure. It avoids silently assigning equality semantics to a native callback or a live resource.

### Generalize module functions and keep local bindings monomorphic

Start with rank-1 inference. A module function can quantify type variables at its outer boundary. Each use gets fresh unknowns. An ordinary parameter or local binding has one type within its scope. Passing a generic function as an argument picks one instance for that use.

```gleam
fn id(x) { x }

pub fn pair() -> #(Int, String) {
  #(id(7), id("hi"))
}
```

| Calling the same function at `Int` and `String` | Gleam 1.19.2 | OCaml 5.3.0 | Proposed Flint |
|---|---|---|---|
| Call the module-level `id` directly | Accepted | Accepted | Accept |
| Bind a local identity lambda | Rejected | Accepted | Reject initially |
| Bind `let f = id` locally | Rejected | Accepted | Reject initially |
| Receive an ordinary function parameter | Rejected | Rejected | Reject |

Following [Gleam's generic functions](https://tour.gleam.run/functions/generic-functions/) means introducing `let f = id` can break a program. Show the call that fixed the argument type and the conflicting call. Suggest using the module function directly. If local polymorphism proves useful, consider generalizing syntactic values with no restricted captures. Generalizing arbitrary calls can let incompatible types share mutable state, as [OCaml's value restriction](https://ocaml.org/manual/5.3/polymorphism.html) illustrates.

### Expected types resolve lambdas and fields

```gleam
pub fn names(users: List(User)) -> List(String) {
  users |> list.map(fn(user) { user.name })
}
```

For `map: fn(List(a), fn(a) -> b) -> List(b)`, the input fixes `a` to `User` and the expected result fixes `b` to `String`. Check the lambda against `fn(User) -> String` and resolve `name` on `User`. In a private function without a result annotation, the field can determine `b` instead.

We tested a local implementation of `map` in Gleam. It returned `["Ada"]` for the test user. An isolated `fn example(u) { u.name }` failed with `Unknown type for record access` even when only one record in the module declared that field. Requiring a known receiver keeps unrelated declarations from changing the answer.

Check one declaration or [mutually recursive group](https://github.com/gleam-lang/gleam/blob/v1.19.2/compiler-core/src/analyse.rs#L284-L320) at a time:

1. Resolve imports and register named types, parameter counts, constructors and labels. Reject alias cycles. Allow recursive named data with a finite representation, choosing indirection during layout.
2. Infer omitted types and treat declared type variables as rigid inside the body. `pub fn id(x: a) -> a { x + 1 }` cannot silently specialize `a` to `Int`. Instantiate fresh flexible variables at call sites.
3. Give recursive functions provisional monomorphic signatures. Infer the group together, then generalize only variables that aren't free in the surrounding environment. Keep recursive calls at one instantiation initially and diagnose unsupported polymorphic recursion.
4. Allocate unification variables per group and link each to a representative. Unify matching constructors and their arguments recursively. Reject a binding that contains itself, such as the infinite type required by `f(f)`. Keep the source reason for each constraint separately so simplifying links doesn't erase diagnostic information.
5. Propagate known types into lambdas, patterns and calls. Defer unresolved field accesses until the available constraints settle. Ask for a receiver annotation if the type remains unknown.
6. Check coverage before generating Core IR. A guarded arm can fail. `Ok(s) if s != ""` plus `Error(_)` still misses `Ok("")`. Gleam reported the missing family as `Ok(_)`. Flint should give a concrete example when it can construct one cheaply.

### A capture set records what the result still needs

Borrow the separation of types and modes from [OxCaml](https://oxcaml.org/documentation/modes/intro/) and the idea of tracking what closures retain from [Scala's experimental capture checking](https://docs.scala-lang.org/scala3/reference/experimental/cc.html). Give each scoped callback invocation a fresh scope identity. Let `D` denote a connection's scope and `S` its statement's nested scope. These identities belong to the checker. They aren't handle names or memory addresses.

| Expression | Required scopes after evaluation | Where the value can go |
|---|---|---|
| `db` or `fn() { read(db) }` | `D` | Within the connection callback |
| `fn() { read(stmt) }` | `S`, nested in `D` | Within the statement callback |
| `Ok(fn() { read(stmt) })` | `S` | Wrapping the closure doesn't extend its lifetime. |
| `let n = read_int(stmt)` followed by `fn() { n }` | None | The closure can leave both callbacks. |
| `#(read_int(stmt), stmt)` | First field: none. Second: `S` | The first field can leave independently. The tuple cannot. |

Track resources reachable from the result separately from resources used to compute it. A closure retains the captures of its free variables, including indirect captures. At a branch, combine the possible capture sets. Preserve field information for known tuples and records. Treat opaque results conservatively unless the API promises an independent value. Aliases, `Result`, generic substitution and function conversions must preserve dependencies.

Check each destination, including returns, longer-lived storage, retained callbacks, worker handoffs and calls to unknown C code. Every required scope must remain live wherever the destination may use the value. Checking only the return misses the stored closure in the OCaml example. Reject a thread-affine capture on a worker even if that worker joins before scope exit.

### Tracking individual fields avoided 12 false rejections

We built a Python model with three closures: read the connection later, read the statement later or return an integer copied now. We combined all nine ordered pairs with five operations (read now, call later, wrap or select either field) and four use sites (inner scope, outer scope, returned or stored). For each of the 180 cases we ran both branch outcomes, closing the mock scopes that had ended before use. A case was unsafe if either outcome read a closed resource.

| Static rule | Unsafe cases accepted | Safe cases rejected |
|---|---:|---:|
| Check only `fn() -> Int` | 72 | 0 |
| Combine the captures of the entire tuple | 0 | 12 |
| Preserve each field's captures when selecting it | 0 | 0 |

The model classified 108 cases as safe at runtime and 72 as unsafe. Field-level tracking distinguished them all in this experiment. The model assumes known function behaviour. It doesn't establish safety for arbitrary aliasing, foreign code, recursion or concurrency.

### Declare what a function may keep

Initially restrict ordinary generic parameters to reusable, freely storable values. A scoped handle can't pass through an unrestricted generic `identity`, container API or callback registration just because the types unify. Compiler-known constructors can preserve captures locally. Add more general borrowing contracts when a useful program needs them.

These are proposed **interface contracts**. The spelling in Flint source remains open.

| Contract | Caller obligation or guarantee | Callee obligation |
|---|---|---|
| Ordinary parameter | Supply a value that may escape. | The callee may retain it. |
| Borrowed handle | Keep the handle live for the call. | Don't store, return or close it, or retain it through a closure. |
| Non-escaping callback | The callback may capture a live outer borrow. | Don't retain or return it or pass it to a retaining function. It may still run multiple times. |
| Scoped child body | Supply captures valid through the join. | `task.start` may keep the body until the scope joins. Invoke it at most once and release its captures even if it never starts. |
| Scoped provider | The callback receives a fresh loan that must stay inside its scope. | Own cleanup and prevent the loan from leaving through a result or side effect. |
| Independent result | The caller may keep the result after the resource closes. | Return a value with no hidden dependency on the borrowed input. |

Check retention and invocation count independently. Reject a callback that consumes a captured owner if it can run twice. If it can be skipped, its contract must also say who discharges that owner. Ordinary closure destruction can release an owned buffer. It can't silently discard a [task result right](#each-normal-path-must-await-or-discard). Keep result handles in the owning scope body and out of nested closures in the first prototype.

**Permission to retain a value doesn't grant permission to share it.** An ordinary parameter grants no [worker permissions](#a-borrow-must-outlive-the-join-and-be-safe-on-the-worker) beyond those guaranteed by its type. An `Int` can cross workers. An unconstrained generic value or plain callback can't. Declare any required transfer or sharing permission on public parameters. Check the body using only those guarantees and each argument using its entire capture graph. Preserve restrictions through storage, returns and function conversions. An opaque value without a published guarantee can't acquire one by passing through a generic helper.

For example, reject `twice(f: fn() -> Int)` with body `task.all { f(), f() }` until its signature requires a callback safe to share across workers. Compile callers against that signature alone. Accept a closure over an immutable table, reject one over a movable but exclusive C context and allow the latter in a sequential helper that calls it twice on its owner. Concurrent invocation requires more than permission to call twice.

Allow the same guarantees on function-typed fields, service requirements and results. Check them when constructing a record, supplying a provider or returning a value. For example, a function that uses one `Clock` in two concurrent children must require a shareable provider in its `needs` contract. A local clock that borrows an exclusive handle can still serve sequential callers.

In section 3's `find_user`, `with_statement` borrows the outer connection. The continuation passed to `result.try` captures the statement, so `result.try` also needs a non-escaping callback contract. `query_string` must return an owned copy. The `use` syntax alone guarantees none of this. A wrapper that stores a callback it promised not to retain should fail in its own body.

A SQLite column view can expire while its statement remains live. Start by copying text. A zero-copy API would need to prevent stepping, resetting, finalizing and incompatible conversions through every alias while a view survives. Keep raw C imports unsafe until a wrapper enforces reviewed contracts for lifetime, nullability, retention and invalidation.

### A serial SQLite query returns owned text

Use this proposed fixture in place of section 3's sketch. A fibre-free `main` can call it directly. The annotations describe [where the binding may run](#blocking-c-calls-require-a-separate-placement-check).

```gleam
import flint/result
import sqlite

@native_only
@no_suspend
pub fn find_user(path: String, id: Int) -> Result(String, sqlite.Error) {
  use db <- sqlite.with_connection(path)
  use stmt <- sqlite.with_statement(db, "SELECT name FROM users WHERE id = ?")
  use _ <- result.try(
    sqlite.bind_int(stmt, 1, id) |> result.map_error(sqlite.BindFailed),
  )
  sqlite.query_string(stmt)
}
```

Both providers lend their handle to a non-escaping callback at most once. Each returns `Result(a, sqlite.Error)` and closes its own resource after the callback. `bind_int` takes a 64-bit `Int` and returns `Result(Nil, sqlite.BindError)`. `BindFailed` converts its error explicitly. `query_string` copies one column and returns `Result(String, sqlite.Error)`, distinguishing `NoRow`, `NullColumn` and `InvalidUtf8`. Verify the successful string after both handles close. Reject returning a closure over `stmt` instead.

### Export checked contracts and keep the solver local

Publish type schemes, labels, visibility, constructor sets and checked contracts per declaration. Include retention, invocation count, [worker access](#a-borrow-must-outlive-the-join-and-be-safe-on-the-worker), [suspension bounds and placement](#public-functions-may-suspend-unless-they-promise-otherwise), including dependencies on callback parameters. Normalize type variables by binding position so renaming `a` to `item` doesn't invalidate callers. Store layout and ABI facts separately. Don't persist unification variables or scope identities from individual calls.

A private body edit that preserves its signature and contracts should stop locally. Adding a public variant requires revisiting coverage. Changing callback retention requires revisiting capture checks even if types and register layouts stay the same. Core IR carries the resolved facts. Owned IR independently verifies the resulting transfers and cleanup.

An illustrative diagnostic for `later`:

```text
The returned function would read a closed handle.
  h is borrowed by the callback to vault.with_handle.
  fn() { vault.read(h) } captures h and leaves that callback.
Read the integer before returning the function, then capture the integer.
```

**First prototype:** accept `names`, `pick`, `snapshot`, exhaustive guarded matches and the SQLite wrapper. Reject `later`, its wrapped and stored variants, a false generic signature and a callback retained in violation of its contract. Compare clean and incremental builds after each edit. Measure solver time, capture-set size, diagnostic quality and callers rechecked. Defer traits, inferred effect rows, structural records and general higher-rank polymorphism until a concrete program needs them.

## 16. Traits, interfaces and effects

Start with **functions for individual operations and named records for interfaces**. Prototype [section 8's `needs Clock`](#explicit-services) as a checked argument supplied by the caller. Keep `Result` for recoverable errors. Defer automatic trait lookup and handlers that can suspend and resume their callers.

A collection needs a consistent definition of equality. A greeting needs a particular clock when it runs. A callback that keeps a clock needs permission to retain it. Treat these as separate questions about implementation choice, service requirements and ownership.

### A collection must remember how it compares keys

```gleam
pub type User { User(id: Int, name: String) }

pub fn same(x: a, y: a, equal: fn(a, a) -> Bool) -> Bool {
  equal(x, y)
}

pub fn compare_users() -> #(Bool, Bool) {
  let x = User(1, "Ada")
  let y = User(1, "Grace")
  #(
    same(x, y, fn(a, b) { a.id == b.id }),
    same(x, y, fn(a, b) { a.name == b.name }),
  )
}
```

Gleam 1.19.2 returned `#(True, False)` for these comparisons. Both answers are useful. The question is how long the caller's choice must stay consistent.

| Use | Proposed rule |
|---|---|
| One search or sort | Take an explicit predicate or comparison function. Two calls can choose differently. |
| A hash table | Use structural equality and derive the hash from the same type layout. For identity by user ID, store the ID as the key. |
| Combining tables | Prefer the right value on duplicate keys or pass a function that combines the left and right values. |
| A canonical operation across libraries | Consider a trait when callers repeatedly pass the same implementation. Keep an explicit alternative for local policies. |

An immutable `Dict(k, v)` is shareable when its keys and values are shareable. The dictionary stores no callbacks. A function taking `d: Dict(Int, String)` can run `task.all { dict.get(d, 1), dict.get(d, 2) }` without seeing how the dictionary was built. Equal keys must hash alike across all snapshots. For example, `-0.0` and `0.0` compare equal, so the runtime hashes them both as zero.

In OCaml 5.3.0 we applied [`Set.Make`](https://ocaml.org/manual/5.3/api/Set.Make.html) to two ordering modules. The same users produced a set of size one by ID and two by name. The compiler rejected `Ids.union ids names` because `Set.Make(ById).t` and `Set.Make(ByName).t` are distinct types. A record of functions alone doesn't give that guarantee.

### Implementation choice and dispatch are separate decisions

A trait bound such as `a: Eq` lets generic code demand an operation for a type. A record such as `Clock(hour: @no_suspend fn() -> Int)` carries a particular implementation and its state. A caller can pass two clocks of the same type. Any package can construct an adapter for a public record without adding methods to another package's type. [Go's structural interfaces](https://go.dev/ref/spec#Interface_types) also allow independent implementations, but Flint would need rules for matching method sets in a language built around module functions.

Rust 1.85.1 rejected a second `Same for User` implementation (E0119) and an implementation of `Display` for `Vec<User>` (E0117). Rust's [coherence rules](https://doc.rust-lang.org/reference/items/implementations.html#trait-implementation-coherence) prevent independent libraries from selecting conflicting implementations. If Flint adds traits, start with a narrower rule: allow one concrete implementation per trait and nominal type, declared with the type. Use local wrappers for foreign types. Resolve a qualified operation from the declared bound or that exact pair. Defer blanket implementations, overlapping rules and operator overloading.

In optimized x86-64 Rust assembly, a generic clock reader instantiated with `Fixed` became a load and return. A reader taking `&dyn Clock` jumped through a method table. This shows two dispatch strategies without measuring their relative speed. Flint could [share generic code](#generics-need-particular-attention) across compatible representations and pass the selected operations as a hidden record. Specialize known calls in release builds only if measurements justify it.

### A delayed read distinguishes a requirement from a capture

Suppose a function is created under a clock showing 9 and called later under a clock showing 17. Which time does it read?

| Experiment | Observed result |
|---|---|
| Capture a `Clock` value in Gleam 1.19.2 | 9. The closure kept the original clock. |
| Return a function that still requires `clock` in Koka 3.2.9 | 17. Calling it without a handler failed to build. |
| Install a fixed handler inside the returned Koka function | 9. Its inferred function type no longer required `clock`. |

**Proposed rule:** `needs` belongs to the function being called. Creating a function doesn't silently bind the current provider. Capture a value explicitly to keep a particular clock.

```gleam
pub type Clock { Clock(hour: @no_suspend fn() -> Int) }

pub fn read() -> Int needs Clock {
  clock.hour()
}

pub fn bind(c: Clock) -> fn() -> Int {
  fn() { c.hour() }
}
```

`read` has type `fn() -> Int needs Clock`. Reject silently converting it to `fn() -> Int`. By contrast, `bind(Clock(hour: fn() { 9 }))` returns a function that needs no caller-supplied clock. It still retains `c`. If `c` closes over a borrowed statement, [section 15's capture checks](#a-capture-set-records-what-the-result-still-needs) must prevent escape even when the requirement list is empty.

In [Blood 0.0.26](https://github.com/anomalyco/blood/blob/v0.0.26/docs/guide/effects.md), a helper declaring `needs { std.sys.Clock }` passed under `Clock.Fixed` on both the VM and the native backend. Removing the declaration failed with `service_wiring` inside the helper, even though the test still supplied the clock.

For Flint, check public requirements as explicit upper bounds. Infer private ones per recursive group. Combine requirements across calls and branches. A nested `provide` evaluates its provider once in the outer context, supplies that service to the body and restores the outer choice on exit. Keep the requirements of constructing the provider. If a provider itself needs another service to run, supply it explicitly or propagate that requirement. Koka inferred `source` for a clock handler that called `lookup()`. Supplying the source gave 11. Use explicit parameters when two clocks must be accessible at once.

### Forward services when the callback runs

In the proposed syntax, `needs Clock` binds the provider as `clock` inside the body. Require an explicit alias on an import that would collide with that name. `provide` selects a service by its nominal type. With section 16's `Clock` and section 8's `greeting`, the current test is:

```gleam
import flint/service.{provide}

pub fn morning_test() -> Nil {
  use <- provide(Clock(hour: fn() { 9 }))
  let assert "Good morning" = greeting()
  Nil
}
```

Give `provide` and `result.try` a checked forwarding contract. At invocation, pass the active providers for the callback's requirements. `provide` supplies its own service and forwards the rest. `result.try` supplies none and calls its continuation only on `Ok`. Check requirements even on paths that may skip the call. A non-escaping continuation can borrow the providers for that invocation. An escaping function must keep its `needs` type or explicitly capture permitted values. Never erase requirements by capturing the providers in scope at creation.

Test a delayed callback requiring `Clock` and `Zone`, created with values 9 and 11. Invoke it through `result.try` inside `provide` for clock 17: expect `(17, 11)`. Nest zone 23 and expect `(17, 23)`. On leaving each scope, expect `(17, 11)` then `(9, 11)`, including after an ordinary `Error`. A skipped continuation must perform no read. Cleanup on cancellation restores the outer bindings without resuming the cancelled body.

### `map` tests whether effect polymorphism is worth adding

Initially, let `list.map` invoke a non-escaping callback sequentially with no hidden service arguments. For example, `list.map([1, 2], fn(x) { x + c.hour() })` can borrow a particular clock. The call [inherits the callback's suspension bound](#public-functions-may-suspend-unless-they-promise-otherwise) independently of its service requirements. In contrast, `task.map` requires a callback safe to share across workers.

If callers often write adapters just to forward services, try one shared requirement variable, `e`, before inferring arbitrary sets of effects:

```text
map : fn(List(a), fn(a) -> b needs e) -> List(b) needs e
```

The caller must supply whatever the callback requires, even if the list happens to be empty. [Koka's effect polymorphism](https://koka-lang.github.io/koka/doc/book.html) supported this signature shape. Adding the hour to `[1, 2]` produced `[18, 19]`. The compiler rejected a function declared `total` that mapped the unhandled clock read. Combining several callbacks, removing a handled service from an unknown set and nesting duplicate handlers can wait.

An empty service list **doesn't prove purity**. A captured clock can read the OS, a C call can write a file and arithmetic can trap. Keep [the IR's checks for observable effects and termination](#blocks-make-control-flow-and-effects-explicit) separate.

### A clock doesn't need to suspend its caller

Koka's `fun` operations can return normally. Its `ctl` operations can capture the rest of a computation as a continuation. A choice handler that resumed twice produced `[9, 17]` from one choice. Replaying code that owns a SQLite statement would require a rule for who finalizes it.

Even [OCaml's one-shot handlers](https://ocaml.org/manual/5.3/effects.html) need a cleanup policy. We suspended an operation inside `Fun.protect` in OCaml 5.3.0 and counted calls to its cleanup function.

| Handler action | Cleanup calls | Outcome |
|---|---:|---|
| Resume normally | 1 | The operation returned 9. |
| Abandon the continuation | 0 | The handler returned without running cleanup. |
| Discontinue with a cancellation exception | 1 | The suspended computation unwound. |
| Try to resume twice | 1 | The runtime rejected the second attempt. |

Keep service operations such as `Clock.hour` [non-suspending](#public-functions-may-suspend-unless-they-promise-otherwise). A function that needs the service can still suspend for other reasons. Use `Result` for recoverable errors and [explicit cleanup paths](#cancellation-leaves-an-entered-function-without-a-value) for structured cancellation. Don't suspend or unwind through arbitrary C frames. A task must receive providers it can safely use on its worker, even when its parent waits for it.

### A retained C callback needs an owner even on failure

In a C probe against SQLite 3.46.1, `SELECT hour()` returned 9. Replacing the function destroyed the first context. Registering another function with invalid arity −2 returned 21 and destroyed the rejected context **before the call returned**. The replacement still returned 17. Closing the database destroyed its context. Each destructor ran once.

For [`sqlite3_create_function_v2`](https://www.sqlite.org/c3ref/create_function.html), pass a C entry point and an owned context with a destructor. The wrapper transfers the context on both success and failure. Dropping it again on error would double-free it. Reject retained callbacks with unresolved services or borrowed captures. A C export must bind all requirements internally or accept explicit C-compatible arguments.

### Compare checked services with explicit arguments

Lower `read` to an ordinary internal function with a borrowed clock argument. Resolve providers in Core IR, pass service arguments in stable declaration-ID order and verify ownership and cleanup in Owned IR. This needs neither a thread-local registry nor a separate handler runtime. Keep hidden service arguments out of the public C ABI.

Build the same clock, collection and SQLite examples with explicit arguments and with `needs`. Compare clean and incremental diagnostics, declarations rechecked, edit-to-run time, code size and the number of forwarding adapters.

| Edit | Expected incremental behaviour |
|---|---|
| Change a provider body without changing its contract | Rebuild the provider. Reuse callers that didn't specialize or inline it. |
| Add a service requirement | Recheck affected calls and update any changed calling conventions. |
| Change a callback from non-escaping to retained | Recheck captures even if machine layouts match. |

Keep `needs` only if it removes enough argument forwarding to justify the extra syntax while keeping provider choice clear. Revisit traits when libraries repeatedly need the same canonical operation. Revisit resumable handlers when ordinary calls and scoped tasks can't express a concrete control-flow requirement cleanly.

## 17. Structured concurrency

Use **`task.all` and `task.try_all` for a fixed group of independent expressions**, whether there are two or ten. Use `task.map` and `task.try_map` for a collection whose size may only be known at runtime. Keep `task.scope`, `task.start` and `task.await` for work with dependencies. The caller chooses what can overlap. Ordinary functions don't need an `async` declaration.

Every group owns its children. It can request cancellation immediately, but **it can return only after every child has stopped using its resources**, including work running in C on another thread.

### Ten independent calls can return ten different types

Suppose a dashboard needs all ten requests to succeed. Each expression below returns a `Result` with its own success type and a common `DashboardError`.

```gleam
let dashboard = task.try_all {
  fetch_profile(id),
  fetch_messages(id),
  fetch_notifications(id),
  fetch_settings(id),
  fetch_permissions(id),
  fetch_orders(id),
  fetch_invoices(id),
  fetch_devices(id),
  fetch_preferences(id),
  fetch_activity(id),
}
```

All ten expressions are eligible to run concurrently. The runtime observes completions as they arrive. The compiler assigns each expression a typed position in the result tuple, so the profile comes first even if it finishes last. A group of two works the same way. There's no need for `pair`, `try_pair` or a separate function for each tuple size.

The proposed block works with Gleam's existing `use` and tuple patterns. For a smaller dashboard:

```gleam
pub fn load_dashboard(id: Int) -> Result(Dashboard, task.Failure(DashboardError)) {
  use #(profile, messages, notifications) <- result.try(
    task.try_all {
      fetch_profile(id),
      fetch_messages(id),
      fetch_notifications(id),
    },
  )

  Ok(Dashboard(profile, messages, notifications))
}
```

Prefer a compiler-recognized block, similar to [Blood's `all`](https://github.com/anomalyco/blood/blob/v0.0.26/docs/guide/concurrency.md). Each comma-separated expression becomes a separate child body. The parent prepares captures in source order without running the calls. Within a child, [ordinary evaluation order](#blocks-make-control-flow-and-effects-explicit) still applies. Don't rely on the order of effects between children.

The alternative `task.all(#(fn() { fetch_profile(id) }, fn() { fetch_messages(id) }))` preserves Gleam syntax. It still needs compiler support to transform an arbitrary tuple of functions into a tuple of their results under section 15's type rules. The block avoids the explicit closures without introducing general variadic generics. Its spelling remains open.

### The caller decides whether partial results are useful

In [section 8's dashboard](#structured-concurrency), the parent awaits the profile first. If messages fail while the profile is blocked, the second `await` may never run. A group can observe that failure immediately. Whether to cancel the profile depends on what the caller wants to display.

| Operation | If messages return `Error(Offline)` while the profile is running |
|---|---|
| `task.all` | Let the profile finish. If it succeeds, return `Ok(#(Ok(profile), Error(Offline)))`. The UI can show the profile and offer to retry messages. |
| `task.try_all` | Stop admitting work, request cancellation of unfinished siblings and wait for cleanup. Return a group failure with `Offline` as the child error. On success, return `Ok(#(profile, messages))`. |

`all` accepts ordinary values, including `Result` values with unrelated error types. `try_all` unwraps exactly one `Result` per child. Require a common error type `e`, using `result.map_error` explicitly where needed. The outer `Result` reports local failures such as a timeout or inability to start work. `all` uses `task.RuntimeFailure` and `try_all` uses `task.Failure(e)`, which can also report a child error of type `e`. For every group, [cancellation from outside the group propagates after the join](#the-scope-reports-runtime-failure-after-joining). The body can't catch it as a local `Error` and keep running.

For a failed group, keep the first failure, deadline or external cancellation the coordinator observes as the primary cause. Record independent secondary failures and cleanup errors in input order. Concurrent failures can have different primary causes across runs. Don't count a sibling stopping on request as a new fault. A failure in mandatory runtime teardown turns an otherwise successful group into a failure.

We held the profile behind a gate in Python 3.13.5 and let messages finish first. In 50 runs per case, [`TaskGroup`](https://docs.python.org/3.13/library/asyncio-task.html#task-groups) cancelled the profile and ran its cleanup before reporting a raised exception. Returning an error tuple left the profile waiting until we opened the gate. Default `gather` reported the exception while the profile was still running. Flint can offer both result policies while always waiting for cleanup.

### Bound the number of calls in flight for collections

```gleam
let users = task.try_map_limit(user_ids, fetch_user, concurrency: 10)
```

For 100,000 IDs, admit at most ten calls at a time. Start another as capacity becomes available. Don't allocate 100,000 tasks and have them wait for a slot. Preserve input order in the returned list.

Use two-argument `task.map` and `task.try_map` for the default, the runtime's configured CPU permit count (at least one). The distinct `map_limit` and `try_map_limit` functions require a labelled `Int`. This avoids overloading and optional arguments. Validate the limit before checking for empty input. Zero or a negative value gives `InvalidConcurrency(value)` as an outer runtime failure even for `[]`. Test both with dynamic limits and no callback invocations. With a valid or default limit, `[]` returns `Ok([])`.

Both `map` forms keep individual results. Both `try_map` forms require a callback returning `Result`, stop admitting inputs on the first observed error and cancel and join outstanding calls. The limit caps work in flight. It doesn't guarantee simultaneous execution.

### Explicit scopes handle dependencies and own every join

If orders need an account ID from the profile, start the profile and notifications together. Await the profile, then start orders while notifications may still be running. The following scheduling example assumes the three fetches return plain values. A fallible fetch would need an explicit decision about its `Result` before starting dependent work.

```gleam
use scope <- task.scope()
let profile = task.start(scope, fn() { fetch_profile(id) })
let notifications = task.start(scope, fn() { fetch_notifications(id) })
let user = task.await(profile)
let orders = task.start(scope, fn() { fetch_orders(user.account_id) })
#(user, task.await(orders), task.await(notifications))
```

Give each scope a fresh identity. Invoke its body at most once and release its captures if cancelled before invocation. Only its owning body can start children in it. A child can open a nested scope. Register each child before publishing it to a worker. Close admission under the same lock when the body exits or cancellation starts.

### The scope reports runtime failure after joining

If the body produces `a`, the whole `task.scope` expression has type `Result(a, task.RuntimeFailure)`. In the example, the tuple is the body value. The caller receives `Ok(tuple)` only after the join. An application `Error` returned normally is still data, just as in `task.all`. Only the `try_` combinators promote a child `Error` to a group failure.

| Event | Effect inside the scope |
|---|---|
| `start` succeeds | Transfer the prepared captures to the child record and return one result handle. |
| Admission fails | The launching frame releases its prepared captures. Publish no child or handle. Stop the body on its [failure path](#cancellation-leaves-an-entered-function-without-a-value) and cancel admitted siblings. |
| `await` succeeds | After the child finishes cleanup, move its initialized result to the caller exactly once. |
| A child fails at runtime, even after discard | Close admission, cancel outstanding work and wake the body. A waiting `await` takes the failure path without reading an empty slot. A running body stops at its next cancellation check. |

The scope owns every join on success and failure. Release queued captures once. A worker that already claimed a job owns its cleanup. Join descendants before releasing protected inputs, providers and scope-owned resources. [OCaml Eio's switches](https://github.com/ocaml-multicore/eio/blob/main/lib_eio/core/eio__core.mli) use this ordering. On abnormal exit, reclaim outstanding result rights and drop only initialized, untaken values, including a body result displaced by a late failure.

After joining, check for cancellation from outside this scope before returning a value or a local `Error`. A parent task, an enclosing scope or an enclosing timeout can cancel the body. Propagate that request through cleanup to the boundary that issued it, even if a local failure arrived first. Keep the first cause for diagnostics separately from the decision to resume ordinary code.

`task.with_timeout` uses the earlier monotonic deadline. Keep the identity of the boundary that set it. On a tie, inherit the outer deadline and its owner. Only that boundary may report its own timeout after cleanup, and an outstanding outer cancellation still propagates. Expiry can't guarantee a return time.

Test an inner scope waiting on a child. Fail an outer sibling in one run and expire an outer timeout in another. Also let the inner timeout fire first and the outer one expire during cleanup. All three runs must drain the inner scope and skip a fallback write immediately after it. As a control, let only the inner timeout expire. Its caller can handle that local `Error` and perform the write.

### Each normal path must await or discard

The right to take a result is separate from the duty to join. Reject escaping handles, double consumption and unused rights on normal returns, including returns of `Error`. `task.discard` consumes the right without detaching or cancelling the child. The scope drops a discarded result exactly once at the join if the child produced one. A runtime failure still reaches the scope.

Suppose `profile` returns a `Result` and `notifications` returns a plain value. Writing `use user <- result.try(task.await(profile))` followed by `task.await(notifications)` would capture the second handle in a callback that never runs on `Error`. Even an at-most-once guarantee permits zero calls. Require the explicit branches instead:

```gleam
case task.await(profile) {
  Ok(user) -> Ok(#(user, task.await(notifications)))
  Error(reason) -> {
    task.discard(notifications)
    Error(reason)
  }
}
```

Later, `task.race` could select the first completion and `task.race_ok` the first success. Cancel and join the losers in either case. Cancellation can't undo a write that already happened.

### A borrow must outlive the join and be safe on the worker

With [Rust 1.85.1 scoped threads](https://doc.rust-lang.org/std/thread/fn.scope.html), a worker borrowed `[3, 5, 11]`, returned 19 and the parent then appended 7. The compiler rejected mutation during the borrow, a handle returned from the scope, a borrow of a shorter-lived local and a non-atomic `Rc` crossing the worker boundary in either direction.

Reject borrowing a local that dies when the scope body returns: the join can finish later. Move the value into the child, retain a shareable owner or put the owner outside the scope. A child result must be independent of the child's loans. Keep [each loan](#insert-ownership-backwards-and-verify-it-forwards) live through cleanup, even after `discard` or early failure notification.

Apply [section 15's capture checks](#a-capture-set-records-what-the-result-still-needs) transitively through generic values, closures, `needs` providers and returned values. Check three separate permissions. Atomic reference counts protect lifetime only.

| Permission | What it allows |
|---|---|
| Transfer | Move ownership, including cleanup, to another worker. A thread-affine statement stays on its owner even inside a clock adapter. |
| Shared access | Overlap uses only when the type permits them. For example, `task.map` can share an immutable table but can't share a captured, exclusively usable C context. |
| Exclusive loan | Lend a movable context to one child while excluding **all** other uses through any alias, including while that child is suspended. Restore access after the join. |

Require reviewed bindings to grant foreign permissions explicitly. Reject overlapping uses of an exclusive resource even on one thread. With SQLite 3.46.1 and `FULLMUTEX`, we stepped `SELECT 11 UNION ALL SELECT 29` and read 11. After reset, inserting a second `step` between the first `step` and the column read yielded 29. Serializing individual calls didn't protect the pair. This probe simulated the interleaving without a scheduler.

### Cancelling a wait doesn't stop a foreign call

We cancelled a Python task awaiting a blocked executor job. In all 50 runs the group exited before the worker finished. Protecting the underlying future and explicitly waiting for it on cancellation reversed the order in all 50 controls. This tested one cancellation request. Give the Flint scope its own job record so repeated cancellation can't abandon the join.

A C probe held a recursive SQLite 3.46.1 query inside a callback using two thread barriers. We ran each case 50 times with address and undefined behaviour sanitizers.

| Request | `sqlite3_step` | `sqlite3_finalize` |
|---|---|---|
| None | Row, sum 50,005,000 | OK |
| Interrupt before starting | Same row | OK |
| Interrupt inside the callback | `SQLITE_INTERRUPT` after the callback returned | `SQLITE_INTERRUPT` |
| Set a flag read by a progress callback | `SQLITE_INTERRUPT` after the callback returned | `SQLITE_INTERRUPT` |

All 200 runs left no live statement and the connection handled another query. Keep a persistent cancellation flag. Check it before starting and use a [progress callback](https://www.sqlite.org/c3ref/progress_handler.html) when the wrapper owns that slot. [SQLite's interrupt](https://www.sqlite.org/c3ref/interrupt.html) targets the connection. Isolate cancellable operations, keep the connection live until every interrupt call returns and remove the hook before reuse. [Finalize once](#cleanup-can-fail-after-consuming-a-handle) even when finalization reports the same error. If a library offers no safe interrupt, wait for it. Work that must be forcibly terminated needs a separate process.

### A bounded pool must make progress while parents wait

Start with ordinary native functions and a bounded worker pool. A worker waiting for a child should help run ready work from that subtree rather than occupy the last slot doing nothing. Bound blocking foreign work separately. Don't hold a lock needed by a child across a join.

In a [one-worker Python executor](https://docs.python.org/3.13/library/concurrent.futures.html#threadpoolexecutor), the nested job stayed queued until its parent timed out and freed the worker. Blood 0.0.26 completed a nested join with each scope limited to one concurrent job. That limit doesn't establish the pool's thread count. In ten deterministic VM cases, the immediate branch beat a delayed branch and both cleanup markers were present after `race`. Blood's native deterministic provider runs inline. Use the VM for scheduling tests and a real pool for parallel tests.

We enumerated the possible orderings of one waiter, cancellation and completion in a sequentially consistent model. Each producer sets its flag, then notifies. The waiter checks the flags, registers and parks. Combining steps changes the number of possible orderings. These counts are counterexamples, not probabilities.

| Wait protocol | Orderings | Missed wakes | Double wakes |
|---|---:|---:|---:|
| Check and register separately | 210 | 6 | 0 |
| Register atomically but forget notifications before parking | 90 | 6 | 0 |
| Remember notifications but let both producers wake the waiter | 90 | 0 | 30 |
| Register atomically, remember the wake and allow one winner | 90 | 0 | 0 |

Check readiness and register under one lock. Let exactly one producer mark the wait record ready. Recheck before sleeping and keep the record alive until both notification sources have released it. Waking lets the parent check progress. Only completed cleanup discharges the join. The model doesn't cover native memory ordering, reclamation or fairness.

### Verify the lifetime rule before optimizing scheduling

Lower task groups to child closures, typed result slots and runtime calls in Core IR. Route normal returns, errors and cancellation through cleanup blocks in Owned IR. Verify that each join precedes the releases it protects. Publish capture, retention and transfer contracts so incremental checks revisit affected callers when those rules change.

**Acceptance test for both backends:** use a suspending `with_statement_proxy` wrapper that sends SQLite work and finalization to a dedicated owner thread. The parent keeps the proxy. Inside the wrapper, open a scope and start a child borrowing an outer buffer. Use a scheduler-aware barrier so the parent can park until a worker has claimed the first child, registered its cleanup and parked it. Only then refuse the second launch. Cancellation must wake the first child and its cleanup must read the original buffer. In a separate run, cancel an `Int` helper three calls below the provider. Require one join per admitted child before the single finalization and no read of an empty slot.

On either branch before the join, reject a physical overwrite of the borrowed storage. An immutable update may [allocate a replacement](#verify-reuse-before-overwriting-storage) while keeping the original live. Allow reuse after the join if the owner is exclusive.

**First prototype:** test two and ten mixed result types, reversed completion order, a failed last child with a blocked first child, bounded mapping and cancellation before launch, during registration, inside C and during cleanup. Run with one worker and a saturated pool. Measure time from request to stop separately from time spent joining and releasing resources. Record peak queued jobs, retained bytes and edit-to-run cost before considering fibres or compiler-generated suspension.

## 18. Runtime and scheduler

Start with native stacks, a bounded CPU worker pool, separate capacity for blocking calls and an event loop for sockets and timers. **A child keeps its resources until cleanup finishes. A worker gives up its right to execute Flint code before it sleeps.** These rules let a sibling run without invalidating a pointer that C still holds.

Consider [the ten dashboard calls](#ten-independent-calls-can-return-ten-different-types). The profile request blocks in C, eight calls succeed and the activity request fails. `task.try_all` must notice the failure while the profile is still running. It can request cancellation immediately, but it can't return until the profile has stopped using its inputs.

The experiments below used small C programs on Linux x86-64. They tested individual scheduling decisions, not a complete runtime.

### Ten calls need four different limits

| Resource | What uses it | When it becomes available again |
|---|---|---|
| Group slot | One invocation, including waits inside it | The child finishes cleanup. A map can then admit another input. |
| CPU permit | One thread executing scheduled Flint code | The thread parks, enters a declared blocking region or finishes. |
| Native thread and stack | A running call chain, including a synchronous wait | The call chain returns to the worker loop. Lending a permit doesn't free the stack. |
| External capacity | A blocking job, connection, buffer or I/O registration | The operation and its outstanding callbacks stop using that resource. |

Set the number of CPU permits from the host's effective CPU allowance. Let an embedding application override it. Count the calling thread if it participates. Cap runtime threads and blocking jobs separately, and bound retained bytes as well as queue length. A database pool with four connections can limit progress even when `task.map` allows ten calls in flight.

[Go's scheduler](https://github.com/golang/go/blob/master/src/runtime/HACKING.md#gs-ms-ps) separates goroutines, OS threads and the right to execute Go. [Blood's task service](https://github.com/anomalyco/blood/blob/v0.0.26/std/tasks.blood#L519-L562) distinguishes execution width from the number of threads that can hold live jobs. Flint can use both distinctions without moving stacks.

### A join should run the work it needs

Start with a mutex, a ready queue and a condition variable. Give each child a stable record that its parent can unlink directly. Register the child, its captures and its result slot under the same lock that closes admission. A worker claims the record once and releases the lock before running user code. Never call a destructor or interrupt hook under the scheduler lock.

1. For `task.await`, claim the requested child if it's ready and can run here. For a group, take an eligible child in that group. If another worker took the child, look for ready descendants before sleeping.
2. If none can run here, register the wait, return the CPU permit and recheck the condition under the lock. [Remember a wake that arrives before sleep](#a-bounded-pool-must-make-progress-while-parents-wait). Wake for eligible work, completion or cancellation. A cancelled parent still joins its children.
3. Give returning threads a fair turn to reacquire a permit before resuming Flint. Take ordinary jobs in arrival order in the outer worker loop. Avoid recursively entering an unrelated parent just because it's first in the queue.

With one and two CPU workers, we forced every parent to wait passively with one leaf per worker still queued. Allowing parents to claim their leaves broke the stall. A second test queued independent parents on one worker. Each parent spawned one leaf and joined it. All 20 runs checked the returned values.

| Parents queued | Deepest nesting when helping the oldest job | When helping the requested child |
|---:|---:|---:|
| 8 | 9 | 2 |
| 64 | 65 | 2 |
| 512 | 513 | 2 |
| 4,096 | 4,097 | 2 |

At 4,096 parents, the distance between the outermost and deepest worker frames was 655,360 bytes versus 160 bytes with GCC 14.2, `-O2` and frame pointers. This measures the span between two frames, not total stack use. Genuine recursive task trees still consume stack. Guard native stacks and stop expanding recursive work before exhausting them. A depth limit alone can't make a queued dependency run.

[Rayon's join](https://github.com/rayon-rs/rayon/blob/main/rayon-core/src/join/mod.rs) runs one branch locally and lets other workers steal the second. Try per-worker queues if measurements show contention on the shared lock. Keep a global queue for external submissions and check it periodically for older work. Stealing can't help when all workers are blocked in C.

### Moving a blocking read can still strand the caller

We held pipe reads behind a gate, then submitted an independent CPU job with one and two CPU workers. The coordinator ran outside the CPU pool. Both pool sizes gave the same results.

| Where the read ran | What the CPU worker did | Independent job |
|---|---|---|
| On the CPU worker | Blocked in `read` | Stayed queued throughout the 10 ms control interval. |
| On a blocking thread | Submitted the read and waited passively for it | Stayed queued throughout the same interval. |
| On a blocking thread that received the whole child directly | Remained available | Finished before the test opened the gate. |

If the parent itself runs on a CPU worker, it must still give up its permit before sleeping. We forced a child to return from C and need the only permit for cleanup. When the waiting parent held that permit, the test detected the cycle and had to release it in all 500 controls. When the parent lent the permit before sleeping, all 500 runs finished unaided. Address, undefined behaviour and thread sanitizer runs reproduced the result.

In a separate ten-child test, the first child lent its permit around a pipe read. A second thread ran the nine siblings, simulated refusal of an extra blocking request and signalled the pipe when the last child failed. In all 500 groups, each child recorded one cleanup. The pipe provided an explicit wake mechanism. [Some C libraries provide none](#cancelling-a-wait-doesnt-stop-a-foreign-call).

Choose the execution rule in the binding. A C signature alone doesn't tell us whether a call blocks, calls back or needs a particular thread.

| Call | Proposed execution rule |
|---|---|
| Bounded computation | Call directly and keep the CPU permit. Count CPU-intensive C as CPU work too. |
| Known blocking operation at a child boundary | Submit an owned job directly to a bounded blocking queue. Keep substantial Flint computation on the CPU side. |
| Blocking call on a native thread that doesn't host fibres | Reserve blocking capacity and a replacement thread if needed. Lend the permit, call C and reacquire a permit on that thread before resuming Flint. |
| Blocking operation requested by a fibre | Use a suspending wrapper. Send the operation and its transferable inputs to a blocking thread. Park the fibre and return control to its worker loop. Keep any loans until the job and its callbacks finish. |
| Thread-affine library that can block | Reserve a dedicated owner thread before opening the resource. Send it requests. Open, use and close the resource there, including on cancellation. Never move a live statement. |
| Unknown behaviour | Require a reviewed wrapper for scheduled use. |

**A fibre worker must never block in C or wait passively for a child or an offloaded job.** Never hold a runtime lock across a suspension or wait on one that needs a parked fibre to release it. These rules cover native helpers and finalizers on that worker. If the inputs can't cross threads, place the whole operation on its owner from the start or refuse it before entering C. Use the [wait handoff](#a-wake-must-wait-for-the-original-worker-to-let-go) for completion and make a runnable pinned fibre wake its own worker.

Test with one worker. Park the writer on a controlled timer, then have another fibre request a blocking pipe read. Fire the timer once the blocking thread has started the read. Lending a permit to a replacement thread can't run the pinned writer. The original worker must resume it. Give the writer a nonblocking descriptor and have it write one byte to the empty pipe without using the blocking pool. Both children must finish.

Repeat with the pool full of jobs waiting for the writer to signal a separate gate. This time fire the timer when the reader requests capacity, without waiting for C entry. Keep the writer outside the reader's cancellation group and the read end open. The writer must still run and open the gate even if the runtime refuses the read.

If the producer can wait safely, defer admission until capacity becomes available. Otherwise refuse the operation **before entering C**. A wrapper that explicitly reports capacity errors may return one. A rejected child launch follows the [scope's admission rule](#the-scope-reports-runtime-failure-after-joining). Reserve room for completion and mandatory cleanup at admission so neither needs a fresh slot in a full queue.

An already running task can also request an infallible binding. If the runtime refuses the request before accepting its inputs, the immediate caller releases the prepared arguments once and [fails after entry](#only-the-immediate-caller-owns-a-refused-argument). If a job already accepted the inputs, that job owns their cleanup even if C never runs. Test refusal two helpers deep with a binding returning `Int`: require no C entry, one release, no read of the result and propagation to the task boundary. There's no new launch to reject.

A thread without a CPU permit may run a small native adapter, such as a cancellation flag check. It must obtain [permission to enter Flint](#a-c-callback-enters-the-runtime-that-registered-it) before running a Flint callback. Never wait for a permit inside a foreign library.

### A C callback enters the runtime that registered it

Keep the direct scalar ABI in section 3 for leaf exports that need no runtime and have no recoverable failure path. For managed exports, generate a checked entry point with an explicit, host-owned runtime handle, a status return and an output pointer. Write the output only on success. A refused entry returns `Busy`, `Closing` or `WrongRuntime` without consuming arguments. Distinguish a failure after entry in the status. Never invent a scalar or unwind through C.

1. Bind each [owned callback context](#a-retained-c-callback-needs-an-owner-even-on-failure) to a live runtime and its permitted thread or thread class. Require the foreign owner to protect the runtime, context and adapter code from before dispatch until the adapter returns, including refusals. Under the runtime lock, check admission and acquire an in-flight reference before releasing the lock. Never run foreign code under that lock.
2. Attach an unattached foreign thread for the duration of entry. Reject nested entry into a different runtime or on the wrong owner thread. Borrow an active permit from the same runtime on this thread, or try to acquire one immediately. Restore the previous attachment and release only newly acquired permits on exit. Entry never turns the thread into a fibre worker.
3. During a blocking `sqlite3_step`, the owner has lent its CPU permit. A retained `hour()` callback uses its registered context on that owner thread. If the permit is unavailable or admission has closed, the native adapter reports `SQLITE_ABORT` through `sqlite3_result_error_code` without invoking Flint. Otherwise run the checked `@no_suspend` callback, return the result and relinquish the permit before returning to SQLite. Reject bindings without a safe refusal path.
4. Close admission, request cancellation and stop new foreign dispatches. Unregister on the owner and wait for the foreign library to guarantee that all adapter invocations have returned, including those still approaching the runtime lock. For SQLite, serialize removal after `step` returns on the owner. Wait for admitted calls and the foreign destructor too. A destructor releases only the registration reference, without fresh user admission. Reserve cleanup at registration. Reject bindings that can't guarantee this lifetime. A callback requesting shutdown must hand it off rather than wait for itself.

Pause an adapter before it takes the runtime lock and begin shutdown. The admitted count can be zero. Keep the context and code live until the adapter resumes, observes `Closing` and returns to C. Only then may shutdown reclaim them.

In 50 SQLite 3.46.1 trials, two threads stepped separate connections concurrently. Each `hour()` returned its own value (9 or 17) and each destructor ran once on its owner. This tested C context routing only. For Flint, repeat with two runtimes, swapped nested entry, a saturated permit pool and shutdown racing entry. An admitted callback must finish before destruction. A refused one must leave the host's output untouched or report the library's defined error.

### I/O readiness doesn't resume a native stack

Start the event loop on demand. On Linux, use nonblocking descriptors, [level-triggered `epoll` with `EPOLLONESHOT`](https://man7.org/linux/man-pages/man7/epoll.7.html), a heap of monotonic deadlines and a wake descriptor for submissions and shutdown. Wake the poller when a new deadline precedes the one it's waiting for. Keep application code and heavy cleanup off the polling thread.

Try the operation first. On `EAGAIN`, register the wait and arm interest, accounting for cancellation during registration. A notification lets the operation retry. It can still return `EAGAIN`. Preserve partial reads and writes, rearm if necessary and serialize competing readers of one stream.

The poller serviced a third pipe while two reader threads were occupied. Among 1,024 nonblocking pipes it found the ready last pipe. After we read one byte, the second unread byte triggered another notification only after we rearmed the registration.

An event **already copied into a batch** can outlive its registration. We deleted the registration, closed the descriptor and forced the OS to reuse its number before processing the event. A descriptor-only lookup matched the wrong operation in all 1,000 trials. Checking a generation rejected every stale event and accepted all 1,000 fresh notifications. We forced this ordering to test correctness, not to estimate its frequency.

Put a slot and generation in the event token. Validate both and acquire a live reference under one lock before touching the operation. Invalidate the generation on retirement, prevent reuse on counter wraparound and keep buffers alive until all users release them. A generation check alone can't protect a dangling pointer.

**One registration covers both directions of a socket.** Allow one waiting reader and one waiting writer, each with its own [wait generation](#a-wake-must-wait-for-the-original-worker-to-let-go). Under the registration lock, match the current arm token, claim the ready directions and rearm the union of remaining interests with a fresh token. Do this after every delivery, cancellation or replacement. Use [`EPOLL_CTL_MOD`](https://man7.org/linux/man-pages/man2/epoll_ctl.2.html) for a live registration and remove it when empty. An old batch must match neither a new arm nor a replacement waiter. On rearm failure, retire the registration and fail the remaining waits. Wake both sides on error or hangup to retry and drain buffered data. A peer write shutdown alone signals the reader.

In 50 Linux socket-pair trials, we filled the send buffer, saved a read event, consumed its byte and replaced the reader. After the peer drained the buffer, rearming only the reader produced no write event in any control. Rearming both delivered all 50 write events. Test cancellation at that same point: ignore the saved event, resume the writer once and wake the new reader only for fresh data.

How the runtime resumes work depends on where the unfinished computation lives:

- An explicit runtime operation stores progress, owned buffers and a destination slot in a record. It can finish a child or enqueue its next step without keeping a thread per wait.
- An ordinary `fetch_profile` that reads, parses and reads again has live native frames. It must keep its thread and lend its permit unless the runtime or compiler can suspend that call chain.

For many concurrent connections, compare compiler-generated one-shot state machines with stackful fibres. State machines store only live values but complicate indirect calls, cleanup and incremental interfaces. Fibres preserve nested calls but need stacks, debugger and sanitizer support and rules for C frames. [OCaml Domainslib](https://github.com/ocaml-multicore/domainslib/blob/master/lib/task.ml#L53-L75) can register a captured continuation on a pending promise. Flint's proposed direct native ABI has no equivalent. Never suspend or unwind through arbitrary C frames.

### A failure can stop new work before cleanup finishes

Track two milestones per child: **outcome observed** and **resources released**. The first lets `task.try_all` cancel siblings promptly. Only the second removes a child from the join count. A failure in mandatory runtime teardown can turn success into failure. A wrapper that returns `Error` normally, even after `finish`, produces ordinary data in `task.all` and `task.scope`.

Keep application errors in their declared type. For `try_` groups, `task.TryTaskFailure(e)` distinguishes `TryChildFailed(e, reports)` from `TryRuntimeFailed(TaskFailure(primary, reports))`. A native binding copies the resource, operation, error domain and code into an owned report. The group orders reports by zero-based child index, then by occurrence within each child. The scope body uses index −1. If teardown alone fails, return `TaskFailure(None, reports)`. The first report explains the failure and appears only once.

Join both branches before returning a race winner. Mandatory cleanup failure in either branch overrides a win or a local `TimedOut`. If both `race_ok` branches return application errors, `AllBranchesFailed` keeps both in branch order alongside the reports. When an outer group cancels a nested group, the inner join forwards its reports under the enclosing child's index before leaving abnormally.

Deduplicate by cause, never by numeric code. A wrapper can attribute a repeated `finalize` status to the same failed `step` on that statement and evaluation. Record that cause once. In a `try_all` test, let the body fail with code 1, have finalization repeat it and make a cancelled sibling's independent close fail with code 1 in another domain. Expect the typed body error and one teardown report. A separate wrapper returning `Error(1)` from `finish` alone stays data in `task.all`.

For the dashboard, allocate ten typed slots in source order. On the first observed failure, deadline or external cancellation, record the primary cause under the group lock, close admission and mark descendants. Keep incoming cancellation requests with their issuing scope even after admission closes. Check them under the same lock before committing the group result. Remove unclaimed jobs under the lock, then drop their captures outside it. The worker that claimed a job owns its cleanup. Report independent secondary errors in input order and drop untaken results once.

Use the earlier of the local and inherited monotonic deadlines. Check cancellation at task entry, waits and bounded intervals in long Flint loops. Repeated requests can't skip a join. Defer cancellation during mandatory teardown. Keep an interrupt hook's target alive until the hook returns. If C can't be interrupted, wait for it. A hard termination deadline requires a separate process.

Publish the final status and result initialization flag under the mutex after cleanup. Only success makes the slot available to `await`. On failure, drop a staged value if initialized and leave the slot empty. Keep borrowed inputs, providers and shared reference counts valid across worker handoffs. Restore the parent's cancellation context after helping a child. Pass `needs` providers explicitly so reusing a thread never changes service resolution.

### Batch CPU work without admitting a batch of requests

We checked 100,000 integer results against serial execution on two logical CPUs. Two persistent workers either split the input in half or claimed ranges from a shared atomic cursor. Each cell gives the median time in milliseconds over 63 trials. We ran three sets of 21 timed trials per policy, rotating the order after three warmups.

| Policy | Cheap | Uniform | Expensive first eighth |
|---|---:|---:|---:|
| Serial | 0.353 | 7.318 | 8.126 |
| Fixed halves | 0.270 | 4.769 | 8.054 |
| Claim 1 item | 9.813 | 11.710 | 15.861 |
| Claim 16 | 0.585 | 4.387 | 4.909 |
| Claim 128 | 0.342 | 4.004 | 4.670 |
| Claim 1,024 | 0.272 | 3.739 | 4.240 |

The cheap and uniform cases used four and 64 rounds per item. The uneven case used 484 rounds for the first eighth and four elsewhere. Fixed halves left most of the expensive work on one worker. Claiming individual items cost more than serial execution here. The cheap one-item medians ranged from 1.422 to 12.748 ms across runs. These results don't establish a universal chunk size.

Use a bounded number of runners for [`task.map` and `task.try_map`](#bound-the-number-of-calls-in-flight-for-collections). For CPU work, let each reserve a range and shrink claims near the tail. Check admission and cancellation before each invocation. Reserving an index doesn't authorize starting it after cancellation. Traverse linked lists once to produce indexed chunks. The result still needs space proportional to the output.

For I/O, admit one new call as another finishes. Claiming 1,024 indices for a CPU loop must never translate into starting 1,024 requests with `concurrency: 10`.

### A serial program should start no scheduler threads

Precompile a small runtime per target for allocation, reference counting and failure reporting. Link task scheduling, blocking workers and platform I/O separately and initialize each on first use. Let a C host own a runtime instance and configure its limits. At shutdown, close admission, cancel and drain scopes, retire callbacks and join runtime threads. Don't unload code while C can still call it.

Have [both native backends](#both-backends-consume-the-same-checked-program) emit the same internal child entry points, capture destructors and typed slot operations. Record placement and transfer contracts in Core IR. Verify in Owned IR that every exit joins before releasing protected values. Hide queue layouts behind a versioned runtime ABI. Changing queue policy should require only relinking. Changing callback retention or thread affinity must [recheck affected callers](#export-checked-contracts-and-keep-the-solver-local). Keep hidden scheduler arguments out of the public C ABI.

**Next prototype:** run the ten-call dashboard under a deterministic executor and a real pool with one and two permits. Force cancellation during registration, job claim, callback entry and cleanup. Exhaust each capacity independently. Compare a serial CLI, nested CPU work, SQLite and many idle sockets. Record cold start, binary size, edit-to-run time, peak threads, stack memory, queue delay and the intervals from cancellation to observation and from observation to final release. Use measured stack costs and admission failures to decide whether Flint needs fibres or compiler-generated suspension.

## 19. Fibres and continuations

**Prototype stackful fibres for nested Flint calls that can suspend. Give the scheduler one single-use continuation per wait.** Keep CPU-only children on the worker stack. When a timer or I/O operation is the whole job, use an operation record. Ordinary Flint code shouldn't need `async` declarations or access to continuation handles.

### A continuation describes what remains. A fibre stores it

Suppose the profile request in [the ten-call dashboard](#ten-independent-calls-can-return-ten-different-types) calls this helper. The group owns the socket and both reads return a `Result`.

```gleam
fn read_profile(socket) {
  use header <- result.try(read_header(socket))
  let size = content_length(header)
  use body <- result.try(read_exactly(socket, size))
  decode_profile(header, body)
}
```

If the second read stalls halfway through the body, [the event loop](#io-readiness-doesnt-resume-a-native-stack) can tell us when to retry. To finish the call, we still need the header, the partially filled buffer, the socket borrow, the error path and any pending cleanup. The continuation covers that work up to a boundary called the **delimiter**. Here the delimiter is the child entry point. The scheduler and the other nine calls stay outside it.

| Representation | What survives a wait | Main cost |
|---|---|---|
| Native thread | The call chain on its OS stack | Lending a CPU permit still leaves the thread occupied. |
| Stackful fibre | A private stack and the registers needed to return to it | The thread can run another task, but each fibre needs stack space and each target needs switching code. |
| Generated stackless frames | A resume position, live values and cleanup state for each suspending call | The compiler must transform the path from the wait to a resumable boundary, including indirect calls. |
| Explicit operation record | Progress and ownership for a known operation | The record can't restore an arbitrary caller. |

[OCaml implements continuations with fibres](https://ocaml.org/manual/5.3/effects.html). A handler delimits a chain of stack segments. Capturing detaches the chain and resuming links it back without copying every frame. [Growing a segment](https://github.com/ocaml/ocaml/blob/5.3/runtime/fiber.c#L507-L575) can still require copying it. Flint can use one-shot continuations internally without exposing general effect handlers.

Each suspension creates a fresh right to resume. A task can wait a thousand times, but replaying any one continuation could consume a buffer or finalize a SQLite statement twice. Abandoning it could skip cleanup. The scheduler must prevent a second resume and keep an owner responsible for completing or cancelling every suspended computation.

### Generated frames used less memory for shallow waits

We parked 8,192 tasks on one Linux x86-64 thread. Each recursive level kept a value needed on success and a cleanup guard needed on both paths. The leaf accepted 128 synthetic events and suspended again after each one. At the final wake, every third task took the cancellation path. We checked results, suspension counts, inner-to-outer cleanup exactly once and matching coroutine allocations and frees.

The table shows the increase in resident anonymous memory at the first wait, in MiB. We measured `Anonymous` in `/proc/self/smaps_rollup`, including task records and allocator overhead. Each C++20 configuration used `-O2`, one warmup and nine measured runs in fresh processes pinned to one CPU. We shuffled the order and report medians.

| Live calls per task | GCC 14.2 frames | GCC 14.2 fibres | Clang 19.1 frames | Clang 19.1 fibres |
|---|---:|---:|---:|---:|
| 1 | 1.32 | 32.44 | 1.07 | 32.44 |
| 16 | 14.44 | 32.44 | 10.44 | 32.44 |
| 128 | 112.44 | 96.44 | 80.44 | 64.44 |
| 1 after using a 16 KiB temporary | 1.33 | 160.44 | 1.08 | 160.44 |

Each [Boost.Context 1.83 fibre](https://github.com/boostorg/context/blob/boost-1.83.0/src/asm/jump_x86_64_sysv_elf_gas.S) had a fixed 64 KiB stack and a 4 KiB guard page. Together these reserved 544 MiB of virtual address space. Untouched pages didn't count towards resident memory. The measurement excludes page tables and kernel bookkeeping.

The coroutine version allocated one frame per non-inlined recursive call. GCC requested 104 bytes per frame and Clang 72. At depth 128 that meant 1,048,576 allocations. **Fibres used less resident memory at that depth under both compilers.** Inlining, pooling frames or keeping different values live could change the result. Don't use 128 as a switching threshold.

In the last row, a helper touched four pages of a local buffer and returned before the first wait. We verified the page offsets in both compilers' machine code. The fibre stacks retained an extra 128 MiB across the group. On these downward-growing stacks, discarding whole unused pages below the saved context with [`MADV_DONTNEED`](https://man7.org/linux/man-pages/man2/madvise.2.html) brought usage back to 32.44 MiB without changing the reservation. Reusing those pages would fault them back in. Try reclamation on long idle waits before considering it on every yield.

In a separate native OCaml 5.3 probe, we captured 8,192 continuations, forced a major collection and consumed them in reverse order. At depths 1, 16 and 128, median increases across nine processes per depth were 7.50, 26.13 and 118.35 MiB. In each run, 5,461 returned normally and 2,731 received `discontinue` with cancellation. Every level released once in reverse order. The code, allocator and garbage collector differ from the C++ experiment, so these figures describe a separate segmented-stack implementation.

### Resuming a leaf and completing a chain have different costs

The driver resumed the leaf directly without polling its callers. One round trip supplied a value, updated a sum and returned to the driver at the next wait. For each GCC 14.2 run, we divided creation and cleanup time by 8,192 tasks and round-trip time by 1,048,576 events. The table reports the median of those averages across nine runs. Cleanup includes unwinding and freeing coroutine frames but excludes unmapping the shared stack arena.

| Live calls | Storage | Create to first wait | Resume and wait again | Final wake and cleanup |
|---:|---|---:|---:|---:|
| 1 | Generated frames | 95 ns | 5.3 ns | 13 ns |
| 1 | Fibre | 5,281 ns | 31.0 ns | 74 ns |
| 16 | Generated frames | 1,018 ns | 11.9 ns | 587 ns |
| 16 | Fibre | 5,277 ns | 33.2 ns | 526 ns |
| 128 | Generated frames | 7,908 ns | 13.4 ns | 3,301 ns |
| 128 | Fibre | 8,807 ns | 31.0 ns | 2,080 ns |

Repeatedly resuming a single shallow task took 4.5 ns per round trip for generated frames and 9.4 ns for a fibre with GCC. That understates the cost of rotating among stacks. With 8,192 shallow tasks, Clang measured 4.2 ns and 30.5 ns respectively. Fibre startup included setting up fresh guarded stacks rather than reusing a pool. These tests exclude sockets, scheduler contention, cross-thread wakes and application payloads. They don't predict request latency or build speed.

### A wake must wait for the original worker to let go

Suppose worker A registers a socket, readiness fires and worker B immediately resumes the task. A may still be saving registers onto the stack B is restoring. [Allowing only one wake](#a-bounded-pool-must-make-progress-while-parents-wait) doesn't prevent this overlap. Use the same handoff for fibres and generated frames:

1. Try the operation while A owns execution. If it succeeds, return directly without allocating a wait record.
2. Under the wait lock, assign a fresh generation and register interest. Check for prior cancellation. A notifier can record a pending wake but can't yet publish runnable work.
3. Switch to the scheduler stack or return `Pending` from the generated step. Only then commit the handoff under the lock. Queue a pending wake once or mark the task parked. Return the CPU permit if the worker sleeps or hands it off.
4. For a parked task, the first valid notifier queues one ticket. Validate the task and wait generation while holding a live reference. A late event from the header read mustn't wake the body read. Record cancellation independently even if readiness won.
5. One eligible worker claims the ticket and a CPU permit, restores task context and checks cancellation. Retry the operation or enter cleanup. A retry that would block starts a new wait generation.

We enumerated all 24 orders of four atomic actions after registration: readiness, cancellation, handoff completion and a second worker checking the queue. A final drain consumed remaining tickets. The model assumes sequential consistency. One ordering can exhibit more than one fault.

| Policy | Orders with early execution | Orders with no wake | Orders with two tickets |
|---|---:|---:|---:|
| Queue both signals | 6 | 0 | 24 |
| Queue the first signal immediately | 6 | 0 | 0 |
| Ignore signals before handoff, then take the first | 0 | 8 | 0 |
| Remember the first signal and publish only after handoff | 0 | 0 | 0 |

These counts identify counterexamples. They don't estimate probabilities or prove the native implementation correct. Stress-test memory ordering, reclamation, deregistration and delayed callbacks before replacing the lock.

### Cancellation can itself require another wait

Resume a cancelled task on its checked cleanup path. Stop admission, signal children, retire I/O registrations and join outstanding users before releasing borrowed storage. Draining a nested group can itself suspend. Give that wait a fresh ticket, defer repeated cancellation during mandatory cleanup and preserve independent cleanup errors.

A generated `destroy` entry point can't discharge a foreign job that still uses the frame. In [the OCaml cleanup probe](#a-clock-doesnt-need-to-suspend-its-caller), abandoning a continuation ran zero cleanups. Resuming or discontinuing it ran one. Reference counting alone can't decide when external work has finished.

Keep the task's cancellation context and providers with it. Initially resume each fibre on its original worker. Other workers may take unstarted transferable jobs. Migration requires the [entire suspended state to be safe on another worker](#a-borrow-must-outlive-the-join-and-be-safe-on-the-worker), including providers, cleanup hooks, thread-local assumptions and live C handles. Keeping an address stable and keeping execution on one thread solve different problems. Neither guarantees exclusive access.

### A C callback is a suspension boundary

We called native OCaml through a C stub using `caml_callback_exn`. In 500 runs per path, an outer handler caught the effect on a direct call and after C returned. Performing the effect inside the callback with only the outer handler produced `Effect.Unhandled` in all 500 attempts. A handler inside the callback succeeded while C was active. Each path ran cleanup once. [OCaml clears the stack parent at callback entry](https://github.com/ocaml/ocaml/blob/5.3/runtime/callback.c#L46-L74).

Treat ordinary C exports and callback bodies as implicitly `@no_suspend`. If a callback reaches a socket wait through a helper, show the call path in the diagnostic. Defer structured cancellation while C is active. A reviewed callback may report interruption through the library's own status code. Resume Flint's failure path only after C returns. An asynchronous C library can retain an owned context and post a completion to the runtime. Even a callback that fires synchronously during registration must obey the handoff rule.

A blocking C call still occupies its OS thread. Keep [section 18's blocking pool and permit rules](#moving-a-blocking-read-can-still-strand-the-caller). Run foreign code of unknown stack depth on a suitable native stack. Review wrappers for short direct calls. Never capture, move or unwind through arbitrary C frames. [Go's C bridge](https://github.com/golang/go/blob/master/src/runtime/cgocall.go) illustrates the coordination needed to switch stacks and re-enter the scheduler.

### Choose the stack before entering the child

A fibre lets `read_profile` call ordinary helpers without turning each caller into a state machine. On a worker that hosts fibres, choose the fibre before entering a child that might suspend, even when its first read usually succeeds. By the time the second read stalls, the caller's frames already exist. A synchronous host can explicitly drive a task boundary and wait for its result. Don't run a nested event loop inside an arbitrary C callback.

Fibres move work from the compiler to the runtime. Each target needs stack switching, overflow checks, stack traces and [sanitizer hooks](https://github.com/llvm/llvm-project/blob/release/19.x/compiler-rt/include/sanitizer/common_interface_defs.h#L400-L440). A large frame can skip a guard page, so probe the stack or check capacity explicitly. Avoid copying stacks initially. [Go's stack growth code](https://github.com/golang/go/blob/master/src/runtime/stack.go) has to find and adjust internal pointers.

### Public functions may suspend unless they promise otherwise

Default public functions and unqualified function types to `may_suspend`. Infer private recursive groups together. Use `@no_suspend` on a declaration or function type to promise that neither the body nor its cleanup can park the task. With compatible placement, a non-suspending function can fill a slot that permits suspension. Reject the reverse, including unknown indirect calls. Check lambdas against the expected bound.

```gleam
@no_suspend
pub fn read_now(hour: @no_suspend fn() -> Int) -> Int {
  hour()
}
```

Allow one conditional bound: a helper such as `list.map` can declare that it suspends only if its callback can suspend. Verify the helper with both callback bounds, including implicit drops and cleanup. Reject independent waits or yields on the non-suspending path. At each call, substitute the supplied callback's checked bound, even for an empty list. An unknown bound gives `may_suspend`. This rule needs no general effect inference or inspection of the helper's body by its callers.

Use the same `list.map` from a C export with `fn(x) { x + 1 }` and from a fibre with a suspending `fetch`. Accept both. Reject `fetch` from the export. A helper that always joins a task can't claim this conditional bound just because it also invokes a callback.

Test an edit that adds a socket wait to `read_now`. With its promise unchanged, reject the body. Removing the promise changes the [public contract](#what-makes-a-caller-reusable): recheck C callbacks and regenerate affected child placement. A body-only edit within the bound must leave those callers reusable in development.

### Blocking C calls require a separate placement check

Suspension describes whether the task can park. Placement describes where a call can execute. Neither follows from `needs`. Public functions, C exports and callback slots default to **worker-safe**: they must never block the OS thread directly. Mark a direct call to potentially blocking C as **native-only**. Publish that restriction on public functions that require it. Initially, native-only jobs submitted to the blocking pool must also be non-suspending.

Infer placement for unmarked private functions. A recursive group stays worker-safe unless it can reach a native-only call. For example, `print_taxes` in [batch](examples/batch/src/main.fl) calls itself and prints to standard output. The I/O makes it native-only. Its public caller `main` must declare `@native_only`. Merely naming a helper doesn't invoke it, but sending a closure to a worker still requires checking its captures. An explicit `@native_only` on a private helper remains binding even if the body could run on a worker.

| Published contract | Where the scheduler can start the child |
|---|---|
| Worker-safe, non-suspending | On a worker's ordinary stack. A fibre can also call it directly. |
| Worker-safe, may suspend | On a fibre or a native worker that hosts no fibres. This includes nested joins. |
| Native-only, non-suspending | On a thread that hosts no fibres, with [blocking capacity and any required affinity](#moving-a-blocking-read-can-still-strand-the-caller) reserved. Switching stacks on the same worker doesn't qualify. |
| Native-only, may suspend | On a fibre-free driver thread, such as `main` reading stdin and then joining a batch. Never on a fibre worker or in a blocking-pool job. |

The first scheduler needs no fibres. At a wait on a fibre-free thread, [help eligible children](#a-join-should-run-the-work-it-needs) before sleeping. Register the wait, lend the CPU permit and reacquire it before resuming. Never sleep if doing so would strand the last runnable dependency. This lets a one-worker nested join finish without a replacement thread. A thread hosting fibres must instead return to its scheduler loop.

Check placement through direct and indirect calls, service providers and every cleanup path, including dropped captures of unstarted jobs. A native-only operation makes its caller native-only unless a checked submission boundary moves the operation and its cleanup to an eligible thread. Reserve that cleanup path before accepting ownership. On refusal the submitting frame must still be able to clean up its own arguments safely.

Reject native-only callbacks in worker-safe slots such as `Clock.hour`. Require proof of compatible cleanup for generic arguments and hidden captures. Reject unknown foreign behaviour until a binding supplies a checked execution rule.

A helper that invokes a callback on the current thread can publish placement that depends on the callback. `result.try` and `result.map_error` inherit both placement and suspension from their callbacks. The `sqlite.BindFailed` constructor is worker-safe and non-suspending. Verify the helper for each permitted row of the table, including the path that skips the callback and drops its captures. Substitute both bounds at the call site. Never infer this flexibility for a fixed worker-safe slot.

For the [serial SQLite example](#a-serial-sqlite-query-returns-owned-text), declare `main`, `find_user`, the direct SQLite wrappers and their scoped callback slots native-only and `@no_suspend`. The `result.try` continuation that calls `query_string` can then run on the same fibre-free thread without starting a scheduler. Reject a direct call to this `find_user` from a fibre worker. A fibre can instead submit the entire operation, including acquisition and finalization, as one native-only job.

Change `hour` to call a blocking `read_byte` directly. Even if both still satisfy `@no_suspend`, reject the edit under the old worker-safe contract. Publishing a native-only requirement must invalidate incompatible callers and callback conversions. Repeat with the blocking call reachable only from a finalizer. As a control, run `read_byte` as an offloaded job in the [pinned writer test](#moving-a-blocking-read-can-still-strand-the-caller). Only the wrapper may park.

### Generated frames would need one lowering for both backends

For the stackless alternative, split checked IR at potential waits. Give each frame a state tag, caller link, live values and initialization flags for owned fields. At the body read, preserve the header and buffer owner, discard dead parser scratch and retain providers needed for cancellation. A borrow into a frame needs a stable address or an offset the runtime can reconstruct safely. [Rust's pinning rules](https://doc.rust-lang.org/std/pin/) explain the self-reference hazard.

Emit start, resume and final disposal paths. A ready result continues directly. A pending child saves its caller's return position and hands control back to a loop. Resume the leaf and pass completed results towards the root iteratively, so deep completion doesn't rebuild the chain on the worker stack. [Verify each resume and cancellation edge in Owned IR](#insert-ownership-backwards-and-verify-it-forwards). Use [LLVM's coroutine lowering](https://llvm.org/docs/Coroutines.html#switched-resume-lowering) as a reference. The direct development backend must provide the same semantics without running LLVM.

An opaque callee-owned frame keeps its size out of [callers' cache keys](#what-makes-a-caller-reusable) at the cost of allocation. Embedding it in a caller can save allocations but creates a layout dependency. Recursive cycles need indirection. Adding a live header field should invalidate only code that depends on the changed layout. Changing a public suspension bound must revisit callback checks and task placement under either design. **Faster incremental builds with fibres remain a hypothesis.**

**Decision test:** implement the same two-read child on guarded fibres and generated frames. Run the ten-call dashboard, many idle connections, deep recursion and cancellation during a nested join. Measure resident and reserved memory, time to first wait, 99th-percentile wake-to-run and cleanup latency, binary size and edit-to-run time after both kinds of edit. Prefer generated frames if shallow connections dominate and fibre memory exceeds the workload budget. Prefer fibres if nested direct calls and localized rebuilds outweigh the stack cost. Choose one general suspension mechanism alongside explicit operation records.

## 20. Growing and segmented stacks

**Prototype a contiguous fibre stack that grows in place up to a hard limit.** Reserve a range of addresses when the fibre starts, make more of it writable as calls need space and reclaim unused pages on long idle waits. This keeps live frames at stable addresses. If ordinary recursion routinely exceeds the reservation, compare linked segments before increasing every fibre's allowance.

[Section 19](#19-fibres-and-continuations) gives the scheduler one right to resume each wait. That rule applies however we store the stack. The experiments here ran on Linux x86-64 with 4 KiB pages.

### Where the decoder returns determines what the next call costs

Suppose a parser holds a pointer into its caller's buffer. Its inner loop calls a decoder that needs another 2 KiB. Only 1 KiB of writable stack remains.

| Strategy | First call | Next iteration at the same depth |
|---|---|---|
| Fixed writable range | Refuse the call at the limit. | The same limit applies. |
| Grow in place | Make more pages writable inside the reservation, if space remains. | Call normally while those pages stay writable. |
| Copy and grow | Move live frames to a larger block and repair references. | Call normally until the stack shrinks or fills again. |
| Link a segment | Save the return path and start the decoder on another block. | Cross again if the loop still runs on the old block. |

A spare segment saves an allocation but leaves the loop on the old stack. Larger segments can shift the problem to a different depth. Moving the loop itself to a fresh segment once can help if the compiler can identify a safe entry point.

We compiled a recursive caller and a leaf with GCC 14.2 at `-O2 -fsplit-stack`. GCC reported 304 bytes of stack per caller and 1,944 bytes for the leaf. After warming the chain, we varied the number of live callers from 1 to 160 and called the leaf 32,768 times at each depth. We compared libgcc's current segment in caller and leaf, checked a pointer into the caller and its value, and verified the sum on return.

At 22–23 depths per run, every iteration crossed. At the other depths none did. With 32 callers the leaf stayed on the same segment in all nine runs per policy. With 34 it crossed in every run. With 40 it stayed on the same segment again. The exact boundaries varied between processes, so we grouped depths by observed crossing within each process. The table gives the median of nine process medians per policy on one pinned CPU.

| Signal policy | Same segment | Cross and return |
|---|---:|---:|
| Default libgcc | 3.1 ns | 697.8 ns |
| Signals blocked up front, libgcc masking disabled | 3.1 ns | 18.6 ns |

[libgcc reuses segments that fit](https://github.com/gcc-mirror/gcc/blob/releases/gcc-14.2.0/libgcc/generic-morestack.c#L586-L676) and [changes the signal mask around stack switches](https://github.com/gcc-mirror/gcc/blob/releases/gcc-14.2.0/libgcc/config/i386/morestack.S#L327-L410). The control shows how much the signal policy matters. Blocking signals up front isn't a general solution for a runtime embedded in a C program. Neither timing predicts the cost of a Flint switch.

For a segmented prototype, allocate a block large enough for the frame, stack arguments and switching space. Save the previous stack pointer, limit and return address in a link record. Preserve register arguments and transfer stack arguments without creating a second owner. On return, preserve the result and switch back before recycling the block. A tail call must reuse or replace the link so a tail-recursive loop doesn't accumulate blocks.

If the decoder suspends, the continuation owns the whole chain. Stack traces must follow the links. Cancellation must run cleanup across them in order, even when cleanup suspends again. Count unused space in live blocks and limit the pool of spare blocks by bytes.

### Copying a stack requires more than a lifetime proof

[Go switched from segmented to contiguous stacks](https://go.dev/doc/go1.3#stacks) to avoid repeated crossings. Go 1.24.4 [doubles capacity as needed](https://github.com/golang/go/blob/go1.24.4/src/runtime/stack.go#L1077-L1116), then [copies live frames and adjusts pointers](https://github.com/golang/go/blob/go1.24.4/src/runtime/stack.go#L858-L955), including references in channel wait records. With repeated doubling and no shrinking, the total bytes copied stay below the final capacity. A single call can still copy nearly the whole live stack while both allocations exist.

We ran 256 goroutines through 193 nested calls each, with a 1 KiB local array per call. Each goroutine kept a pointer to an element of an outer array. In all nine runs, **all 256 elements changed address during growth**, yet typed reads and writes through the pointers still worked. We compared address bits without converting them back to pointers. When we passed the element to a short cgo call before recursion, none changed address. Go's escape diagnostics showed that the compiler moved the exposed array to the heap. C retained nothing.

With automatic collection disabled, `StackInuse` stayed 64 MiB above baseline after the first group unwound to a shallow wait. Seven forced collections reduced the difference to 32, 16, 8, 4, 2, 1 and 1 MiB. With stack shrinking disabled it stayed at 64 MiB. This measures allocator spans, not resident memory. [Go checks safety and utilization before halving a stack](https://github.com/golang/go/blob/go1.24.4/src/runtime/stack.go#L1145-L1237).

Flint can [prove a parent's local outlives a child](#a-borrow-must-outlive-the-join-and-be-safe-on-the-worker) without knowing where the child stored its address. Reference counts supply neither a map of those pointers nor a collection cycle to trigger shrinking. Both backends would need precise relocation information at growth points and a way to handle external aliases, such as placing exposed values in stable storage. Moving a frame must transfer ownership without retaining or dropping its contents twice.

[OCaml 5.3 combines linking and copying](https://github.com/ocaml/ocaml/blob/5.3/runtime/fiber.c#L507-L575). An effect handler links stacks to delimit a continuation. Running out of room can still require copying the current stack and repairing exception links, optional frame pointers and C stack records.

### Wider reservations use more page tables even at the same live depth

We parked 8,192 Boost.Context 1.83 fibres in one arena. Each had a 4 KiB inaccessible guard, a fully writable stack range and one touched stack page. We measured changes in `VmSize`, `Anonymous` from `/proc/self/smaps_rollup` and `VmPTE`. Unlike [the suspension experiment](#generated-frames-used-less-memory-for-shallow-waits), we allocated task records before the baseline. The table gives medians across nine fresh processes per size.

| Writable range per fibre | Virtual space including guards | Resident anonymous memory | Page tables |
|---|---:|---:|---:|
| 64 KiB | 544 MiB | 32 MiB | 1.07 MiB |
| 256 KiB | 2,080 MiB | 32 MiB | 4.07 MiB |
| 1 MiB | 8,224 MiB | 32 MiB | 16.09 MiB |
| 2 MiB | 16,416 MiB | 32 MiB | 32.06 MiB |

Spacing the touched pages farther apart required more [page tables](https://docs.kernel.org/mm/page_tables.html). Alternating guards and writable ranges added 16,383–16,384 mappings even in one arena. Check the host's mapping limit, address space and [commit policy](https://docs.kernel.org/mm/overcommit-accounting.html) before admitting work. This host used heuristic overcommit. A private writable range can count against the commit limit before its pages become resident.

At 256 KiB per fibre, a helper touched four extra pages and returned before each wait. Keeping the pages took 160 MiB of resident anonymous memory across the group and **139 ns** per resume, touch and park. Discarding them after every park with [`MADV_DONTNEED`](https://man7.org/linux/man-pages/man2/madvise.2.html) brought memory back to **32 MiB** but took **5.97 µs** per cycle, with four minor page faults instead of zero. Each figure is the median of nine runs averaging eight rounds over all fibres. The second timing includes the discard. We deliberately reused the pages immediately.

Reclaim only whole dead pages below the saved context on a downward-growing stack. Claim the parked stack exclusively under [the handoff protocol](#a-wake-must-wait-for-the-original-worker-to-let-go). Record racing wakes and defer resumption until reclamation finishes. Preserve saved registers, any scratch space the calling convention requires and some room for recent usage. Discarding pages leaves the reservation and write permissions intact.

### Signals need space on every fibre worker

A signal can arrive between stack checks. On Linux, the kernel needs space for a signal frame before the handler runs. Making the entire reservation writable moves the hazard to the hard limit. A handler marked `SA_ONSTACK` still uses the current stack if the receiving thread lacks an [alternate signal stack](https://man7.org/linux/man-pages/man2/sigaltstack.2.html). A [new POSIX thread on Linux](https://man7.org/linux/man-pages/man3/pthread_create.3.html) doesn't inherit its creator's alternate stack.

In a Linux x86-64 probe, a worker received `SIGUSR1` with 1 or 4 KiB left in a 16 KiB writable range. Its `SA_ONSTACK` handler used a 2 KiB local array. With a 64 KiB alternate stack on the main thread alone, the worker faulted at both depths. Giving the worker its own alternate stack let the handler return. A second probe failed in all five trials with 4 KiB left before a staged boundary. Making the remaining pages writable worked at that address, then failed in all five trials near the hard limit. These sizes aren't portable minimums.

Require agreement with the C host before running fibres on Linux:

1. The host must keep `SA_ONSTACK` on every process-wide handler that can run on a fibre worker. Agree on the maximum handler stack use and nesting. Don't silently replace host handlers or change their masks.
2. On each worker, including an attached host thread, check the existing alternate stack. Reuse it with permission if it covers the platform's signal frames, handlers and allowed nesting. If none exists, install one with permission before the first switch. Keep it valid until the thread has drained its fibres and detached. Restore prior settings off the alternate stack before freeing runtime-owned storage.
3. If the host can't guarantee this contract, exclude that thread from fibre work. Choose an eligible [native placement](#blocking-c-calls-require-a-separate-placement-check) before entry or [refuse admission](#the-scope-reports-runtime-failure-after-joining) before publishing the child. Never use a signal handler to resume a [faulted stack](#21-stack-exhaustion-and-cleanup).

Test both worker creation and host attachment. Deliver a signal near each limit, verify the handler's local address lies on that thread's alternate stack and check the original host settings after detach. Reject an undersized host stack or an incompatible handler without changing either.

### Check capacity before the callee takes ownership

Try a **256 KiB reservation plus a 4 KiB guard, with 16 KiB initially writable**. These are prototype settings, not language limits. Compare against making the entire range writable at creation. That avoids later protection changes while still letting the OS supply physical pages on demand.

1. After register allocation, account for spills, alignment, outgoing arguments, return addresses and space to switch stacks. Check the required space before adjusting the stack pointer or spilling into unchecked memory. A large frame can jump over a guard. Keep dynamically sized buffers off the fibre stack initially.
2. If the frame won't fit, save incoming arguments in bounded space and switch to the scheduler stack. Double the writable range with [`mprotect`](https://man7.org/linux/man-pages/man2/mprotect.2.html) until the request fits or reaches the cap. Update the limit only on success. Retry entry without evaluating arguments again. Keep the worker's exclusive right to run the fibre throughout growth.
3. Keep the check in the callee so a private frame-size edit changes only its own code and unwind records. If the compiler relies on a caller's spare space to remove a check, [track that dependency](#what-makes-a-caller-reusable). Both the direct emitter and LLVM must check the final machine frame. A check in the IR body can run after the machine prologue has already used the stack.

A hand-written x86-64 prologue switched to a native driver for each extension. With 1 KiB per recursive call and 4 KiB set aside for switching, 193 calls required four extensions. **251 calls fit. The prologue refused the 252nd before entering its frame.** We requested 1–301 calls with normal growth and with refusal injected at each of the four extensions. All 1,505 cases checked caller references and return order. Of those, 471 completed, 50 hit the cap and 984 encountered an injected refusal.

The probe returned a status through simple frames. It didn't have to join a child or run a C finalizer. [Section 21](#21-stack-exhaustion-and-cleanup) tests how a fibre can wait during cleanup after a checked refusal and explains why recovery from a guard fault remains unsafe.

### The C bridge must work with every linker

We linked a GCC split-stack caller to an ordinary C object. All three binaries returned the expected values. In the direct caller's prologue, LLD 19.1.7 routed execution through `__morestack_non_split`. GNU ld.bfd 2.44 and mold 2.37.1 kept `__morestack`. For the function-pointer call, all three kept the ordinary split check. The tiny C function didn't test exhaustion. [GCC documents the risk of mixing the two calling conventions](https://gcc.gnu.org/onlinedocs/gcc-14.2.0/gcc/Instrumentation-Options.html#index-fsplit-stack).

Keep [mold available for full links](#how-mold-lld-and-gnu-ld-compare). Make the bridge switch to a suitable native stack for foreign code of unknown depth, including calls through function pointers. Blocking calls still need the blocking pool. [Callbacks can't suspend across C](#a-c-callback-is-a-suspension-boundary), and asynchronous libraries need an owned context. A stable address doesn't grant C permission to retain a borrow.

**Decision test:** compare fully writable stacks, staged growth and pooled segments under the same memory limits. Run the two-read client, a recursive parser that repeatedly crosses a boundary and a cancelled nested group with a live C job. Track peak live depth, failed admissions, resident memory, page tables, mappings, 99th-percentile wake and cleanup latency, and edit-to-run time. Verify stack traces, sanitizer hooks and both backends' final prologues. If shallow idle clients dominate memory, revisit generated frames or operation records. Changing growth policy won't remove the first resident page.

## 21. Stack exhaustion and cleanup

**Start with a fatal fallback. Allow a task to recover from a checked refusal only when every remaining cleanup step can run within the available space.** The [entry check](#check-capacity-before-the-callee-takes-ownership) can refuse a call while the caller, its arguments and its return path are intact. A guard fault can happen halfway through a mutation or inside C, when the runtime can't tell which ownership transfers completed.

| Event | Proposed response |
|---|---|
| No eligible placement remains after [checking worker stacks](#signals-need-space-on-every-fibre-worker), or the runtime can't reserve the required cleanup records. | Reject admission before publishing the child. The launching frame releases the prepared captures once. No child, handle or loan exists for this attempt. |
| A frame exceeds the cap or growth fails with the old stack intact. | Stop normal work. If cleanup has a verified path, run it and report failure at the task boundary. Otherwise terminate the process. |
| A cleanup operation returns an ordinary error. | Record it and continue cleanup. [Never retry a consumed handle](#cleanup-can-fail-after-consuming-a-handle). |
| A guard page faults, foreign code exhausts its native stack or mandatory cleanup itself runs out of space. | Terminate the process without a cleanup guarantee. Don't resume the continuation. |

An [alternate signal stack](https://man7.org/linux/man-pages/man2/sigaltstack.2.html) gives a handler space for a minimal diagnostic. [Rust 1.85.1's Unix handler](https://github.com/rust-lang/rust/blob/1.85.1/library/std/src/sys/pal/unix/stack_overflow.rs#L97-L114) checks the fault address against a known guard before reporting overflow and aborting. When embedding Flint, coordinate with the host instead of replacing its handlers or treating every segmentation fault as stack exhaustion.

### Only the immediate caller owns a refused argument

Suppose a chain of decoders passes an owned buffer from one call to the next. The deepest caller prepares the buffer but the next frame won't fit. That caller still owns the buffer. Its own caller already handed the buffer over. If both see the same refusal and drop it, the second drop is invalid.

Give [the ownership verifier](#insert-ownership-backwards-and-verify-it-forwards) three control-flow edges for an internal call. These don't change the source-level return type.

| Outcome | Did ownership transfer? | What the caller does |
|---|---|---|
| Returned normally | Yes | Continue with the initialized result, including an ordinary `Error` value. |
| Refused before entry | No | Drop the prepared argument once. Tell the next caller up that this call failed after entry. |
| Failed after entry | Yes | Release only the caller's remaining owners. Don't read the result slot. |

**Never forward a refusal unchanged through an entered frame.** A successful retry after growth must neither evaluate arguments again nor transfer them twice. Both native backends must preserve the distinction for indirect calls and hidden return buffers. A tail jump that removes the caller needs a forwarding stub or proof that the refusal path still discharges its obligations. Disable that optimization until the compiler can provide one.

The [Zig compiler](src/task_cancel.zig) and [self-hosted compiler](compiler/src/task_await.fl) use a tagged box for checked task calls. Only `FL_CALL_OK` (0) carries a field. That field can hold any scalar, a managed value or an ordinary `Error`. `FL_CALL_REFUSED` (1) and `FL_CALL_ABNORMAL` (2) have no fields. Both compilers branch before extracting the value so ownership lowering can release live inputs on the failure path. Unrelated calls keep their ordinary return type.

Today only the [runtime entry shim](src/task_scope.c) checks admission. It drops prepared inputs on refusal and writes the output only on success. Both failure paths return `FL_ABNORMAL` to the scheduler. Once entered, generated functions can return success or abnormal failure, so a tail call can forward the box. Adding stack admission inside generated code will require handling refusal at that call site first.

### Cleanup stops at the frame the worker still borrows

We ran a SQLite 3.46.1 query on a worker thread. Its callback held a pointer to an integer in the first or deepest recursive fibre frame and waited at a barrier. In the interrupt case, we made the callback read the integer **after** the fibre ran out of room and the driver requested cancellation. The owner had to keep the integer alive until the worker finished.

The Linux x86-64 probe used a guarded 64 KiB Boost.Context 1.83 fibre. A hand-written entry stub checked for a 1 KiB frame allowance plus 4 KiB of switching space. GCC 14.2 and Clang 19.1 at `-O2` both admitted 73 recursive bodies and refused the 74th. These limits belong to this probe. Each row covers 50 trials per compiler and owner position.

| Worker outcome | Trials | Observation |
|---|---:|---|
| Finished before refusal | 200 | Cleanup didn't need to wait. |
| Finished normally after refusal | 200 | The owner parked until the callback read its value and the worker finished. |
| Interrupted after refusal | 200 | The callback still read its value. Step and finalize both returned `SQLITE_INTERRUPT`. |
| Callback reported an independent error after refusal | 200 | Step and finalize returned `SQLITE_ERROR`. The stack failure remained primary. |
| Last fitting call, no refusal | 200 | Normal return still waited for the borrower. |

When frame 1 owned the integer, 72 inner frames could return before the wait. When frame 73 owned it, **all 73 frames had to stay live**. In the three delayed refusal cases the driver recorded three more cancellation requests while the fibre was parked. In the interrupt case it also repeated [`sqlite3_interrupt`](https://www.sqlite.org/c3ref/interrupt.html). No request discharged the join.

All 1,000 cases checked the borrowed value, simulated ownership tokens, inner-to-outer release order, one [finalization](https://www.sqlite.org/c3ref/finalize.html), no live statement and connection reuse. The driver used barriers and a blocking thread join on its own stack. This tested lifetime and ordering. It didn't test scheduler progress, arbitrary races or a nonblocking join.

For Flint, [record the first cause and close admission](#a-failure-can-stop-new-work-before-cleanup-finishes) before cleanup finishes. Run the generated cleanup blocks for initialized owners only. At a borrowed frame, register a mandatory join using [the one-shot handoff](#a-wake-must-wait-for-the-original-worker-to-let-go). Defer repeated cancellation, resume once on the appropriate worker and end the borrow before releasing the owner. Jumping straight to the task root would skip those obligations.

Only completed cleanup lets the parent finish its join. Treat exhaustion as a runtime failure even in `task.all`, which keeps application errors as data. Preserve an earlier failure or cancellation and record independent errors separately. Don't count the same SQLite error twice when finalization repeats the step status. If [C never returns](#cancelling-a-wait-doesnt-stop-a-foreign-call), the join may never finish. Bounding stack use doesn't bound elapsed time.

### A finalizer can start and still run out of stack

In native OCaml 5.3, each recursive level installed `Fun.protect`. Its finalizer recorded entry, optionally called a non-tail-recursive helper and recorded completion. With `OCAMLRUNPARAM=l=8k`, all 1,163 finalizers started in reverse order. Ten fresh processes per setting gave the same counts.

| Extra recursive steps per finalizer | Finished | Started but didn't finish |
|---:|---:|---:|
| 0 | 1,163 | 0 |
| 8 | 1,162 | 1 |
| 32 | 1,158 | 5 |
| 128 | 1,145 | 18 |
| 512 | 1,090 | 73 |

At a depth of 50, every finalizer finished even with 512 extra steps. Increasing the limit to `l=32k` let ordinary recursion reach 4,676 levels, but 74 finalizers still failed to finish at 512 steps. The outer handler saw `Fun.Finally_raised Stack_overflow` when cleanup overflowed, consistent with [OCaml's documented limitation](https://github.com/ocaml/ocaml/blob/5.3/stdlib/fun.mli#L45-L62).

[Go 1.24.4 terminates on stack overflow](https://github.com/golang/go/blob/go1.24.4/src/runtime/stack.go#L1097-L1108). With a 64 KiB limit, all ten shallow runs printed a marker from a deferred function that called `recover`. All ten deep runs terminated without printing it. [OpenJDK reserves extra space for selected critical sections](https://openjdk.org/jeps/270). Letting arbitrary application code use that reserve would defeat its purpose.

### A single drop can exhaust a fresh stack

We built an acyclic graph with a 500,000-node spine and one leaf per node. Recursive reference-count release hit the guard on a fresh 64 KiB fibre in all 40 large runs: ten per compiler with and without a second owner halfway down the spine. An alternate-stack handler verified the fault address and exited the test process. Both recursive and iterative release passed the 256-node controls.

**Use iterative release for plain reference-counted data from the outset.** In all 40 large runs the loop processed each of the million nodes exactly once. When a count reached zero, the loop reused the dead object's count field as a link to pending work. It needed no separate allocation per link. The list peaked at 500,000 pending nodes without sharing. With a second owner it peaked at 250,000 and left half the graph intact until the second release.

This bounds call stack use, but a final drop can still take substantial time. The probe marked arena nodes reclaimed. It didn't test concurrent decrements, allocator behaviour, cycles or user destructors. [CPython also defers deep deallocation chains](https://github.com/python/cpython/blob/v3.13.5/Include/cpython/object.h#L417-L460).

### Reserve space for switching before accepting a cleanup obligation

Preallocate failure storage, wait links and any release bookkeeping before accepting an obligation. Keep enough space to switch stacks. Run foreign finalizers on a suitable native stack with the required thread affinity. Never run arbitrary callbacks on the scheduler's emergency stack.

Enable recovery only where the compiler and runtime can account for every live cleanup, including nested joins. Keep the fatal fallback if cleanup requires an unbounded callback, an allocation that can't safely fail or more emergency space than remains. A parser can enforce its own nesting limit earlier and return an ordinary `Result` independently of machine frame sizes.

**Decision test:** implement the three call outcomes in both backends. Inject failures on both sides of ownership transfers, during nested joins and inside cleanup. Test a final release shared across workers, a callback that never returns and low memory with no spare allocation. Measure successful-call overhead, code size, cleanup latency and edit-to-run time. The probes support restricted recovery after a checked refusal. They don't justify a general catchable stack-overflow exception.

## 22. Iterative reference counting

**Release plain data eagerly in a loop.** If a long release would monopolize a worker, let the scheduler run another task where suspension is already legal. Finish the release before the original task continues. Otherwise, references held by dead objects can force the next update to allocate replacements for data it could have reused.

### The last owner starts the release loop

The [ownership verifier](#insert-ownership-backwards-and-verify-it-forwards) accounts for each `copy` and `drop` on every control-flow path. A borrow adds no reference and requires a live owner. At runtime, a `drop` can trigger a cascade. Keep a private list of dead objects and one cursor identifying the object being scanned and its next slot.

1. Decrement the count. If the previous count exceeded one, stop touching the object. Only the worker that changes one to zero may reuse the count word as a link. Preserve the layout, length and allocation metadata.
2. Free a plain leaf immediately. Otherwise push the object onto a last-in, first-out list. Pop the next object only when there's no active scan.
3. Visit each initialized owning slot once. Two fields pointing at the same child require two decrements. Skip scalars, borrows and unused capacity. Apply the same decrement and enqueue rules to each child without calling the loop recursively.
4. Pause only after finishing a slot and saving the next index. Never reread a consumed slot: the allocator may already have recycled the child's address. Free the parent after its last slot. **Cleanup finishes only when both the cursor and the list are empty.**

Generate a layout descriptor per type and a bounded scanner for irregular layouts. An owned array slice holds one reference to its backing storage. The storage owns its initialized elements. Use the same loop for nested arrays. Call stack use stays constant with graph depth, but pending objects still occupy memory and the loop must inspect every owning slot in each dead object.

[Lean 4.19 links dead objects through their headers](https://github.com/leanprover/lean4/blob/v4.19.0/src/runtime/object.cpp#L246-L282) and [processes them in a loop](https://github.com/leanprover/lean4/blob/v4.19.0/src/runtime/object.cpp#L374-L386). Reserve a pointer-sized word for Flint rather than assuming spare address bits. [Koka 3.2.9](https://github.com/koka-lang/koka/blob/v3.2.9/kklib/src/refcount.c#L312-L451) stores the return path and scan position inside visited objects. Its large-vector path can still recurse. A single active cursor avoids that exception.

### Traversal order changes how many dead objects wait

We repeated the [million-node spine experiment](#a-single-drop-can-exhaust-a-fresh-stack) with individual allocations and calls to `free`. Each of 500,000 spine nodes owned a leaf and all but the last owned a successor. We also tested a full binary tree with 20 levels and an array of a million distinct leaves. The table shows the peak number of objects waiting on the list, excluding the active scan.

| Release order | Spine and leaves | Binary tree | Array |
|---|---:|---:|---:|
| Last in, process successor first | 500,000 | 20 | 1,000,000 |
| Last in, process leaf first | 2 | 20 | 1,000,000 |
| First in, process leaf first | 2 | 524,288 | 1,000,000 |
| Last in, free leaves immediately | 1 | 19 | 1 |

Processing the successor first left every leaf waiting until the loop reached the end of the spine. Freeing leaves immediately helped on all three shapes. It gives no general bound for a wide array of non-leaves. A second owner halfway down the spine kept exactly 500,000 objects alive until its own release.

GCC 14.2 and Clang 19.1 builds completed all four policies under a 64 KiB process stack limit, including a chain of 12,000 arrays with 256 references each to the next object. A separate check recomputed reachability and live counts after each of 131,072 root drops across 1,024 generated acyclic graphs.

### An empty list can hide references that prevent reuse

Two arrays shared 100,000 distinct leaves. We dropped the old array, paused its scan and simulated an update of every leaf in the live array. The probe kept each exclusive leaf and allocated a replacement for each shared one. At every pause below, the pending list was empty and the old array itself still awaited `free`.

| Old slots released | Leaves reused | Replacements allocated | Outstanding allocations after the update |
|---:|---:|---:|---:|
| 1,000 | 1,000 | 99,000 | 199,002 |
| 50,000 | 50,000 | 50,000 | 150,002 |
| 99,999 | 99,999 | 1 | 100,003 |
| 100,000 | 100,000 | 0 | 100,002 |

After 1,000 slots, the active scan still owned 99,000 references. The outstanding allocations included both arrays, all 100,000 original leaves and 99,000 replacements. These counts measure allocation decisions, not bytes copied or resident memory.

Keep compiler-directed reuse separate. It consumes a live, exclusive owner, transfers or drops the old fields and rebuilds compatible storage. A queued object belongs to the release loop. A count of one alone doesn't rule out a live borrow, an alias held by C or a shared descendant.

### Count slots to give other tasks a turn

One array held a million references to the **same** externally owned leaf. A budget of 1,000 objects let one call scan all million slots. Instead, we charged one unit per slot, including any immediate leaf free, and one per finished queued object. A 1,000-unit budget split the scan into 1,000 calls plus one final call to free the array.

| Probe | Total release | 99th percentile slice | Longest slice |
|---|---:|---:|---:|
| Repeated leaf, object budget | 2.70 ms | One slice | 2.70 ms |
| Repeated leaf, slot budget | 2.77 ms | 3.08 µs | 237 µs |
| Spine, immediate leaf frees, uninterrupted | 12.77 ms | One slice | 12.77 ms |
| Spine, immediate leaf frees, slot budget | 12.85 ms | 28.00 µs | 65 µs |

Each column reports the median of 15 fresh processes per case on Linux x86-64 with GCC 14.2 `-O2`, glibc 2.41, one pinned CPU, local counts and per-object checks. Slices ran back to back without scheduler switches. In all 15 sliced repeated-leaf runs, the slowest call **only freed the array**. A budget limits work, not elapsed time. The 1,000-unit setting was experimental.

Start with synchronous release. Where the [suspension rules](#a-c-callback-is-a-suspension-boundary) permit a yield, keep the cursor and list with the task and resume cleanup on the same worker. Preallocate the cursor and wait state. Never yield through C, under a runtime lock or from a non-suspending function. Defer repeated cancellation during mandatory cleanup. Keep scoped handles, callback deregistration and [joins with borrowers](#cleanup-stops-at-the-frame-the-worker-still-borrows) on their explicit cleanup paths. A foreign finalizer can block or fail.

### The loaded image owns immutable constants

Both native backends store string literals and fieldless constructors in read-only memory. As in [PEP 683](https://peps.python.org/pep-0683/), a reserved reference count tells the runtime to skip writes. Flint reserves the largest unsigned 64-bit count. A heap object traps before an increment can reach it. A constant never owns a heap child, so dropping it requires no traversal.

The check belongs in [release](src/runtime.c), including when the final owner is a list cell or an array slot. The [object layout](src/rt.h) keeps the string length separate from the trailing zero, so embedded zeros survive. A shared library owns its constants only until unload. The host must drain callbacks and release contexts before `dlclose`.

### Atomic decrements protect the header as well as the count

Use non-atomic counts only for [proven thread confinement](#keep-ownership-checks-local-to-preserve-fast-builds). Publish transferable data with synchronization and start with atomic acquire-release decrements. Retain only through an existing owner, check for overflow before wrapping and forbid resurrection. [Rust's `Arc`](https://github.com/rust-lang/rust/blob/1.85.1/library/alloc/src/sync.rs#L2544-L2581) uses release decrements and acquires on the last drop, a possible later optimization. Weak references would need storage that outlives the payload. Leave weak upgrades and strong ownership cycles out of the first design.

Two pinned workers each dropped a parent with two references to the same child. The child owned the same leaf twice. Each worker wrote a separate marker before dropping its parent. Both workers took the final child release across the trials, and the last worker always saw both markers. Each compiler's build processed 1,048,576 graphs and freed all 4,194,304 objects exactly once.

AddressSanitizer and UndefinedBehaviorSanitizer together covered another 131,072 graphs. ThreadSanitizer covered 65,536. When we changed only the decrement to relaxed ordering, **ThreadSanitizer reported a race** between one worker writing the list link and the other worker's atomic decrement in the same word. An atomic count alone doesn't order those accesses. The successful runs don't prove the memory model.

**Decision test:** compare eager release with task-bound slices under contention. Measure time to the next runnable task, time to join, outstanding bytes, missed reuse and allocator stalls. Consider background release only if it improves tail latency without accumulating memory or losing too much reuse. Revisit tracing if cycles or shared workloads dominate.

## 23. Allocation and memory reuse

**Keep `Array` contiguous, reuse exclusive storage and start with the host allocator.** Prototype a separate persistent vector for programs that keep many versions. Ordinary arrays should be able to lend C a contiguous range of compatible elements without first copying them.

The compiler can tell when a function makes its last use of a value on a particular path. The runtime may still need to check whether another owner can observe the storage. Neither tells us when the allocator will return pages to the operating system.

### Check the whole path to a write

Consider `let revised = array.set(prices, i, price)`. If the caller still needs `prices`, the update must preserve it. Even at its last use, another owner might hold a snapshot. For a flat array, check the backing allocation. For an array stored as a directory of pointers to blocks, either count alone can mislead us.

| Directory count | Target block count | Why the update needs a copy |
|---:|---:|---|
| 2 | 1 | Two snapshots share one directory. Only one pointer from that directory contributes to the block's count. |
| 1 | 2 | An earlier edit split the directories. They still share untouched blocks. |

We tried a write in each of 256 blocks in each state. Checking only the block in the first case or only the directory in the second changed the saved version in **512 of 512 cases**. Copying a shared directory, retaining its children and then checking the target block preserved every saved version. All variants balanced their counts. A leak check alone would have missed the bug.

### Snapshots and C calls favour different layouts

We made 256 scattered edits to 65,536 signed 64-bit integers. Each snapshot kept the version just before an edit. The flat implementation copied its 512 KiB buffer only when shared. The blocked version shared 256 blocks of 256 elements behind a 2 KiB pointer directory. The counts below exclude initial construction and include directory copies.

| Versions kept | Flat bytes copied | Blocked bytes copied | Flat allocations | Blocked allocations |
|---|---:|---:|---:|---:|
| None | 0 | 0 | 0 | 0 |
| Original only | 512 KiB | 330 KiB | 1 | 165 |
| One per 16 edits | 8 MiB | 534 KiB | 16 | 267 |
| One per edit | 128 MiB | 1 MiB | 256 | 512 |

Always copying the flat input moved 128 MiB even without snapshots. Keeping only the original forced one flat copy, then allowed 255 edits in place. Keeping every version made the blocked layout copy far fewer bytes, but it also required 65,536 child retains.

With 16 snapshots, we varied how often a C function summed the current array through a single contiguous pointer. The flat version lent its buffer directly. The blocked version packed the blocks into the same scratch buffer before each call. A third version packed once and kept that private flat copy up to date after each edit.

| C calls during 256 edits | Flat | Blocks, pack per call | Blocks with a flat mirror |
|---|---:|---:|---:|
| None | 3.45 ms | 0.17 ms | No mirror needed |
| Every 16 edits | 4.12 ms | 1.08 ms | 0.79 ms |
| Every edit | 11.03 ms | 12.41 ms | 7.99 ms |

**Reusing a scratch buffer avoided repeated allocation but still copied 128 MiB** when C read every version. The mirror needed another 512 KiB alongside the blocks. It worked because the adapter saw every edit and C only read the latest version synchronously. Keep this as a specialized adapter. Don't silently change `Array` layout based on sharing.

The native C probes ran on Linux x86-64 with GCC 14.2 `-O2` and glibc 2.41. Array timings are medians of 11 fresh processes per case after a warmup, in shuffled order on one pinned CPU. They include the edits and C calls but exclude setup, snapshot verification and final cleanup. We checked each C sum, every retained element and zero outstanding tracked bytes after teardown. Clang 19.1 matched the allocation and copy counts in all 35 cases.

### Verify reuse before overwriting storage

Start with the ordinary allocate-and-drop path in [Owned IR](#insert-ownership-backwards-and-verify-it-forwards). Then pair a last-use `drop` with a nearby construction in the same block, following [drop-guided reuse](https://www.microsoft.com/en-us/research/wp-content/uploads/2021/11/flreuse-tr.pdf) and [Lean's layout checks](https://github.com/leanprover/lean4/blob/f0762daa887268d43a6198ba4c4eed7f8e3ad59b/src/Lean/Compiler/LCNF/ResetReuse.lean#L70-L79). Keep the decision local to a function so callers don't depend on the optimization.

1. Evaluate replacement values first. If a replacement refers to an old field, secure its owner before dropping anything. Transfer unchanged fields directly where possible to avoid a retain and release pair.
2. Require exclusive access, no live borrow or foreign observer, and compatible layout, alignment, capacity and allocator. Start with same-layout, thread-confined data. An atomic count read doesn't grant exclusive access. Allocate if the proof or runtime check falls short.
3. Keep the overwrite short and non-suspending. Transfer each old field once or save it for [iterative release](#the-last-owner-starts-the-release-loop). Publish only a complete value. Never reclaim storage from the pending release list for an update.

Check byte arithmetic before growing a buffer. Reserve once when the length is known and grow geometrically otherwise. Track initialized length separately from capacity. [Roc distinguishes writing inside a slice from resizing its backing allocation](https://github.com/roc-lang/roc/blob/23ebd0ab79719f589a42fc73aca69155209100a3/src/builtins/list.zig#L487-L520). When appending from the same buffer, preserve the source or use a checked offset to find it again if growth moves the allocation.

We injected allocation failures while copying a flat buffer, a directory, a block after copying the directory and a shared block under a unique directory. The probe preserved the input and released temporary owners in all four cases. Use this contract for fallible operations without promising general recovery from memory exhaustion.

### Allocation costs depend on which worker releases the object

Keep scalars and small records inline. Use bounded frame space for non-escaping temporaries and an arena for groups that die together, such as one parsed file. Don't put an escaping closure or child result in a worker's scratch arena. A suspended task still owns its live storage. Run required drops and close handles before resetting a region.

For escaping data, give each runtime a stable contract for aligned allocation and matching release. Support release from another worker or route it to the owning allocator. Give C callers a matching release function for owned exports so they never have to guess which `free` to call.

We allocated and wrote batches of 262,144 objects of 32 bytes each. Either the allocating thread or a second thread checked and freed each batch. Both threads were pinned. Barriers separated allocation from release, so the phases didn't overlap.

| Allocator | Same worker | Other worker | Increase in anonymous resident memory at first fill |
|---|---:|---:|---:|
| [glibc 2.41](https://sourceware.org/glibc/wiki/MallocInternals) | 38.6 ns | 40.7 ns | 12.00 MiB |
| [jemalloc 5.3.0](https://jemalloc.net/jemalloc.3.html) | 21.3 ns | 53.8 ns | 8.29 MiB |
| [mimalloc 3.0.1](https://github.com/microsoft/mimalloc) | 15.4 ns | 45.9 ns | 8.02 MiB |

Times cover the full cycle per object, including batch barriers and any handoff. We averaged seven measured batches per process and report medians across 11 processes. The ranking changed when the other worker checked and freed the objects. This experiment doesn't isolate `free` or measure scalability.

One glibc allocation for the whole batch took 7.3 ns per object locally. Reusing individual slots across batches took 9.9 ns, excluding initial allocation and final release. Both rely on predictable lifetimes. Reducing requests from 32 to 24 bytes cut glibc's first-fill memory increase from 12 to 8 MiB, with little change for the other allocators. Measure actual size classes before packing headers. All three allocators still held resident pages immediately after the final individual frees.

### Copying a small view can release a large buffer

We bound a 32-byte view from each of 64 separate, fully touched 1 MiB buffers to SQLite 3.46.1 statements. [Static bindings](https://www.sqlite.org/c3ref/bind_blob.html) required keeping all 64 MiB alive. `SQLITE_TRANSIENT` copied 2 KiB of payload in total and let the caller release each source immediately. Across 11 trials per mode, anonymous resident memory after binding rose by 64.25 MiB with static bindings and 1 MiB with transient bindings.

Both modes returned the original bytes after reset. After [clearing the bindings](https://www.sqlite.org/c3ref/clear_bindings.html), the next query returned `NULL`. Default to copying inputs that C retains and borrowing for synchronous reads with a known lifetime. Let a small, long-lived result detach from a large backing buffer.

**Decision test:** keep the system allocator as the baseline. Test real parser, SQLite and snapshot-heavy workloads before adding a custom heap or a persistent vector to the standard library. Track copied bytes, allocator calls, retained memory after idle, cross-worker frees, cleanup latency and compiler time separately.

## 24. Persistent collections

**Keep `Array` contiguous for C. Prototype `Dict` and `Set` first, then a separate `Vector` for indexed data with many live versions.** Keep the representations behind ordinary library APIs. Let the compiler transfer ownership at last use before considering a public mutable editor.

Persistence means the caller can read or edit any saved version again. An undo history forms a chain. Two requests that start with the same configuration can branch independently. Each version owns a root and shares unchanged storage. It doesn't need a link to its predecessor.

| Collection | Proposed representation | Where it fits |
|---|---|---|
| `List(a)` | Linked cells with shared tails | Prepend and match a head. An indexed edit rebuilds a prefix. |
| `Array(a)` | Flat buffer with ownership-aware reuse | Fill, scan or lend a span to C. A shared write copies the buffer. |
| `Dict(k, v)` and `Set(k)` | Compact hash trie | Branch a symbol table or membership set. Hash quality affects lookup costs. |
| `Vector(a)` | Radix tree with a short tail | Keep indexed snapshots. An edit copies shared nodes on its path. |
| `OrderedMap(k, v)` | Separate balanced search tree | Traverse in key order or query a range. |

For example, use integer IDs as keys:

```gleam
let base = dict.insert(dict.new(), 7, "reader")
let draft = dict.insert(base, 7, "editor")
let other = dict.delete(base, 7)
#(dict.get(base, 7), dict.get(draft, 7), dict.get(other, 7))
// #(Ok("reader"), Ok("editor"), Error(Nil))
```

Both updates must preserve `base` because the final expression reads it. If we remove that read, `delete` can take ownership of `base` at its last use. It still can't overwrite a descendant that `draft` owns. Saving a collection preserves its bindings, not the state behind a mutable C handle. Require shareable elements for shared versions and keep scoped borrows out of escaping roots.

### A vector copies only the shared path to an edit

A [32-way radix vector](https://github.com/clojure/clojure/blob/master/src/jvm/clojure/lang/PersistentVector.java) reads five index bits at a time. In a three-level tree, index 1,037 selects root slot 1, branch slot 0 and leaf slot 13. An edit to a fully shared path copies those three nodes and shares their untouched children. A short tail accepts appends until it fills, then the tree takes that leaf. Scan leaves in order instead of descending from the root for every element.

We repeated [section 23's experiment](#snapshots-and-c-calls-favour-different-layouts) with 256 scattered edits to 65,536 signed 64-bit integers. We saved each snapshot just before an edit. These figures count **bytes requested during edits**, including headers. Section 23 counted bytes copied.

| Snapshots kept | Flat array | 32-way vector | Flat time | Vector time |
|---|---:|---:|---:|---:|
| None | 0 B | 0 B | 1.5 µs | 20.2 µs |
| Original only | 524,296 B | 84,032 B | 193 µs | 90 µs |
| One per 16 edits | 8,388,736 B | 147,472 B | 3.68 ms | 154 µs |
| One per edit | 134,219,776 B | 284,672 B | 59.75 ms | 230 µs |

The flat array won without snapshots even though neither layout allocated during edits. With all 256 snapshots, the vector requested 278 KiB for edits while the flat array requested just over 128 MiB.

### Count the starting tree as well as the history

We varied both the number of children per branch and the number of integers per leaf. The table shows total live node storage after the edits, including the starting tree where it remained reachable. Adjacent edits changed indices 0 through 255.

| Width | No snapshots | 16 snapshots, scattered | 16 snapshots, adjacent | 256 snapshots, either pattern |
|---|---:|---:|---:|---:|
| 16 | 631,320 B | 734,000 B | 640,920 B | 784,920 B |
| 32 | 575,816 B | 723,288 B | 593,608 B | 860,488 B |
| 64 | 549,784 B | 782,504 B | 575,384 B | 959,384 B |

With 16 snapshots, adjacent edits reduced the 32-way vector's extra storage from 147,472 to 17,792 bytes. Each batch could reuse paths it had already copied. Saving every version removed that advantage and favoured smaller nodes. Start with 32 slots as a baseline. Tune leaf capacity separately for larger elements and keep both choices private.

For frequent joins and splits, [relaxed radix balanced trees](https://github.com/clojure/core.rrb-vector) track subtree sizes where branches are uneven. They rebalance boundaries and share interiors. Joining vectors of 32,761 and 32,775 integers in Immer's `flex_vector` requested 2,760 bytes in 10 allocations. An eight-element slice spanning the join retained 1,648 bytes after we dropped the other versions. Its payload was only 64 bytes. Let callers compact small, long-lived results. Defer relaxed nodes until workloads justify the extra bookkeeping.

### Last-use updates can match a batch editor's allocations

In the 32-way test, requiring each call to preserve its input allocated 1,024 nodes even when the caller discarded every old version. Transferring the last owner allocated none in that case. An explicit [batch editor](https://clojure.org/reference/transients) and last-use updates matched on allocation counts and bytes across all eight combinations of snapshot frequency and edit pattern. Their timings differed.

1. Let [Owned IR](#insert-ownership-backwards-and-verify-it-forwards) transfer the root at last use or retain it for another version. An iterator must borrow a stable version or hold its own root.
2. [Check the whole path](#check-the-whole-path-to-a-write) from the root down. Copy each shared node and retain the children the copy owns before checking the next node. Reuse storage only with exclusive access, no outstanding observer and a compatible layout.
3. Finish callbacks and fallible preparation before overwriting reachable storage. Publish a complete root. On failure, drop temporary owners. Feed displaced references to the [iterative release loop](#the-last-owner-starts-the-release-loop). Never suspend or call C with a partially edited path.

### The C signature can reverse the result

With 16 snapshots and a C sum after every scattered edit, the flat array took **11.42 ms**. Packing the 32-way vector into a reusable buffer took **15.04 ms** including the sums. Summing each leaf separately took **7.25 ms** including 524,288 C calls. All three returned the same sums.

The partial integer sums combined exactly within range. Chunking can change floating-point results and can't satisfy an API that requires one pointer. Make `vector.to_array` explicit. Allow scoped chunk access for synchronous consumers that can process separate spans. Never let C retain a borrowed leaf.

### Hash collisions and duplicate keys need different rules

A [compressed hash-array mapped prefix tree (CHAMP)](https://ir.cwi.nl/pub/24029/24029B.pdf) uses a fragment of the hash to select a slot. Separate bitmaps identify entries and child nodes. Counting set bits below the slot locates it in packed storage. When two unequal keys select the same slot, descend until their hashes diverge or run out of bits. Collapse redundant singleton paths on deletion. Use the same machinery for sets without storing a value per key.

`flint/dict` used CHAMP in C until 0.24. It is now Flint: each branch holds an `Array` of 16 children, and entries are children too. That takes about 1.8 times the memory of packed slots for 200,000 integer keys. In return an edit of an unshared dictionary writes one slot in place instead of building a new branch, and equal dictionaries still have equal shapes.

We made 64 independent one-key replacements from one 65,536-entry [Immer dictionary](https://github.com/arximboldi/immer/blob/v0.8.1/immer/detail/hamts/champ.hpp). Keeping all branches added **58.5 KiB** to a 2.54 MiB tree. After dropping the base and 63 branches, the remaining branch occupied exactly the original tree's bytes.

**Unequal keys with identical hashes must coexist.** Compare keys inside a collision bucket. With 2,048 distinct integers and a deliberately constant hash, building the dictionary took 2,096,128 equality calls. Looking up one missing key took 2,048. With a multiplicative hash the counts were 1,056 and zero for the same miss. Both preserved earlier versions through replacements and deletions. Use seeded built-in hashing for untrusted inputs. A seed can't repair a custom constant hash. Don't promise constant worst-case lookup.

**Keys that become equal during conversion need an explicit conflict rule.** Like [Gleam's unordered dictionary](https://hexdocs.pm/gleam_stdlib/gleam/dict.html), `dict.from_list` keeps the last value for each key. `dict.merge` prefers the right dictionary. `dict.combine` calls the supplied function with the left value first. If you transform keys before insertion, sort the source or resolve duplicates explicitly when the result must be deterministic.

Test the same comparison function capturing 32 and 64. Keys 7 and 39 are distinct under integer equality and modulo 64 but equal modulo 32. When we reinserted both and let the last entry win, changing only the source hash seed made each value win 16 of 32 runs. Checking for duplicates detected all 32 conflicts. Use an [ordered map](https://ocaml.org/manual/5.3/api/Map.Make.html) or sort explicitly for reproducible compiler output.

### Validate the layout on real workloads

The native probes used [Immer 0.8.1](https://github.com/arximboldi/immer/tree/v0.8.1) with atomic reference counts and a counting heap, and section 23's C array with local counts. Timings are medians of 11 fresh processes per case after warmup, in shuffled order on one pinned Linux x86-64 CPU with GCC 14.2 `-O2`. They exclude setup, verification and final teardown. The implementations and reference-count policies differ, so the timings don't isolate layout alone. Storage figures exclude external version handles, allocator rounding and scratch buffers.

We checked every retained vector element, all dictionary branches, the C sums and tracked storage after teardown. Clang 19 matched the collection counts.

**Decision test:** compare a flat table and a hash trie on small compiler scopes, deep branching and repeated builds. Compare vectors with arrays on undo histories and C-heavy scans. Include reference-valued elements, cross-worker handoff, release latency and compiler cost before choosing defaults.
