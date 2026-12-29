# Flint 0.12.0: build time and runtime across seven languages

Flint had the lowest median clean development and optimized build times on the three small programs tested. **Zig processed the optimized batch about twice as fast as Flint.** These are results for specific Linux commands, safety settings and cache policies. They don't predict the ranking for a large application.

See the [reproduction command and generated sources](method.md), [965 raw samples](samples.csv) and [193 median and p95 results](summary.csv). The summary includes check-only runs, resident builds, peak memory and median application size. One warm-up and five measured rounds make p95 the slowest observation. Treat close results cautiously.

## A changed receipt still costs Flint a full link

Median milliseconds from a fresh CLI launch to exit. Only the optimized column uses the release profile. The receipt has two modules. The private edit changes the tax rate. The public edit adds an argument and updates the caller.

| Toolchain | Clean dev | Clean optimized | Unchanged | Private edit | Public edit | Dev program startup through exit |
|---|---:|---:|---:|---:|---:|---:|
| Flint | 21.20 | 56.46 | 3.19 | 22.06 | 20.70 | 1.89 |
| Zig | 599.95 | 81.53 | 591.30 | 593.49 | 578.15 | 2.22 |
| Rust | 390.21 | 331.32 | 21.16 | 227.90 | 253.44 | 2.49 |
| OCaml | 250.67 | 250.36 | 25.79 | 140.85 | 169.26 | 2.36 |
| Gleam | 358.27 | — | 307.09 | 323.02 | 323.89 | 173.49 |
| Blood | 529.25 | 839.07 | 7.69 | 205.94 | 228.12 | 2.30 |
| Roc | 950.00 | 1033.77 | 39.66 | 48.90 | 49.63 | 2.97 |

The direct Zig Debug command produced a 10.1 MB executable and took nearly as long on restart as on a clean build. ReleaseFast produced 18,488 bytes with safety checks off. Roc's cold build includes compiling platform modules with an empty compilation cache. Gleam has no separate optimized mode. Its 10,735-byte receipt deployment requires Erlang, and startup includes a fresh VM. No supported workload failed verification.

## Ten modules expose the cost of a signature change

The public edit affects the leaf and its immediate caller. Median development times in ms:

| Toolchain | Clean | Private edit | Public edit | Resident private | Resident public |
|---|---:|---:|---:|---:|---:|
| Flint | 22.63 | 21.93 | 21.40 | 19.81 | 20.05 |
| Zig | 590.96 | 590.55 | 598.81 | — | — |
| Rust | 365.21 | 228.18 | 228.88 | — | — |
| OCaml | 374.56 | 115.54 | 260.00 | 83.80 | 220.93 |
| Gleam | 365.45 | 351.32 | 343.65 | — | — |
| Blood | 509.35 | 186.19 | 192.44 | — | — |
| Roc | 958.79 | 69.62 | 66.71 | 102.29 | 126.89 |

Dune's public edit cost more than twice its private edit. Roc's filesystem watcher took longer than its CLI here. Flint receives an explicit build request over stdin. Dashes indicate no equivalent resident workflow in the selected commands.

## Zig led optimized throughput and OCaml led development throughput

Each prestarted process summed two million taxes, printed the checksum and exited. Rates are millions of items per second. The last column is the largest recorded optimized batch RSS, including runtime memory.

| Toolchain | Dev rate | Optimized rate | Optimized median / p95 ms | Peak KiB |
|---|---:|---:|---:|---:|
| Flint | 128 | 397 | 5.04 / 5.47 | 1,704 |
| Zig | 110 | 819 | 2.44 / 3.14 | 1,776 |
| Rust | 73 | 378 | 5.29 / 5.40 | 2,264 |
| OCaml | 257 | 319 | 6.27 / 7.01 | 2,492 |
| Gleam | 37 | — | — | — |
| Blood | 147 | 655 | 3.06 / 4.18 | 1,820 |
| Roc | 91 | 610 | 3.28 / 4.18 | 4,860 |

The gap persists against Blood and Roc with checked unsigned arithmetic. Flint uses signed checked arithmetic. These timings don't isolate the cost of checks. Flint's development batch had a 31.59 ms worst run against a 15.61 ms median. Five samples can't establish how often that happens.

## Prioritize changed links, then inspect the batch loop

1. Reduce development link time. The resident private receipt edit took 18.55 ms, still above the 10 ms target. In a separate run of [the existing receipt benchmark](../incremental.py), 0.12.0 spent 17.36 ms linking in a 19.36 ms median edit. Investigate safe reuse for changed functions, preserving the [full-link fallback](../linking.md#keep-patching-experimental).
2. Compare generated loops with matched integer types and safety checks. Measure division, remainder, overflow branches and inlining before changing code generation. Keep the two-million-item checksum as a control.
3. Repeat with larger projects and more samples before setting regression thresholds. The existing receipt benchmark (50 samples, five warm-ups) showed no median regression from the published 0.11.0 binary: clean 25.51 → 21.37 ms, restart 3.60 → 3.10 ms, resident edit 22.42 → 19.36 ms and editor 0.32 → 0.29 ms. The two runs were sequential. This release changes the version string and adds measurements, so the differences don't establish a compiler improvement.
