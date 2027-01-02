# Flint

**Flint is Gleam compiled to native executables.** You write Gleam's syntax and types in `.fl` files, and Flint builds small native programs for Linux and Windows that call C directly, with no virtual machine or garbage collector.

```flint
import flint/int
import flint/io
import flint/list

type Item {
  Item(name: String, cents: Int)
}

fn total(items: List(Item)) -> Int {
  items
    |> list.map(fn(item) { item.cents })
    |> list.fold(0, fn(sum, cents) { sum + cents })
}

pub fn main() {
  let basket = [Item("bread", 350), Item("cheese", 725)]
  io.println("Total: " <> int.to_string(total(basket)) <> " cents")
}
```

Flint is an early, independent project. It aims for four things: Gleam's syntax, native binaries, direct C interoperability and very fast builds. Version 0.24.0 is the current release.

## The language design comes from Gleam

Everything that makes Flint pleasant to write was designed by [Louis Pilfold and the Gleam contributors](https://gleam.run/). That includes the syntax, custom types and pattern matching, pipelines, `use` expressions, type inference, the error-handling style and the standard library's API. Flint follows [Gleam's standard library](https://hexdocs.pm/gleam_stdlib/1.3.2/) for its `flint/` modules and tests both compilers against the [Gleam language tour](GLEAM_COMPATIBILITY.md). If you like how Flint reads, thank the Gleam team.

Flint is not affiliated with or endorsed by the Gleam project. Please report Flint problems here, not to Gleam.

## The shortcomings are ours

Where Flint differs from Gleam, or falls short, the responsibility is ours alone. Today:

- Flint is pre-1.0. The language, standard library and command line still change between releases.
- `Int` is a signed 64-bit integer that traps on overflow, unlike Gleam's arbitrary-precision integers on Erlang.
- There are no Erlang or JavaScript targets, and Erlang or JavaScript externals are rejected. Flint rejects the two tour lessons that need them.
- Flint runs on x86-64 and ARM64 Linux with glibc, and on Windows 10 and 11. There is no macOS support.
- There is no package manager for Flint libraries. Projects can build and link C code, but can't depend on other Flint packages.
- Moving the standard library from C into Flint in 0.24 made small clean builds 6 to 45 ms slower, integer formatting 5 to 10 times slower and some byte scans slower than the C they replaced. The [roadmap](ROADMAP.md#after-024--make-the-flint-that-replaced-c-fast) plans the fixes.
- Go and Rust still run the access-log and cache benchmarks below faster than Flint.

## Benchmarks are a work in progress

**We want Flint to build as fast as any native compiler and run close to C.** The chart shows where 0.24.0 stands against eight other compilers on seven small programs. Treat it as a progress report, not a verdict: these are small applications on one machine, not large codebases.

![Clean build time, compiler memory, executable size, execution time and program memory for nine compilers and seven workloads](bench/native/comparison.png)

| Measure | Flint, bootstrap / self-hosted | Fastest or smallest of the rest |
|---|---:|---:|
| Median clean release build | 79 / 90 ms | Zig 84 ms, OCaml 104 ms, Go 153 ms |
| Compiler peak memory | 37 / 37 MiB | OCaml 21 MiB, Go 61 MiB |
| Tax loop run time | 14.0 / 13.7 ms | Zig 19.1 ms |
| Recursive Fibonacci run time | 20.4 / 21.7 ms | Zig 21.7 ms, Rust 21.9 ms |
| Access logs run time | 28.2 / 29.7 ms | Go 15.2 ms |
| LRU cache run time | 34.7 / 33.2 ms | Rust 22.7 ms |
| Stripped executable | 14.3–18.3 KiB | Zig 4.5 KiB, C++ 14.2 KiB |

Flint leads clean builds of four programs and run time of four. It trails on access-log parsing, cache simulation and executable size. The [full comparison](bench/native/README.md) explains each workload, the versions and settings of every compiler, how we measured and how Flint changed since the previous run.

## Get started

On x86-64 Linux, put the [released `flint` binary](https://github.com/iainh/flint/releases/latest) on your `PATH`, and install a C compiler available as `cc`, the libc development files and Clang 15 or later for release builds. Then:

```sh
flint new hello
cd hello
flint run
```

Expect `Hello, world!`. For ARM64 Linux, Windows and building from source, see [Using Flint](USING_FLINT.md).

## Learn more

- [Writing Flint](WRITING_FLINT.md) walks through building a command-line program.
- [Using Flint](USING_FLINT.md) covers the command line, C interoperability, concurrency, editor setup, both compilers and running the tests.
- [Gleam compatibility](GLEAM_COMPATIBILITY.md) lists what matches Gleam and what doesn't.
- [Lint rules](LINT.md) explains each `flint lint` check.
- The [roadmap](ROADMAP.md) tracks what each release delivered and what comes next.
- The [design](DESIGN.md) and [proposals](proposals/) record the longer-term plans and the research behind them.

## Licence

Flint uses the [Apache License 2.0 with LLVM Exceptions](LICENSE) (`Apache-2.0 WITH LLVM-exception`).
