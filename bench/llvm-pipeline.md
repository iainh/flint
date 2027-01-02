# LLVM pipeline and reference counting in 0.24.0

**A clean build of the self-hosted compiler takes 12.46 s, down from 13.54 s in 0.23.1.** Floating-point, bitwise and packet programs run in 16–41% of their former time. Compiling the compiler makes 45% fewer reference-count updates.

**Some builds are slower.** 0.24.0 runs more optimization passes and compiles more of its library from Flint. Without the partition helper, the same clean build takes 1.2 s longer than in 0.23.1. Programs that use Floats take 23–30% longer to build, and [checking some small programs](#checking-compound-equality-and-dictionaries-costs-more) takes longer too.

**These figures predate the last library ports.** After `6e829c5`, line scans, string search and ordering, integer formatting, `BitArray` and the dictionary moved from C to Flint, and both compilers changed again. We haven't repeated the runs on the released code. Separate measurements cover [integer formatting](conversions.md), [strings](strings.md) and [dictionaries](../proposals/reducing-c-runtime.md#equality-and-hashing-walk-values-in-flint). Some of those operations got slower.

Every comparison uses 0.23.1 (`c8ecaa1`) as the baseline, measures 0.24.0's compiler at `6e829c5` and compiles the same copy of 0.23.1's `compiler/src`. We used x86-64 Linux on a four-core 2.6 GHz Xeon, Zig 0.17.1 and Clang/LLVM 19.1.7, pinned each run to the same two CPUs and set `FLINT_WORKERS=2`. Figures are medians.

## The partition helper saves the most build time

[Seven rounds](llvm-variants.csv) built the same source with streaming and `flint-thinlto` each on and off, in random order. All four 0.24 variants emitted identical LLVM and identical executables.

| Variant | Clean build (ms) | Code generation (ms) | Native compile and link (ms) | Peak build memory (MiB) |
|---|---:|---:|---:|---:|
| 0.23.1 | 13,544 | 808 | 10,777 | 183.9 |
| Neither | 15,352 | 1,556 | 12,621 | 212.2 |
| Helper | 12,994 | 1,547 | 10,202 | 235.2 |
| Streaming | 14,792 | 1,123 | 12,419 | 212.2 |
| Both (default) | 12,464 | 1,110 | 10,129 | 238.7 |

The helper beat its control in all 14 paired rounds, and the default beat 0.23.1 in all seven. Streaming without the helper lost to 0.23.1 in all seven. The helper also sets the build's memory peak, 23–27 MiB above the separate tools. Streaming cuts code generation by 27–28% and lowers the peak of `front --llvm` from 139.0 to 116.0 MiB. It won all 14 paired rounds of code generation and 13 of 14 clean builds.

Even with streaming, code generation takes 37% longer than in 0.23.1. The passes that remove allocations and reference counts run there.

Peak memory is the largest single process, including Clang. It doesn't add up concurrent processes.

## Numeric and dictionary programs gain the most

Each cell shows 0.23.1 → 0.24.0 over eight samples per version, [before](llvm-before.csv) and [after](llvm-after.csv). We ran the batches in the order old, new, new, old and left the helper out of both.

| Workload | Compiler | Run (ms) | Change | Clean build (ms) |
|---|---|---:|---:|---:|
| Floats | Zig | 173.8 → 39.7 | −77% | 75.0 → 92.4 |
| Floats | front | 244.7 → 39.7 | −84% | 77.6 → 101.0 |
| Bitwise | Zig | 329.3 → 73.2 | −78% | 127.5 → 115.8 |
| Bitwise | front | 344.2 → 100.8 | −71% | 137.5 → 122.4 |
| Immutable | Zig | 81.0 → 33.0 | −59% | 123.1 → 98.8 |
| Immutable | front | 102.5 → 34.8 | −66% | 139.1 → 108.1 |
| Stream | Zig | 23.2 → 23.0 | −1% | 102.8 → 85.3 |
| Stream | front | 22.8 → 22.7 | 0% | 119.1 → 97.5 |
| Compiler | Zig | 2,037 → 1,486 | −27% | 14,778 → 15,636 |
| Compiler | front | 2,111 → 1,258 | −40% | 13,609 → 14,839 |

For the compiler, "run" means checking the same source with the executable just built. Individual samples vary by more than half on the shortest programs, so treat differences of about 10% or less as inconclusive. That covers both Stream results and the Zig build of the compiler, whose ranges overlap at the edges. `flint build --release` peaks at 399 MiB on the compiler, up from 344 MiB.

[Floats](programs/floats/src/main.fl) combines Mandelbrot and Newton iterations. [Bitwise](programs/bitwise/src/main.fl) mixes words and queries a dictionary. [Immutable](programs/immutable/src/main.fl) reads packet fields, checks strings, indexes bytes and dispatches on variants. [Stream](programs/stream/src/main.fl) builds and verifies a 32 MiB string as a control.

## Self-compilation makes 45% fewer reference-count updates

We linked each compiler and program with a runtime that [counts](rc-counts.csv) retains and decrements. An update is a retain or a decrement of a shared object. Constants and the last release of an object don't count. Retains and decrements balanced in every run.

| Subject, built by front | 0.23.1 | 0.24.0 |
|---|---:|---:|
| Compiling the compiler | 172,119,304 | 94,744,178 |
| Immutable | 3,000,000 | 0 |
| Bitwise | 12,128,940 | 68,220 |
| Stream | 24,596 | 8,212 |

## Checking compound equality and dictionaries costs more

Equality, hashing and much of the library moved from C to Flint, so a program that uses them has more source to check. These are medians of 15 shuffled runs of `check`.

| Program | `flint` (ms) | `front` (ms) |
|---|---:|---:|
| Print a line | 2.8 → 2.9 | 3.3 → 3.1 |
| Compare two tuples | 3.1 → 5.2 | 3.4 → 8.7 |
| Use `flint/dict` | 13.7 → 22.3 | 45.0 → 35.6 |

Rebuilding the compiler after a one-function edit takes 4.9 s in `front` instead of 7.1 s. `flint build --release` regenerates every function and takes 7.7 s instead of 6.3 s. A development build of the [receipt project](../examples/receipt) after an edit takes 49 ms in `flint` instead of 61 ms.

## Loops don't borrow their lists

0.24.0 frees each cell of an owned list as a loop passes it, as 0.23.1 does. We tried letting a tail-recursive loop borrow the whole list until it returned, and left that out. This table compares the prototype with the same compiler without it, in an earlier session whose times don't compare with those above.

| Measure | Without borrowing | Prototype |
|---|---:|---:|
| Updates while compiling the compiler (millions) | 131.0 | 111.6 |
| Checking the compiler, 15 rounds (ms) | 1,635 | 1,570 |
| `front --llvm`, 15 rounds (ms) | 1,809 | 1,815 |
| Peak memory, checking the compiler (MiB) | 72.2 | 85.1 |
| Peak memory, two maps and a fold over 1,000,000 strings (MiB) | 154.0 | 199.8 |

The prototype won 10 of 15 rounds of checking and 6 of 15 of `--llvm`, so the time difference is within the noise. Peak memory rose by 18% and 30%. Borrowing also delayed the release of channel handles held in a list, which can leave another task waiting.

## Reproduce the program comparison

Keep `flint-thinlto` off `PATH` and away from the `flint` you pass. For the baseline, check out 0.23.1 and copy in `bench/bootstrap.py` and the three new program directories. Save one copy of `compiler/src` and pass it to both runs.

```sh
zig build -Doptimize=fast
python3 bench/bootstrap.py /path/to/flint --llvm --samples 4 --compiler-input /path/to/saved/src --output results.csv
python3 bench/bootstrap.py --summary results.csv
```

The harness builds stage 2 from each checkout first, discards a warm-up round, shuffles the order with a fixed seed, removes each build directory before compiling and checks every program's output.
