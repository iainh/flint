# Pattern coverage uses less memory on wide matches

The Zig bootstrap compiler used **76% less peak memory** to check a case with 1,000 `Box(Int)` patterns and a fallback. Checking the self-hosted compiler's source saved **2.84 MiB**. The small timing difference on that project may be noise.

| `flint check` input | Baseline MiB | New MiB | Baseline ms | New ms |
|---|---:|---:|---:|---:|
| `compiler/src` | 104.71 | 101.87 | 198.10 | 190.98 |
| 250 patterns | 9.27 | 5.94 | 9.45 | 7.87 |
| 500 patterns | 21.15 | 8.35 | 18.56 | 12.32 |
| 1,000 patterns | 61.45 | 14.69 | 56.89 | 27.58 |

For each arm, the checker specializes a matrix of earlier patterns to decide whether the arm is reachable. It checks the whole matrix once more for exhaustiveness. Previously the build arena kept every temporary matrix. For this fixture, doubling the arm count roughly quadruples the number of temporary rows created.

Following the lifetime grouping principle in [Region-based memory management for Mercury programs](https://arxiv.org/abs/1203.1392), the checker now reuses one scratch arena between queries. Only the boolean answer escapes. Original patterns stay in the build arena across nested matches. The change leaves the number of comparisons and the memory needed within a single recursive query unchanged.

## Reproduce the measurements

Build revision `085692f` with Zig 0.17.1 using `zig build -Doptimize=ReleaseFast`. Save `zig-out/bin/flint` as `zig-out/bin/base`, then build the changed revision the same way in the same checkout. Run `python3 bench/compiler-coverage.py zig-out/bin/base zig-out/bin/flint` with GNU time installed.

The [driver](compiler-coverage.py) compares Core and Owned dumps byte for byte for each project. It runs fresh processes serially, discards one warm-up pair and alternates which binary goes first for 12 pairs. The table reports medians on Linux x86-64 (Intel Xeon at 2.60 GHz), with wall time around GNU time and peak RSS from `%M`. The synthetic inputs stress coverage. These results exclude native code generation, linking and program execution.
