# Native release benchmarks

**The Zig bootstrap compiler cut clean build time by 47–86% across the five workloads.** The biggest changes were the receipt (693 to 96 ms) and collection (574 to 90 ms). The self-hosted compiler cut stripped executable size from 131 KiB to 14.2–14.3 KiB, close to C++. Zig still produced the smallest executables.

The self-hosted tax loop fell from 55.9 to 34.4 ms, close to the bootstrap compiler’s 34.7 ms and C++’s 35.3 ms. Zig took 22.5 ms. Fibonacci fell from 49.1 to 31.3 ms with the bootstrap compiler and from 55.6 to 32.2 ms with the self-hosted compiler. Rust, Zig and C++ took 30.8–31.6 ms.

**Linked lists remain the largest execution and memory gap.** Flint took 24.9–26.2 ms and about 24.4 MiB for the collection workload. Zig took 5.1 ms and 5.1 MiB. A separate [Flint array probe](#scalar-array-reads-no-longer-allocate-a-result-per-element) took 6.8–6.9 ms and about 5 MiB. We kept the original list program in the chart.

Self-hosted build times rose 3–9% on four workloads. The bootstrap tax loop and both list programs took 5–8% longer to run. The baseline and new runs were separate: 17 of 25 non-Flint builds and 23 of 25 non-Flint execution medians also rose. These runs alone can’t isolate the cause of the smaller timing differences.

![Clean build time, compiler peak RSS, stripped size, execution time and program peak RSS for seven compilers and five workloads](comparison.png)

Read each column separately. Bars start at zero and use the largest value in that column for that metric. The [summary](summary.csv) includes the middle 50% of timing samples and both original and stripped sizes. The [raw data](samples.csv) includes round zero, which the [plot script](plot.py) excludes.

## What each program does

All programs read a decimal integer from standard input at runtime and print one result. The [driver](../native.py) reuses the [earlier comparison](../compare/method.md) for the first three workloads and adds C++, recursion and collections. It checks stdout and exit status before accepting a measurement.

| Workload | Input | Work |
|---|---:|---|
| Receipt | 12,345 | Calculate 13% tax with integer truncation, then format the tax and total. |
| 10 modules | 12,345 | Call through ten source modules adding 1 through 10. C++ uses ten headers in one translation unit. |
| Tax loop | 30,000,000 | Sum the tax on each index from 1 through the input, modulo 10,000 before calculating tax. The reference uses complete periods and a remainder. |
| Fibonacci | 35 | Evaluate both recursive branches without memoization. The reference uses an iterative recurrence. |
| Collection | 500,000 | Materialize `i % 1009` for zero-based indices, then fold in order using `(acc * 31 + x) % 1000003` from zero. |

The collection benchmark compares representations as well as compilers. Flint and OCaml prepend in descending order to build linked lists. Rust and C++ use vectors, Zig uses a single allocation and Roc appends to a `List`. The reference generates the sequence during the fold. All integer results fit the participating types. These are small native applications, not a measure of compiler throughput on large codebases.

## Which optimizations the workloads exercise

1. The self-hosted compiler separates runtime functions and data into linker sections. The linker drops unused sections from each executable. This applies the code elimination principle in [De Sutter et al., *Link-time binary rewriting techniques for program compaction*](https://doi.org/10.1145/1086642.1086645) using the existing linker.
2. The Zig bootstrap compiler checks every declaration but only sends reachable functions to LLVM for standalone release executables. It follows task dispatchers as well as direct calls. Libraries and C imports keep the full set because callers can enter from outside Flint. See [Lattner and Adve, *LLVM*](https://doi.org/10.1109/CGO.2004.1281665).
3. The self-hosted compiler tests the sign of a countdown once. When the counter starts nonnegative and falls by one to zero, the tax loop can use unsigned remainder. The accumulator still checks for overflow. See [Cousot and Cousot, *Abstract interpretation*](https://doi.org/10.1145/512950.512973) and [Ghodrat et al., *Optimizing control flow in loops using interval and dependence analysis*](https://doi.org/10.1007/s10617-009-9043-5).
4. Both compilers can avoid boxing the `Result` when a match immediately consumes a scalar `array.get`. They borrow the array when the caller still needs it. Managed elements and escaping results keep the ordinary representation. This specializes the producer-consumer idea from [Chen and Parreaux, *The Long Way to Deforestation*](https://doi.org/10.1145/3674634). The linked-list workload never calls `array.get`.
5. Both compilers inline two levels of small scalar functions with two recursive calls on the same path, including Fibonacci. The limit keeps the expanded tree to seven bodies. Flint keeps the original branches and evaluation order. See [Heldmann et al., *Speculative Recursion Unrolling*](https://doi.org/10.1007/978-3-032-07612-0_23).

## Scalar array reads no longer allocate a result per element

We ran a separate Flint probe with the same 500,000 values and fold as the collection workload. It allocates `array.new(n, 0)`, fills it from the last index down with `array.set_or_keep` and reads it from zero up with `let assert Ok(x) = array.get(a, i)`. All four executables printed `480877`.

| Compiler | Before | After | Peak RSS after |
|---|---:|---:|---:|
| Flint · Zig | 18.37 ms | 6.81 ms | 4.97 MiB |
| Flint · self | 18.33 ms | 6.89 ms | 4.96 MiB |

We shuffled the four executables each round and took medians over 21 rounds after one warm-up. Peak RSS stayed near 5 MiB because the old program freed each temporary result before the next read. In separate builds linked with `--wrap=malloc` against the same portable runtime, calls to `malloc` fell from 500,005 to five for both compilers. This counts direct calls from linked objects, excluding allocations inside shared libraries.

## How the measurements work

On 31 December 2026, the Linux 6.1.190+ x86-64 host had two available Intel Xeon CPUs at 2.60 GHz and glibc 2.41. We tested Flint with the five changes above against a baseline of `3818d01`. Both Flint compilers took the same `.fl` inputs and used Clang 19.1.7 at `-O2`. The projects fall below Flint’s 4 MiB ThinLTO threshold.

| Tool | Release command or settings |
|---|---|
| Flint · Zig | Zig 0.17.1 ReleaseFast bootstrap compiler, `flint build --release`, embedded runtime objects |
| Flint · self | Stage 2 built by stage 1, `front --build`, packaged `front-runtime.o` |
| Rust 1.85.1 | `rustc --edition=2021 -O`, no Cargo or external crates |
| Zig 0.17.1 | `zig build-exe -lc -OReleaseFast`, libc I/O, local project cache |
| OCaml 5.3.0 | `ocamlopt -O3`, classic backend without Flambda, modules in dependency order |
| Roc 0.1.0 | `roc build --opt=speed`, [basic-cli 0.29.0](../compare/roc.py), packages downloaded before timing, fresh compilation cache |
| C++20 | `clang++` 19.1.7 at `-O3`, system libstdc++ |

The driver shuffles all 35 combinations each round with seed 13 and runs them serially. Each clean build starts with fresh project files and no previous output. Installed toolchains, global Zig toolchain caches and filesystem pages may be warm. Build time includes compiler startup, native linking and exit, measured around GNU time. It excludes generating sources, installing tools, fetching packages and stripping. These commands use their normal release safety settings, including checked Flint integers and unchecked Zig ReleaseFast arithmetic.

GNU time `%M` measures the largest individual process peak, not the simultaneous sum of compiler and linker memory. Program RSS comes from a separate full-input run per build. All sizes count the executable alone. GNU strip 2.44 removes symbols uniformly before execution. Roc includes its static platform; shared libraries used by other executables do not count towards file size.

Each build runs checks with 1, 10,007 (17 for Fibonacci) and the full input, then five timed fresh processes on the full input. Timings include process launch, I/O, computation and exit. Startup dominates receipt and module-chain times. Treat small differences cautiously, particularly when the quartiles overlap. The chart reports medians of nine builds, nine program memory measurements and 45 execution times per combination.

## Reproduce the comparison

Install the tools above, Python 3, GNU time, GNU binutils and [Roc 0.1.0](https://github.com/roc-lang/roc/releases/tag/0.1.0). The first Roc run needs network access for its pinned dependencies. From the repository root:

```sh
zig build -Doptimize=ReleaseFast
export PATH="$PWD/zig-out/bin:$PWD/compiler/build:$PATH"
sh compiler/build-runtime.sh
(cd compiler && flint build --release && ./build/front --build)
mkdir -p build/native
python3 bench/native.py build/native/samples.csv
python3 bench/native/plot.py build/native
```

Use a new output path for each run. To regenerate just the published figure and summary, install Matplotlib (tested with 3.11.2) and run `python3 bench/native/plot.py`. No compilers are needed for that step.
