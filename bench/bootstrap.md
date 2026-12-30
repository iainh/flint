# Flint 0.18.0 compiler comparison

Keep the Zig implementation (`flint`) as the default. The compiler written in Flint (`front`) can rebuild itself without Zig, but it took **9.5–13.8 times as long** to build the four small programs. Its own rebuild took 11% longer and used 18% less peak memory.

## Small builds spend most of their time in Clang and publication

Each cell shows the median / p95 over 20 clean builds or runs. The compiler row builds `front` and runs the resulting binary with `--check` on its own source. The other rows run the program just built. The [raw measurements](bootstrap.csv) and [summary](bootstrap-summary.csv) include all phase times, both peak memory measurements and executable sizes.

| Project | Built by | Build (ms) | Build peak (KiB) | Run (ms) | Run peak (KiB) |
|---|---|---:|---:|---:|---:|
| Compiler | `flint` | 4,316 / 5,014 | 160,254 / 160,328 | 662 / 783 | 17,860 / 17,948 |
| Compiler | `front` | 4,785 / 5,219 | 131,706 / 131,772 | 689 / 758 | 17,842 / 17,944 |
| Receipt | `flint` | 53.65 / 57.26 | 91,102 / 91,164 | 1.90 / 2.06 | 1,668 / 1,772 |
| Receipt | `front` | 741.05 / 824.90 | 106,830 / 106,888 | 1.96 / 2.44 | 1,654 / 1,700 |
| Batch | `flint` | 55.03 / 60.45 | 91,854 / 91,916 | 2.13 / 2.55 | 1,748 / 1,848 |
| Batch | `front` | 714.98 / 783.51 | 106,826 / 106,868 | 2.19 / 2.52 | 1,786 / 1,868 |
| Arithmetic | `flint` | 59.24 / 69.44 | 91,994 / 92,024 | 66.89 / 70.30 | 1,656 / 1,740 |
| Arithmetic | `front` | 733.60 / 818.35 | 106,838 / 106,880 | 67.74 / 71.85 | 1,644 / 1,692 |
| Lists | `flint` | 77.97 / 90.52 | 92,316 / 92,380 | 95.83 / 114.32 | 1,726 / 1,832 |
| Lists | `front` | 742.57 / 815.01 | 106,804 / 106,856 | 117.97 / 136.90 | 1,780 / 1,816 |

For receipt, `front` spent 727 ms of a 741 ms median build in [publication](../compiler/src/link.fl). This includes optimizing the LLVM, compiling the C runtime from source, linking and replacing the executable. [The Zig implementation](../src/compiler.zig) calls Clang during code generation and links embedded runtime objects during publication. The measurements don’t isolate the cost of compiling the runtime alone.

The [arithmetic loop](programs/arithmetic/src/main.fl) ran within 2% at the median. The [list program](programs/lists/src/main.fl) took 23% longer with `front`. It maps a closure over 1,000 integers and folds the result 650 times. Startup and the timing wrapper account for part of every run, so the two short examples say little about sustained throughput.

## The compilers divide the work differently

These are the phase times for building the compiler, in ms (median / p95). Compare wall times above for the full cost. A blank phase means the compiler includes the work elsewhere or has no equivalent phase.

| Phase | `flint` | `front` |
|---|---:|---:|
| Parse and resolve | 5.40 / 7.28 | 22.16 / 28.17 |
| Foreign imports | 0.33 / 0.48 | |
| Load library | | 2.25 / 2.82 |
| Semantic checks | 104.64 / 118.50 | 119.67 / 141.69 |
| Contracts | 11.01 / 16.49 | 428.05 / 544.00 |
| Specialization | 15.04 / 20.49 | 94.95 / 113.23 |
| Ownership | 22.71 / 26.90 | |
| Code generation | 4,110 / 4,784 | 183 / 229 |
| Publication | 33.33 / 41.16 | 3,952 / 4,234 |

`flint` starts timing after reading the project snapshot. Its `check_ns` already includes the phases through semantic checking, and `link_ns` falls inside `publish_ns`. Don’t add either again. [The Flint driver](../compiler/src/main.fl) starts before reading the manifest, checks generic functions before specialization and tracks ownership during LLVM emission. Its seven phase durations sum to `total_ns` for each build. Percentiles of separate phases needn’t add up to the percentile of the total.

## Bootstrapping still needs a native toolchain

The [bootstrap test](../tests/bootstrap.py) uses `flint build --release` for stage 1. Each subsequent stage starts in a fresh directory with only Clang and the linker on `PATH`. All three stages emitted byte-identical LLVM for the compiler. Comparing project-relative LLVM before linking excludes native linker metadata. Each stage passed the same parser and conformance suites. This covers a subset of the language.

`front` still needs Clang 15 or later, a system linker, libc development files, pthreads, the Flint library sources and the C runtime and support files. Keep `src/` and `compiler/` beside the archive binary. Use `flint` for incremental builds, cross-compilation, C imports, exported libraries, task scopes and fallible task maps. A `front` closure [reserves one of 64 fields for its code pointer](../compiler/src/llvm.fl), leaving 63 captures versus 64 in `flint`. Diagnostic wording and order can differ.

## Reproduce the comparison

The 30 December 2026 run used two Intel Xeon CPUs at 2.60 GHz on x86-64 Linux 6.1.190+, glibc 2.41, Zig 0.17.1, Clang 19.1.7, GCC 14.2 and GNU ld 2.44. Install Python 3 and GNU time at `/usr/bin/time`. From a source checkout:

```sh
zig build -Doptimize=fast
python3 bench/bootstrap.py zig-out/bin/flint --output bootstrap.csv > bootstrap-summary.csv
python3 bench/bootstrap.py --summary bench/bootstrap.csv
```

The [runner](bootstrap.py) builds stage 2 before timing it. It pins both compilers to the same two CPUs, sets `FLINT_WORKERS=2`, shuffles projects and compiler order within pairs and discards one warm-up round. It removes the build directory before every sample without flushing the OS file cache. Both builds use Clang `-O2` and request timings. The runner checks exit status, stdout and program stderr before saving a round.

Wall time includes process startup, [GNU time](https://www.gnu.org/software/time/manual/time.html) and timing output. Peak RSS is the largest individual resident set reported for the command or its children, not their sum. The CSV uses nanoseconds, KiB and bytes. The p95 is the 19th sorted value out of 20.
