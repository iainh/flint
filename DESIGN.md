# Flint language and compiler design

Flint has four goals: **Gleam syntax, native binaries, excellent C interoperability (FFI) and very fast builds**.

Sections 1–10 contain the [original proposal](https://ampcode.com/threads/T-01a2bf2e-eb34-759e-9f26-de2c5760bf26). [Section 11](#11-lessons-from-ocaml-and-oxcaml) adds findings from OCaml and OxCaml. [Section 12](#12-memory-management-for-flint) compares five memory models and recommends a first prototype. [Section 13](#13-compiler-architecture) describes incremental compilation, native code generation and [linker benchmarks](#how-mold-lld-and-gnu-ld-compare). [Section 14](#14-intermediate-representation) describes how to verify control flow and ownership before generating code. [Section 15](#15-type-system) proposes rules for type inference and scoped resources. [Section 16](#16-traits-interfaces-and-effects) compares traits, explicit interfaces and checked service requirements.

The language rules, memory model, compiler architecture and milestones are proposals, not settled decisions. The code and commands illustrate how Flint could work. Section 1 reports results from other projects. Sections 6 and 11–16 record experiments with existing tools, libraries and small prototypes. Section 7 gives proposed targets and sample timing reports. **None of these figures measure Flint.**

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
| Explicit public function signatures | Required |
| Private function signatures | Inferred where possible |

Requiring public function signatures is one deliberate departure from Gleam.

Consider:

```gleam
pub fn calculate_tax(amount: Int) -> Int {
  amount * 13 / 100
}
```

A compiler can understand the interface of this function without reading its implementation. It can type-check callers concurrently with the implementation.

Changing `13` to `15` does not require callers to be type-checked again.

That one constraint simplifies parallel compilation, incremental compilation, documentation generation and editor tooling.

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
| Read [`sqlite3_column_text`](https://www.sqlite.org/c3ref/column_blob.html) | Copy into an owned string. A future zero-copy view must prevent stepping, resetting, finalizing or incompatible conversions while the view is live. |
| [Bind input text](https://www.sqlite.org/c3ref/bind_blob.html) | Start with `SQLITE_TRANSIENT`. `SQLITE_STATIC` requires stable storage until the parameter is rebound or the statement is finalized. [Reset keeps bindings](https://www.sqlite.org/c3ref/reset.html). |
| Let C retain a callback | Require an owned registration, a matching release and a rule for calls already in flight. Reject scoped captures. Keep unknown contracts unsafe. |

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

Build one Zig frontend that checks declarations independently. Give both backends the same typed functions with explicit ownership operations. Emit x86-64 machine code directly for development and use LLVM for optimized releases. Start with ordinary ELF objects and a conventional linker so Flint can use existing C libraries from the first prototype.

The test case is `calculate_tax` from section 5. Change the rate from 13% to 15%. The next launch should print 30 instead of 26 for an input of 200, without rechecking or regenerating the caller. **Under 10 ms from edit to executable is the target**, including the time to publish a runnable file.

### What makes a caller reusable

Derive public interfaces from explicit signatures. Callers can start checking as soon as the compiler resolves a declaration. A body that returns a `String` where it promised an `Int` fails the build in the callee. For private functions, infer signatures together for each mutually recursive group, then publish each signature separately.

As the OCaml experiment in section 11 showed, a stable signature alone doesn't protect the caller's machine code. In development, disable inlining and constant folding across independently cached functions, even within a module. If a caller embeds a constant, record its value as a dependency. For release builds, track any bodies the optimizer reads or rebuild the whole optimization unit.

| What a consumer reads | Example edit | What must change |
|---|---|---|
| Source contract: types, labels, constructors and scope promises | Add a constructor | Recheck affected matches for exhaustiveness, even if they never named the new case. |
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

The divisor here is a non-zero constant. Define division by zero and the minimum signed integer divided by −1 before lowering general division. Both backends must agree on results and traps. The arithmetic rules remain proposals.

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

### What the prototype must demonstrate

| Stage | Acceptance test |
|---|---|
| Clean compiler | Compile two modules to ordinary objects and call them from C. Check signed boundaries, spills, nested calls, stack alignment and backtraces. |
| Incremental frontend with full links | Replay edits, reversions, errors, deletions, layout changes and restarts. Compare diagnostics, locations and behaviour with clean builds. A rate edit must leave the caller's checked result and code untouched. |
| SQLite application | Import real headers and call both ways. Exercise closures, `Result` and failures during prepare, bind and step. Close each acquired handle once. |
| Incremental executable | Alternate edits, grow bodies, remove symbols, interrupt writes and launch concurrent readers. Compare with fresh links and check debug locations and unwinding. |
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
| `call`, `call_closure`, `call_c` | Record the signature and passing modes. Preserve the order of observable effects. |
| `jump`, `branch`, `switch_variant`, `return`, `trap` | Check arguments on every edge. Only the matching edge may inspect a variant's payload. |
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

Measure argument counts and peak storage in wide functions before adding implicit cross-block ownership. Defer destructive reuse until the rules work without it. Only overwrite compatible storage after proving exclusivity for that node, and never expose a partially built value.

### Cleanup can fail after consuming a handle

In a SQLite wrapper, acquire a cleanup obligation only when preparation succeeds and yields a non-null statement. Route every subsequent success and recoverable error through a common block:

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
2. Require complete public signatures as proposed in section 5. Treat declared type variables as rigid inside the body. `pub fn id(x: a) -> a { x + 1 }` cannot silently specialize `a` to `Int`. Instantiate fresh flexible variables at call sites.
3. Give private recursive functions provisional monomorphic signatures. Infer the group together, then generalize only variables that aren't free in the surrounding environment. Keep recursive calls at one instantiation initially and diagnose unsupported polymorphic recursion.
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
| Scoped provider | The callback receives a fresh loan that must stay inside its scope. | Own cleanup and prevent the loan from leaving through a result or side effect. |
| Independent result | The caller may keep the result after the resource closes. | Return a value with no hidden dependency on the borrowed input. |

In section 3's `find_user`, `with_statement` borrows the outer connection. The continuation passed to `result.try` captures the statement, so `result.try` also needs a non-escaping callback contract. `query_string` must return an owned copy. The `use` syntax alone guarantees none of this. A wrapper that stores a callback it promised not to retain should fail in its own body.

A SQLite column view can expire while its statement remains live. Start by copying text. A zero-copy API would need to prevent stepping, resetting, finalizing and incompatible conversions through every alias while a view survives. Keep raw C imports unsafe until a wrapper enforces reviewed contracts for lifetime, nullability, retention and invalidation.

### Export checked contracts and keep the solver local

Publish type schemes, labels, visibility, constructor sets and checked lifetime contracts per declaration. Normalize type variables by binding position so renaming `a` to `item` doesn't invalidate callers. Store layout and ABI facts separately. Don't persist unification variables or scope identities from individual calls.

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
| A hash table | Accept a `Key(a)` record containing `equal` and `hash` at construction. Keep it inside the opaque table for every operation. Equal keys must hash alike and both operations must stay stable. The types alone can't prove either law. |
| Combining tables | Reinsert entries under the destination's policy and define which value wins if two keys become equal. `Table(User)` alone doesn't establish that two tables agree. Use distinct opaque wrappers if mixing must fail at compile time. |
| A canonical operation across libraries | Consider a trait when callers repeatedly pass the same implementation. Keep an explicit alternative for local policies. |

In OCaml 5.3.0 we applied [`Set.Make`](https://ocaml.org/manual/5.3/api/Set.Make.html) to two ordering modules. The same users produced a set of size one by ID and two by name. The compiler rejected `Ids.union ids names` because `Set.Make(ById).t` and `Set.Make(ByName).t` are distinct types. A record of functions alone doesn't give that guarantee.

### Implementation choice and dispatch are separate decisions

A trait bound such as `a: Eq` lets generic code demand an operation for a type. A record such as `Clock(hour: fn() -> Int)` carries a particular implementation and its state. A caller can pass two clocks of the same type. Any package can construct an adapter for a public record without adding methods to another package's type. [Go's structural interfaces](https://go.dev/ref/spec#Interface_types) also allow independent implementations, but Flint would need rules for matching method sets in a language built around module functions.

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
pub type Clock { Clock(hour: fn() -> Int) }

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

### `map` tests whether effect polymorphism is worth adding

Initially, let `map` accept an ordinary callback with no hidden service arguments. For example, `list.map([1, 2], fn(x) { x + c.hour() })` captures a particular clock. If the callback captures a borrowed clock, `map` needs a non-escaping callback contract.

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

Keep service calls synchronous. Use `Result` for recoverable errors and [explicit cleanup paths](#cleanup-can-fail-after-consuming-a-handle) for structured cancellation. Don't suspend or unwind through arbitrary C frames. A task must receive providers it can safely use on its worker, even when its parent waits for it.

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
