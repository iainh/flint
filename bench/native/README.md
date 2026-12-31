# Native release benchmarks

**Both Flint compilers led the tax loop and collection workloads.** The tax loop took 14.69 ms for the bootstrap compiler and 14.62 ms for self-hosted Flint. For comparison, Zig took 20.50 ms, Blood 34.74 ms and Go 52.33 ms. The collection took 3.22 and 3.33 ms for Flint, 5.01 ms for Zig, 5.06 ms for Blood and 6.14 ms for Go.

Go built all five programs in 147–215 ms and used 61–62 MiB of compiler memory. Blood took 797–824 ms and 177–178 MiB. Blood produced smaller stripped executables (117–119 KiB versus 1,577–1,585 KiB for Go). Both Flint compilers produced executables around 14.2 KiB. Zig produced the smallest files and OCaml used the least compiler memory on every workload.

Fibonacci remains a gap. C++, Zig and Rust took 27.88–28.39 ms, compared with 30.85 ms for self-hosted Flint and 33.28 ms for the bootstrap compiler. Their relative order can depend on code placement, as the [paired measurements](#three-follow-up-optimizations) show.

![Clean build time, compiler peak RSS, stripped size, execution time and program peak RSS for nine compilers and five workloads](comparison.png)

Read each column separately. Bars start at zero and use the largest value in that column for that metric. The [summary](summary.csv) includes the middle 50% of timing samples and both original and stripped sizes. The [raw data](samples.csv) includes round zero, which the [plot script](plot.py) excludes.

## What each program does

All programs read a decimal integer from standard input at runtime and print one result. The [driver](../native.py) reuses the [earlier comparison](../compare/method.md) for the first three workloads and adds C++, recursion and collections. It checks stdout and exit status before accepting a measurement.

| Workload | Input | Work |
|---|---:|---|
| Receipt | 12,345 | Calculate 13% tax with integer truncation, then format the tax and total. |
| 10 modules | 12,345 | Call through ten source modules adding 1 through 10. C++ uses ten headers in one translation unit. |
| Tax loop | 30,000,000 | Sum the tax on each index from 1 through the input, modulo 10,000 before calculating tax. The reference uses complete periods and a remainder. |
| Fibonacci | 35 | Evaluate both recursive branches without memoization. The reference uses an iterative recurrence. |
| Collection | 500,000 | Generate `i % 1009` for zero-based indices, then fold in order using `(acc * 31 + x) % 1000003` from zero. |

The collection benchmark compares representations as well as compilers. The Flint and OCaml sources prepend in descending order to build linked lists. Both Flint compilers now eliminate this particular list. Rust, Blood and C++ use vectors, Go fills a slice, Zig uses a single allocation and Roc appends to a `List`. The reference generates the sequence during the fold. All integer results fit the participating types. These are small native applications, not a measure of compiler throughput on large codebases.

## Three follow-up optimizations

1. Both compilers split eligible countdown sums into descending runs. They compute the remainder once per run, then decrement it. The final run stops at one because the zero case returns the accumulator. The compiler bounds every intermediate result and checks that the count and starting sum make overflow impossible. Otherwise it runs the original checked code. This adapts [Sheldon et al., *Strength Reduction of Integer Division and Modulo Operations*](https://doi.org/10.1007/3-540-35767-X_17) and [Verloop et al., *Modulo in high-performance code*](https://doi.org/10.1145/3652561.3652573).
2. The bootstrap compiler borrows intermediate fields while the parent remains live on every path. The self-hosted compiler borrows a match subject when the original binding stays live or the string is immortal. Escaping tails still get their own reference. See [Ullrich and de Moura, *Counting Immutable Beans*](https://doi.org/10.1145/3412932.3412935) and [Lorenzen and Leijen, *Reference Counting with Frame Limited Reuse*](https://doi.org/10.1145/3547634).
3. The bootstrap compiler now packages runtime functions and data in separate sections, as the self-hosted compiler already did. The linker can discard unused functions even when the application uses another function in the same C file. See [De Sutter et al., *Link-time binary rewriting techniques for program compaction*](https://doi.org/10.1145/1086642.1086645).

The stripped bootstrap collection executable shrank from 42.5 to 14.24 KiB. The other four shrank from 38.5 to about 14.2 KiB. In 31 shuffled rounds against the preceding builds, the tax loop fell from 34.03 to 15.71 ms for the bootstrap compiler and from 34.00 to 15.69 ms for self-hosted Flint. The [filter probe](#separate-probes-measure-the-other-collection-changes) measures borrowing separately.

The smaller runtime also moved the bootstrap Fibonacci function. In the paired runs, bootstrap Fibonacci rose from 29.50 to 33.80 ms while self-hosted Flint stayed at 31.45 ms. Relinking the same new objects with 0, 16, 32 or 48 bytes of padding before the program code gave medians of 31.24, 26.82, 25.80 and 25.84 ms over another 31 rounds. This confirms sensitivity to layout on this CPU. The chart uses the default linker layout for every benchmark.

## Fusion eliminates the list in the collection workload

1. Both compilers recognize a recursive countdown that prepends to an initially empty list and feeds a known `list.fold` directly. They generate values in fold order only when they can prove the expression terminates without effects or traps. Negative counts keep the original recursion. See [Chen and Parreaux, *The Long Way to Deforestation*, §2.3](https://arxiv.org/abs/2410.02232).
2. When an eligible integer expression might trap or perform I/O, the compilers finish generating values before evaluating the seed. The bootstrap compiler packs 16 integers per full block. The self-hosted compiler fills arrays of up to 512 words. Both read the blocks in the opposite order to construction. See [Shao, Reppy and Appel, *Unrolling Lists*](https://www.cs.princeton.edu/~appel/papers/unrolling-lists.pdf).
3. Dictionaries and sets use 16-way branches with separate bitmaps for entries and children. The runtime omits the common set payload from inline entries, keeps collision chains and preserves the previous traversal order. See [Steindorfer and Vinju, *Optimizing Hash-Array Mapped Tries*](https://doi.org/10.1145/2814270.2814312).
4. Reverse and filter relink cells only while they have a single owner. Reverse copies the whole suffix after the first shared cell, since another list can reach its children even when their individual reference counts are one. See [Reinking et al., *Perceus*](https://doi.org/10.1145/3453483.3454032).
5. Map and filter append to a private output chain as callbacks run from left to right. The callback never sees the incomplete list. This adapts destination passing from [Allain et al., *Tail Modulo Cons, OCaml, and Relational Separation Logic*](https://doi.org/10.1145/3704915).

## Separate probes measure the other collection changes

The collection workload exercises fusion. To measure the other paths before the three follow-up optimizations, we varied the Flint program and compared each compiler with its previous build. Each cell shows the median time before and after the change in milliseconds. We shuffled executables each round and discarded one warm-up before 11 measured rounds. Every pair printed the same answer.

| Probe | Flint · Zig (ms) | Flint · self (ms) | Direct `malloc` calls before → after |
|---|---:|---:|---:|
| Original countdown and fold | 24.13 → 3.53 | 24.60 → 3.55 | 500,004 → 4 |
| Packed countdown and fold | 23.45 → 5.99 | 24.48 → 6.44 | 500,004 → 31,254 (Zig) or 1,958 (self) |
| Reverse exclusive list | 27.69 → 24.05 | 27.69 → 23.28 | 1,000,004 → 500,004 |
| Reverse and also fold the original | 57.67 → 50.98 | 58.01 → 51.15 | 1,000,004 → 1,000,004 |
| Map | 44.98 → 32.51 | 43.50 → 33.93 | 1,125,004 → 1,000,005 |
| Filter | 30.57 → 33.18 | 30.23 → 30.18 | 1,000,500 → 500,005 |
| Dictionary insert and lookup | 38.80 → 35.23 | 58.62 → 41.29 | 537,238 → 278,742 |

Each list probe starts with 500,000 elements and ends with the same rolling checksum calculation. The packed variant generates `n + 1`, which can overflow for other inputs. Map adds one. Filter keeps even values and binds the result before folding so existing filter/fold fusion cannot remove it. The dictionary probe inserts keys from 30,000 down to one with values `key + 1`, then sums all lookups. It checks the result against 450,045,000.

We linked each compiler’s output to its matching portable runtime. We counted direct allocations separately with `--wrap=malloc`, excluding calls inside shared libraries. The shared reverse still needs an independent copy. Reuse avoids allocations only when no other owner can see the mutation.

**Borrowing erased the bootstrap filter regression.** We reran the materialized filter with all six executables in shuffled order for one warm-up and 31 measured rounds. The table shows medians. Each executable produced the same output on 14 inputs, including `419679` for 500,000 elements.

| Filter | Original | Cell reuse and destination passing | With borrowing | Time saved vs. reuse alone |
|---|---:|---:|---:|---:|
| Flint · Zig | 27.03 ms | 30.19 ms | 24.45 ms | 19.0% |
| Flint · self | 27.75 ms | 26.16 ms | 24.01 ms | 8.2% |

## Earlier compiler optimizations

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

On 31 December 2026, the Linux 6.1.190+ x86-64 host had two available Intel Xeon CPUs at 2.60 GHz and glibc 2.41. The baseline for the collection changes was `391693e`. Both Flint compilers took the same `.fl` inputs and used Clang 19.1.7 at `-O2`. The projects fall below Flint’s 4 MiB ThinLTO threshold.

| Tool | Release command or settings |
|---|---|
| Flint · Zig | Zig 0.17.1 ReleaseFast bootstrap compiler, `flint build --release`, embedded runtime objects |
| Flint · self | Stage 2 built by stage 1, `front --build`, packaged `front-runtime.o` |
| Rust 1.85.1 | `rustc --edition=2021 -O`, no Cargo or external crates |
| Zig 0.17.1 | `zig build-exe -lc -OReleaseFast`, libc I/O, local project cache |
| OCaml 5.3.0 | `ocamlopt -O3`, classic backend without Flambda, modules in dependency order |
| Roc 0.1.0 | `roc build --opt=speed`, [basic-cli 0.29.0](../compare/roc.py), packages downloaded before timing, fresh compilation cache |
| C++20 | `clang++` 19.1.7 at `-O3`, system libstdc++ |
| [Blood 0.0.28](https://github.com/anomalyco/blood/releases/tag/v0.0.28) | `blood build --offline --release --opt 3`, bundled `std-store`, fresh `BLOOD_CACHE_DIR` per project |
| Go 1.27.5 | `go build -buildvcs=false`, ten packages for the chain, no third-party dependencies |

The driver shuffles all 45 combinations each round with seed 13 and runs them serially. Each clean build starts with fresh project files and no previous output. Each Go build gets a fresh copy of a cache seeded with `go build fmt`, so it compiles all application packages without rebuilding the standard library. Installed toolchains, global Zig toolchain caches and filesystem pages may be warm. Build time includes compiler startup, native linking and exit, measured around GNU time. It excludes generating sources, preparing caches, installing tools, fetching packages and stripping. These commands use their normal release safety settings, including checked Flint integers and unchecked Zig ReleaseFast arithmetic.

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
