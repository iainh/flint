# LLVM pipeline and reference counting in 0.24.0

**A clean build of the self-hosted compiler takes 11.76 s, down from 14.52 s in 0.23.1.** Floating-point, bitwise and packet programs run in 22–52% of their former time. Compiling the compiler makes 24% fewer reference-count updates.

Every comparison uses 0.23.1 (`c8ecaa1`) as the baseline, measures 0.24.0's compiler at `5facaf9` and compiles the same copy of 0.23.1's `compiler/src`. We used x86-64 Linux on a four-core 2.6 GHz Xeon, Zig 0.17.1 and Clang/LLVM 19.1.7, pinned each run to the same two CPUs and set `FLINT_WORKERS=2`. Figures are medians.

## The partition helper saves the most build time

[Seven rounds](llvm-variants.csv) built the same source with streaming and `flint-thinlto` each on and off, in random order. All four 0.24 variants emitted identical LLVM and identical executables.

| Variant | Clean build (ms) | Code generation (ms) | Native compile and link (ms) | Peak build memory (MiB) |
|---|---:|---:|---:|---:|
| 0.23.1 | 14,517 | 885 | 11,397 | 183.9 |
| Neither | 14,437 | 800 | 11,713 | 187.4 |
| Helper | 11,852 | 824 | 9,386 | 216.1 |
| Streaming | 13,879 | 460 | 11,594 | 187.4 |
| Both (default) | 11,757 | 462 | 9,411 | 216.2 |

The helper beat its control in all 14 paired rounds. It also sets the build's memory peak, 29 MiB above the separate tools. Streaming cuts code generation by more than 40% and lowers the peak of `front --llvm` from 113.3 to 92.2 MiB. It won all 14 paired rounds of code generation, but only 10 of 14 clean builds, where native compilation dominates.

Peak memory is the largest single process, including Clang. It doesn't add up concurrent processes.

## Numeric and dictionary programs gain the most

Each cell shows 0.23.1 → 0.24.0 over eight samples per version, [before](llvm-before.csv) and [after](llvm-after.csv). We ran the batches in the order old, new, new, old and left the helper out of both.

| Workload | Compiler | Run (ms) | Change | Clean build (ms) |
|---|---|---:|---:|---:|
| Floats | Zig | 182.2 → 46.3 | −75% | 75.6 → 83.7 |
| Floats | front | 222.5 → 49.4 | −78% | 80.0 → 83.4 |
| Bitwise | Zig | 280.3 → 75.4 | −73% | 135.6 → 130.8 |
| Bitwise | front | 303.0 → 101.7 | −66% | 151.2 → 141.9 |
| Immutable | Zig | 69.3 → 36.0 | −48% | 139.3 → 139.6 |
| Immutable | front | 99.7 → 32.3 | −68% | 138.3 → 130.7 |
| Stream | Zig | 23.2 → 25.8 | +11% | 110.5 → 110.4 |
| Stream | front | 25.0 → 24.4 | −3% | 125.0 → 127.8 |
| Compiler | Zig | 2,242 → 2,023 | −10% | 16,127 → 15,274 |
| Compiler | front | 2,212 → 2,127 | −4% | 14,512 → 14,097 |

For the compiler, "run" means checking the same source with the executable just built. Individual samples vary by more than a factor of two on the shortest programs, so treat differences of about 10% or less as inconclusive. That covers both compiler rows and the slower Stream result, which appeared in only one of the two 0.24 batches.

[Floats](programs/floats/src/main.fl) combines Mandelbrot and Newton iterations. [Bitwise](programs/bitwise/src/main.fl) mixes words and queries a dictionary. [Immutable](programs/immutable/src/main.fl) reads packet fields, checks strings, indexes bytes and dispatches on variants. [Stream](programs/stream/src/main.fl) builds and verifies a 32 MiB string as a control.

## Self-compilation makes 24% fewer reference-count updates

We linked each compiler and program with a runtime that [counts](rc-counts.csv) retains and decrements. An update is a retain or a decrement of a shared object. Constants and the last release of an object don't count. Retains and decrements balanced in every run.

| Subject, built by front | 0.23.1 | 0.24.0 |
|---|---:|---:|
| Compiling the compiler | 172,119,304 | 130,694,946 |
| Immutable | 3,000,000 | 0 |
| Bitwise | 12,128,940 | 68,220 |
| Stream | 24,596 | 16,404 |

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
