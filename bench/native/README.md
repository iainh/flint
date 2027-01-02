# Native release benchmarks

**Flint 0.24.0 had the fastest tax loop and collection programs, but four clean builds take 27–45 ms longer than in 0.19.6.** Fibonacci finished level with Zig and Rust. Go still led access logs at 15.19 ms, against 28.19 ms for bootstrap Flint and 29.72 ms for self-hosted Flint. Rust led the cache simulation at 22.72 ms, against 34.73 and 33.16 ms.

Bootstrap Flint had the shortest clean build on four workloads and OCaml on the other three. The median of the seven build medians was 79.05 ms for bootstrap Flint, 84.40 ms for Zig, 89.77 ms for self-hosted Flint and 104.45 ms for OCaml. Both Flint compilers used less peak memory than Go on all seven builds. Workload medians ranged from 36.8 to 37.8 MiB for Flint, 60.7 to 61.4 MiB for Go and 19.6 to 22.7 MiB for OCaml.

The other languages use the same versions as in the 31 December run, yet most of their times fell by 10–30%, which points to a faster host. Use the [paired measurements](#changes-since-flint-0196) to compare Flint releases, not the two charts.

The chart uses the optional `flint-llvm` helper for both Flint compilers and selective library loading for self-hosted Flint. The [earlier experiments](#compiler-experiments) separate these effects and compare alternative linker settings.

![Clean build time, compiler peak RSS, stripped size, execution time and program peak RSS for nine compilers and seven workloads](comparison.png)

Read each column separately. Bars start at zero and use the largest value in that column for that metric. The [summary](summary.csv) includes the middle 50% of timing samples and both original and stripped sizes. The [raw data](samples.csv) includes round zero, which the [plot script](plot.py) excludes.

## What each program does

All programs read standard input at runtime. The [driver](../native.py) checks stdout and exit status against a Python reference before accepting a measurement. Access logs arrive as records. The other programs read a decimal integer.

| Workload | Input | Work |
|---|---:|---|
| Receipt | 12,345 | Calculate 13% tax with integer truncation, then format the tax and total. |
| 10 modules | 12,345 | Call through ten source modules adding 1 through 10. C++ uses ten headers in one translation unit. |
| Tax loop | 30,000,000 | Sum the tax on each index from 1 through the input, modulo 10,000 before calculating tax. The reference uses complete periods and a remainder. |
| Fibonacci | 35 | Evaluate both recursive branches without memoization. The reference uses an iterative recurrence. |
| Collection | 500,000 | Generate `i % 1009` for zero-based indices, then fold in order using `(acc * 31 + x) % 1000003` from zero. |
| [Access logs](../compare/logs.py) | 250,000 records | Parse service names, HTTP statuses and response sizes. Count errors (400 and above), sum bytes and compute an order-sensitive checksum. |
| [LRU cache](../compare/cache_sim.py) | 2,000,000 accesses | Update a two-way write-back cache with 256 sets. Count hits, misses, evictions and dirty writebacks. |

The log input contains 4,346,955 bytes of well-formed ASCII, including statuses 399 and 400, empty responses and byte counts above 32 bits. The driver generates it outside the timer. Timing includes pipe transfer and parsing. Blood and Roc buffer the whole stream. The others process lines. The reference splits fields and converts them to integers independently. The checksum includes service name length, which distinguishes the six services.

The cache trace mixes three accesses to a hot region of 384 lines with one access across 8,192 lines. Each program generates the same trace, promotes hits and replaces the least recently used line on a full-set miss. It counts dirty evictions without flushing at exit. The reference tracks full addresses in ordered dictionaries rather than packed tags. This measures indexed updates and branch behaviour, not hardware cache latency.

The collection benchmark compares representations as well as compilers. The Flint and OCaml sources prepend in descending order to build linked lists. Both Flint compilers now eliminate this particular list. Rust, Blood and C++ use vectors, Go fills a slice, Zig uses a single allocation and Roc appends to a `List`. The reference generates the sequence during the fold. All integer results fit the participating types. These are small native applications, not a measure of compiler throughput on large codebases.

## Changes since Flint 0.19.6

Access logs and the cache simulation run 6–14% faster, while every workload except access logs builds more slowly with both compilers. We built and ran each program with 0.19.6 (`1b07ca7`, the previous chart) and 0.24.0 in one session. The [samples](flint-0.24.csv) hold one warm-up and 15 measured rounds, shuffled with seed 24. Each cell shows medians in milliseconds, before → after.

| Workload | Build, Flint · Zig | Build, Flint · self | Run, Flint · Zig | Run, Flint · self |
|---|---:|---:|---:|---:|
| Receipt | 66.13 → 72.64 | 71.67 → 85.53 | 0.71 → 0.74 | 0.74 → 0.73 |
| 10 modules | 44.52 → 74.66 | 43.65 → 87.16 | 0.75 → 0.72 | 0.74 → 0.73 |
| Tax loop | 54.50 → 81.75 | 55.50 → 98.13 | 13.45 → 13.54 | 13.83 → 13.74 |
| Fibonacci | 43.46 → 74.85 | 42.14 → 84.40 | 23.90 → 21.28 | 21.98 → 22.21 |
| Collection | 71.55 → 80.12 | 74.21 → 94.13 | 3.11 → 3.09 | 3.07 → 3.05 |
| Access logs | 88.98 → 73.41 | 83.69 → 84.47 | 31.36 → 28.52 | 31.74 → 29.81 |
| LRU cache | 53.82 → 85.98 | 55.44 → 100.67 | 38.95 → 35.38 | 39.71 → 34.20 |

**Small builds are slower because each one now compiles integer parsing and printing.** Version 0.19.6 linked both from the precompiled C runtime. Version 0.24.0 writes them in Flint, so they pass through the compiler and LLVM with the program. For Fibonacci, the LLVM IR grew from 232 to 849 lines with the bootstrap compiler and from 253 to 987 with self-hosted Flint. Over 11 builds, the `flint-llvm` step rose from 15.8 to 33.4 ms and from 16.2 to 39.0 ms. The rest of the build, which includes the front end and linking, rose by 14 and 22 ms. We did not divide that part further.

Stripped executables that were about 14.3 KiB are now about 18.3 KiB, except the bootstrap build of the ten-module program, which stayed at 14.3 KiB. Peak memory changed by less than 3% for compilers and programs.

## Faster line input and byte scans

These measurements compare 0.19.6 with the build before it. The same access-log source took 30% less time with the bootstrap compiler and 60% less with self-hosted Flint. On 10,007 records, Valgrind counted 56 heap allocations per program, down from 30,035. These [paired samples](byte-scans.csv) compare both builds in the same session, with one warm-up and 15 measured rounds shuffled with seed 51. Each process read from a pipe and checked its answer against the same expected output.

| Work per process | Flint · Zig (ms, before → after) | Flint · self (ms, before → after) |
|---|---:|---:|
| Process 250,000 access records | 49.37 → 34.40 | 89.09 → 35.74 |
| Parse 18,000 JSON objects and check a field | 48.47 → 46.66 | 88.99 → 51.36 |
| Percent-decode 30,000 URIs | 24.02 → 22.07 | 39.95 → 22.70 |
| Scan 12,000 source lines | 18.98 → 17.59 | 25.04 → 17.63 |
| Decode 24,000 editor paths | 49.95 → 34.55 | 62.24 → 35.53 |
| Parse 18,000 manifests | 40.81 → 34.04 | 42.47 → 34.12 |
| Decode 12,000 escaped string literals | 23.15 → 7.98 | 34.05 → 8.86 |

Only the access-log program reads a stream of distinct records. Each other probe reads one example and repeats the operation in memory. The editor path, manifest and literal probes include changes to the Flint source: their loops use `bytes.get_or` with −1, outside the byte range, instead of allocating a `Result` at each position. The same change applies to language server headers, manifest comments and LLVM escaping. The table measures the combined changes, not the contribution of each optimization.

1. Self-hosted Flint borrows a byte buffer only when the owner survives evaluation of **all** arguments. This avoids reference-count updates inside loops. See [Ullrich and de Moura, *Counting Immutable Beans*](https://doi.org/10.1145/3412932.3412935).
2. Both compilers expose byte reads and ASCII word scans to LLVM for inlining. An unsigned comparison rejects negative offsets and offsets past the last byte before the load. See [Peyton Jones and Santos, *A Transformation-Based Optimiser for Haskell*](https://doi.org/10.1016/S0167-6423(97)00029-4).
3. On glibc, the runtime scans the existing standard input buffer for a newline with `memchr`. It shares the stream cursor with binary reads. `getline` handles refills, split records, unterminated lines and other C libraries. Compare [Ellmann and Neumann, *One Pass to Parse Them All*](https://www.vldb.org/pvldb/vol19/p3579-ellmann.pdf).
4. For eligible immediate matches on `io.read_line()`, a private worker returns the tag in the low bit of the aligned string pointer. A stored or escaping `Result` keeps its ordinary representation. This adapts the worker/wrapper approach in [Baker-Finch et al., *Constructed Product Result Analysis for Haskell*](https://doi.org/10.1017/S0956796803004751).
5. The stream retains one 1 KiB slot. It reuses the bytes only when no client still owns the string. Long lines and reads while the slot is shared get independent storage. See [Reinking et al., *Perceus*](https://doi.org/10.1145/3453483.3454032).

## Compiler experiments

These measurements predate the chart. We adopted the static helper and selective library loading, and left function alignment and the final linker unchanged.

| Compiler and configuration | Build time (ms) | Peak compiler RSS (MiB) |
|---|---:|---:|
| Bootstrap with Clang | 79.45 | 88.3–89.9 |
| Bootstrap with LLVM helper | 66.77 | 37.6–38.8 |
| Self-hosted with Clang | 154.67 | 87.1–88.8 |
| Self-hosted with LLVM helper | 125.77 | 37.8–39.1 |
| Self-hosted with selective loading | 101.29 | 87.1–88.7 |
| Self-hosted with both | 64.00 | 37.6–38.8 |

Build time is the median of seven workload medians. RSS is the range of workload medians. Go used 60.5–62.2 MiB in the separate nine-compiler run. This measures the largest process, including external tools, rather than total simultaneous memory. The comparison does not establish a memory bound for large projects or ThinLTO.

1. **Compiler memory.** A fresh x86-64 helper linked statically to LLVM 19 read the same IR, ran `default<O2>` through `LLVMRunPasses` and emitted a PIC object. The bootstrap kept its linker and the self-hosted prototype used `cc` for the final link. Median build time fell 10–22% across all 14 pairs. The helper adds 38.5 MiB to the toolchain. Linking the same helper dynamically reduced it to 14.3 KiB but raised peak RSS to 63.8–65.7 MiB in five measured builds per cell, above Go. See [Lattner and Adve, *LLVM*](https://doi.org/10.1109/CGO.2004.1281665) and the [LLVM pass builder API](https://llvm.org/doxygen/group__LLVMCCoreNewPM.html).
2. **Self-hosted build time.** A stage 2 prototype followed transitive standard library imports instead of loading all 26 source modules. It kept builtins, I/O and all project modules. This alone saved 17–49% per workload. Combined with the static helper it saved 35–67%. The integrated loader also checks for implicit bit-array dependencies, restores declaration order and keeps the editor’s full index. The previous and current compilers emitted identical LLVM IR for the updated compiler sources. Compare [Cariappa, *On-Demand Parsing in Clang*](https://compiler-research.org/assets/presentations/VipulCariappa-CRCon26-OnDemandParsingInClang.pdf), which defers individual definitions rather than modules.
3. **Function alignment.** Asking LLVM to align every function to 32 bytes (`-mllvm -align-all-functions=5`) cut Fibonacci from 35.01 to 30.81 ms for the bootstrap compiler and 32.87 to 29.30 ms for self-hosted Flint. Bootstrap cache simulation rose from 46.30 to 48.19 ms. Test selective alignment before changing defaults. [Curtsinger and Berger, *STABILIZER*](https://doi.org/10.1145/2451116.2451141) explain why a single layout can mislead. [Intel's branch alignment guidance](https://www.intel.com/content/www/us/en/developer/articles/technical/software-security-guidance/best-practices/mitigation-strategies-jcc-microcode.html) describes one possible mechanism, not a diagnosis of this CPU.
4. **Executable size.** Switching the final link to LLD 19 (`-fuse-ld=lld`) reduced stripped size by 25–38%, to 9.1–11.9 KiB, with no change to application sources. Bootstrap build times rose 4–11%. Keep it optional. See [LLVM's ELF segment layout discussion](https://reviews.llvm.org/D67481) and [Fangrui Song's section layout examples](https://maskray.me/blog/exploring-the-section-layout-in-linker-output).

The [experiment table](experiments.csv) records seven clean builds and 21 fresh executions per configuration after one warm-up each. We shuffled configurations within rounds with seed 30. Each build checked the full result. Warm-ups also checked both smaller inputs. `base` uses Clang and eager loading, `direct` the static helper, `lazy` selective loading, `both` their combination, `align` 32-byte alignment and `lld` the alternative linker. `identical` compares the last stripped binary with its matching baseline. Timing differences between identical binaries reflect measurement variation.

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

On 2 January 2027, the Linux 6.1.190+ x86-64 host had an Intel Xeon at 2.60 GHz and glibc 2.41. `taskset` limited the driver, compilers and programs to the two hardware threads of one core. The 31 December host also offered two CPUs. The baseline for the collection changes was `391693e`. Both Flint compilers took the same `.fl` inputs and used `flint-llvm` with LLVM 19.1.7 at `-O2`. The projects fall below Flint’s 4 MiB ThinLTO threshold.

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

The driver shuffles all 63 combinations each round with seed 13 and runs them serially. Each clean build starts with fresh project files and no previous output. Each Go build gets a fresh copy of a cache seeded with `go build fmt bufio os`, so it compiles all application packages without rebuilding the standard library. Installed toolchains, global Zig toolchain caches and filesystem pages may be warm. Build time includes compiler startup, native linking and exit, measured around GNU time. It excludes generating sources, preparing caches, installing tools, fetching packages and stripping. These commands use their normal release safety settings, including checked Flint integers and unchecked Zig ReleaseFast arithmetic.

GNU time `%M` measures the largest individual process peak, not the simultaneous sum of compiler and linker memory. Program RSS comes from a separate full-input run per build. All sizes count the executable alone. GNU strip 2.44 removes symbols uniformly before execution. Roc includes its static platform; shared libraries used by other executables do not count towards file size.

Each build runs checks with 1, 10,007 (17 for Fibonacci) and the full input, then five timed fresh processes on the full input. Timings include process launch, I/O, computation and exit. Startup dominates receipt and module-chain times. Treat small differences cautiously, particularly when the quartiles overlap. The chart reports medians of nine builds, nine program memory measurements and 45 execution times per combination.

## Reproduce the comparison

Install the tools above, Python 3, GNU time, GNU binutils and [Roc 0.1.0](https://github.com/roc-lang/roc/releases/tag/0.1.0). The first Roc run needs network access for its pinned dependencies. From the repository root:

```sh
zig build -Doptimize=ReleaseFast
zig build llvm  # Requires llvm-config, static LLVM development libraries and a C++ compiler.
export PATH="$PWD/zig-out/bin:$PWD/compiler/build:$PATH"
sh compiler/build-runtime.sh
(cd compiler && flint build --release && ./build/front --build)
mkdir -p build/native
taskset -c 0,1 python3 bench/native.py build/native/samples.csv  # Two threads of one core; see lscpu -e.
python3 bench/native/plot.py build/native
```

Use a new output path for each run. To regenerate just the published figure and summary, install Matplotlib (tested with 3.11.2) and run `python3 bench/native/plot.py`. No compilers are needed for that step.
