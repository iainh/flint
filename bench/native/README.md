# Native release benchmarks

The self-hosted Flint compiler built the receipt in 154 ms versus 650 ms for the Zig bootstrap compiler. It also built the collection program in 159 ms versus 522 ms. **The bootstrap compiler produced the faster tax loop**: 31.3 ms versus 52.4 ms for 30 million calculations. The two compilers took about the same time to build the ten-module chain.

Zig produced the smallest stripped executables (4.4–5.2 KiB). OCaml used the least compiler memory (19.5–22.7 MiB). The self-hosted Flint compiler used 87.2–88.4 MiB and produced 131 KiB stripped executables across all five workloads.

The clearest opportunity for both Flint compilers is the collection workload. Flint programs took 23–24 ms and about 24.5 MiB, compared with 5.0 ms and 5.1 MiB for Zig. A useful follow-up would compare Flint lists with Flint arrays before attributing the gap to code generation.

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

## How the measurements work

On 31 December 2026, the Linux 6.1.190+ x86-64 host had two available Intel Xeon CPUs at 2.60 GHz and glibc 2.41. We tested Flint [2f443a3](https://github.com/iainh/flint/commit/2f443a3b40c8a2c0c325a8644b59a515949c4398). Both Flint compilers took the same `.fl` inputs and used Clang 19.1.7 at `-O2`. The projects fall below Flint’s 4 MiB ThinLTO threshold.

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
