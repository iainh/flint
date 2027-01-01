# Flint 0.20.0 editor latency

Warm requests and repairs have different costs. On the compiler project, both servers answered warm rename requests in under 6 ms at p95, but median repair time exceeded 99 ms.

## 0.20.0 measurements across four projects

Measured with [editor.py](editor.py) on x86-64 Linux 6.1.190+, Zig 0.17.1 ReleaseFast, and self-built stage-2 `front`. Each diagnostic cell shows median / p95 in ms across 20 samples; launch is one observation; peak RSS is the session maximum in KiB.

| Project and server | Launch (ms) | Repair median / p95 | Unchanged median | Second caller median | Signature repair median | Peak RSS (KiB) |
|---|---:|---:|---:|---:|---:|---:|
| Receipt, Zig | 27.59 | 5.20 / 5.65 | 5.24 | 5.66 | 5.85 | 17,908 |
| Receipt, Flint | 122.38 | 2.22 / 2.60 | 2.34 | 2.18 | 2.10 | 17,928 |
| Compiler, Zig | 470.94 | 99.65 / 112.32 | 92.02 | 170.84 | 165.90 | 282,224 |
| Compiler, Flint | 1,404.95 | 124.59 / 131.22 | 124.55 | 203.31 | 549.15 | 141,208 |
| Generated, Zig | 202.26 | 49.49 / 53.30 | 52.48 | 49.82 | 47.91 | 192,700 |
| Generated, Flint | 1,324.96 | 47.64 / 51.62 | 51.25 | 52.33 | 54.58 | 168,128 |
| Directory, Zig | 97.02 | 38.68 / 45.85 | 40.14 | n/a | n/a | 85,780 |
| Directory, Flint | 241.62 | 206.87 / 303.25 | 180.91 | n/a | n/a | 85,864 |

Directory has one Flint source file, so it has no second caller or imported Flint signature to edit. We measured its self-hosted server separately while the test suite was running. Those timings include contention and aren’t a direct comparison with Zig.

Warm request medians / p95 (ms):

| Project and server | Hover | Definition | Completion | References | Rename |
|---|---:|---:|---:|---:|---:|
| Receipt, Zig | 0.09 / 0.19 | 0.07 / 0.17 | 0.08 / 0.13 | 0.06 / 0.13 | 0.08 / 0.12 |
| Receipt, Flint | 0.08 / 0.12 | 0.14 / 0.28 | 0.12 / 0.30 | 1.89 / 2.26 | 0.12 / 0.15 |
| Compiler, Zig | 0.09 / 0.25 | 0.09 / 0.14 | 0.50 / 0.60 | 0.15 / 0.18 | 0.32 / 0.37 |
| Compiler, Flint | 0.63 / 0.76 | 0.45 / 0.52 | 1.72 / 1.97 | 4.79 / 5.75 | 5.05 / 5.89 |
| Generated, Zig | 0.08 / 0.14 | 0.06 / 0.08 | 0.90 / 0.96 | 0.19 / 0.23 | 0.53 / 0.66 |
| Generated, Flint | 0.16 / 0.21 | 0.12 / 0.16 | 1.85 / 2.29 | 2.10 / 2.34 | 0.53 / 0.62 |
| Directory, Zig | 0.07 / 0.19 | 0.07 / 0.11 | 6.45 / 8.16 | 0.06 / 0.08 | 0.07 / 0.10 |
| Directory, Flint | 0.13 / 0.22 | 0.11 / 0.17 | 1.37 / 1.69 | 2.16 / 2.55 | 0.20 / 0.28 |

## 0.19.6 editor latency

On the compiler project, median repair time fell from **57.85 to 9.89 ms in self-hosted Flint** and **102.96 to 26.81 ms in Zig**. Neither meets the 10 ms target at p95. The largest change was the second caller edit on the generated project: Flint took 8.42 ms instead of 1,012 ms.

## Returning to a caller no longer rebuilds the whole project

These are matched runs of the [editor benchmark](editor.py) on the same 0.19.6 sources. Both `front` binaries built themselves. Each cell shows 0.19.5 → 0.19.6 in milliseconds. The driver now edits the caller **twice** before changing its import. This exposes a second rebuild on 0.19.5, so signature timings differ from the earlier single-edit sequence below.

| Project and server | Repair median | Repair p95 | Unchanged median | Second caller median | Signature repair median |
|---|---:|---:|---:|---:|---:|
| Receipt, Zig | 0.32 → 0.24 | 0.59 → 0.31 | 0.23 → 0.18 | 0.33 → 0.23 | 0.27 → 0.20 |
| Receipt, Flint | 0.76 → 0.84 | 0.94 → 1.00 | 0.83 → 0.68 | 7.70 → 0.89 | 1.01 → 0.82 |
| Compiler, Zig | 102.96 → 26.81 | 104.54 → 36.66 | 114.07 → 25.14 | 108.10 → 42.09 | 104.70 → 42.28 |
| Compiler, Flint | 57.85 → 9.89 | 61.10 → 12.71 | 53.58 → 8.88 | 445.11 → 27.61 | 325.46 → 150.42 |
| Generated, Zig | 101.42 → 47.41 | 117.64 → 52.12 | 98.98 → 47.44 | 100.06 → 47.87 | 94.98 → 47.83 |
| Generated, Flint | 7.37 → 6.83 | 8.97 → 7.77 | 6.68 → 6.37 | 1,012.36 → 8.42 | 617.98 → 11.45 |
| Directory, Zig | 27.04 → 1.82 | 33.39 → 2.18 | 27.39 → 1.44 | n/a | n/a |

[Flint](../compiler/src/editor.fl) keeps two dependency snapshots. When the editor returns to a caller, the checker extends the stable snapshot with the modules that have stopped changing. The [specializer](../compiler/src/specialize.fl) reuses the verified graph when the ordered calls into that snapshot still match, including concrete types. It still checks worker transfers. Switching back to the compiler’s caller remains expensive: the first edit took 183 ms at the median and 236 ms at p95, compared with 193 and 203 ms before. The second edit fell to 28 and 31 ms.

[Zig](../src/compiler.zig) reuses contracts and concrete specialization plans for unchanged dependencies. The [resident Core cache](../src/resident_core.zig) compares lowered syntax directly and discards numeric IDs when the declaration layout changes. The verifier still checks the complete program. For Directory, [header probes](../src/c_probes.zig) avoid repeated Clang launches when the driver, headers and include candidates still match. Setting `CPATH` restored full preprocessing.

## The caches trade memory for faster checks

Peak RSS covers the first benchmark session only, including navigation and both caller edits. Launch is one observation per binary, including initialization. The generated project ran 0.19.6 first, the others 0.19.5 first. File cache state can affect launch.

| Project and server | Launch (ms) | Peak RSS (KiB) |
|---|---:|---:|
| Receipt, Zig | 19.93 → 2.98 | 4,372 → 4,636 |
| Receipt, Flint | 30.74 → 12.73 | 4,228 → 4,152 |
| Compiler, Zig | 146.93 → 131.32 | 85,468 → 88,596 |
| Compiler, Flint | 530.41 → 506.83 | 46,164 → 47,792 |
| Generated, Zig | 168.10 → 159.32 | 144,464 → 159,680 |
| Generated, Flint | 1,065.30 → 1,128.37 | 127,324 → 128,928 |
| Directory, Zig | 100.77 → 114.32 | 86,512 → 86,516 |

In a separate 100-cycle run, each cycle introduced a type error, repaired it with a new integer and resent the same text. Between the first and last measured repairs, Linux `VmRSS` rose by 68 KiB on the compiler and 60 KiB on the generated project in Zig. It fell by 4 and 8 KiB respectively in Flint. This checks repeated edits in one file, not memory use across multiple projects.

## The 0.19.5 baseline measured editor requests

Both servers met the warm request targets on every supported project. **Diagnostics still miss 10 ms** on larger projects. In the compiler, repairing a private function took 102 ms at p95 in Zig and 56 ms in Flint. Repairing an imported public signature took 104 ms and 195 ms respectively.

## A first rename no longer needs every function body

With `compiler/src/main.fl` open, renaming `resolve.manifest` as the first request after diagnostics fell from **416 to 44 ms in Flint** and **54 to 33 ms in Zig**. These are medians of three fresh sessions per binary, alternating the 0.19.4 release and 0.19.5 on the same 0.19.5 sources. All returned edits in four files. [Zig](../src/navigation.zig) still loads declarations across the project. Both servers now resolve the cursor before searching the declaring module and its direct importers, including closed files. A local binding needs only its own file.

The [standard run](editor.py) below measures a different sequence. Launch ends at the first clean diagnostic. After 21 error and repair pairs, definition runs first, followed by completion, hover, rename and references. The first rename here benefits from earlier requests. Each first time is one observation in milliseconds. Peak RSS is the largest of four session peaks, in KiB.

| Project | Server | Launch | First definition | First rename | Peak RSS |
|---|---|---:|---:|---:|---:|
| Receipt | Zig | 2.76 | 0.27 | 0.09 | 4,516 |
| Receipt | Flint | 9.45 | 0.72 | 0.12 | 4,072 |
| Compiler | Zig | 129.08 | 16.31 | 1.24 | 84,008 |
| Compiler | Flint | 484.98 | 20.90 | 22.53 | 46,776 |
| Generated | Zig | 158.19 | 11.02 | 82.83 | 144,328 |
| Generated | Flint | 894.18 | 6.21 | 0.44 | 127,624 |
| Directory | Zig | 94.81 | 30.17 | 27.85 | 86,908 |

Warm cells show **median / p95 in milliseconds** across 20 samples. Targets at p95 are 5 ms for hover and definition, 20 ms for completion, 50 ms for references and 100 ms for rename.

| Project | Server | Hover | Definition | Completion | References | Rename |
|---|---|---:|---:|---:|---:|---:|
| Receipt | Zig | 0.05 / 0.07 | 0.05 / 0.06 | 0.06 / 0.09 | 0.06 / 0.08 | 0.06 / 0.07 |
| Receipt | Flint | 0.09 / 0.10 | 0.10 / 0.13 | 0.13 / 0.15 | 0.30 / 0.36 | 0.11 / 0.16 |
| Compiler | Zig | 0.06 / 0.07 | 0.05 / 0.11 | 0.08 / 0.13 | 0.07 / 0.08 | 0.08 / 0.11 |
| Compiler | Flint | 0.24 / 0.26 | 0.28 / 0.37 | 0.62 / 0.73 | 1.02 / 1.13 | 1.11 / 1.19 |
| Generated | Zig | 0.09 / 0.14 | 0.08 / 0.19 | 1.07 / 1.23 | 0.11 / 0.16 | 0.40 / 0.60 |
| Generated | Flint | 0.13 / 0.27 | 0.12 / 0.20 | 2.03 / 2.09 | 0.48 / 0.55 | 0.38 / 0.44 |
| Directory | Zig | 0.08 / 0.17 | 0.07 / 0.20 | 1.14 / 1.31 | 0.06 / 0.08 | 0.08 / 0.18 |

## Switching files no longer discards the whole dependency cache on every edit

In the [Flint checker](../compiler/src/editor.fl), switching buffers keeps the previous file out of the reusable dependency base while it remains open. A second consecutive edit in the same file narrows the working set again. In successive 0.19.5 development runs before and after this change, two-buffer p95 fell from **1,098 to 15 ms** on the generated project and **471 to 185 ms** on the compiler. Single-file repair p95 was 6.35 and 7.12 ms on the generated project, 55.18 and 55.89 ms on the compiler. Use [checkStats](../README.md#try-unsaved-changes) to see whether the server rebuilt the base.

These cells measure the full edit to diagnostics interval, again as median / p95 in milliseconds. Directory imports SQLite through C, so only Zig can check it. It has no local dependency for the last three cases.

| Project | Server | Type error | Repair | Incomplete | Two unsaved | Signature error | Signature repair |
|---|---|---:|---:|---:|---:|---:|---:|
| Receipt | Zig | 0.17 / 0.23 | 0.22 / 0.25 | 0.19 / 0.23 | 0.31 / 0.37 | 0.21 / 0.28 | 0.27 / 0.32 |
| Receipt | Flint | 0.50 / 0.58 | 0.65 / 0.72 | 0.26 / 0.32 | 0.68 / 0.77 | 0.40 / 0.45 | 0.59 / 0.68 |
| Compiler | Zig | 29.85 / 36.00 | 88.23 / 101.64 | 3.33 / 4.12 | 96.15 / 104.74 | 31.18 / 33.56 | 91.60 / 104.37 |
| Compiler | Flint | 6.61 / 7.20 | 52.55 / 55.89 | 2.41 / 2.70 | 170.44 / 184.68 | 46.18 / 51.88 | 169.46 / 194.68 |
| Generated | Zig | 29.77 / 38.71 | 103.19 / 116.99 | 5.76 / 6.80 | 95.58 / 103.94 | 27.07 / 34.18 | 90.64 / 110.56 |
| Generated | Flint | 5.90 / 7.04 | 6.10 / 7.12 | 2.70 / 2.95 | 9.18 / 15.30 | 6.59 / 8.82 | 9.27 / 11.66 |
| Directory | Zig | 24.30 / 26.71 | 24.07 / 25.95 | 0.40 / 0.52 | n/a | n/a | n/a |

## The 0.19.2 baseline measured incremental indexing

After a valid edit in the generated project, the first definition lookup fell from **886 to 4.45 ms in Flint** and **118 to 6.68 ms in Zig**. These times start after diagnostics. Including the check, the same edits took 14.69 ms in Flint and 99.38 ms in Zig.

The comparison uses the initial 0.19.2 binaries from `2e42a04` and the revised binaries on identical sources. Each request column shows the median of three valid edits in a separate session, in milliseconds. Peak RSS is the largest of the four session peaks, in KiB. Arrows show before → after.

| Project and server | Definition | Completion | Semantic tokens | Peak RSS |
|---|---:|---:|---:|---:|
| Receipt, `flint lsp` | 0.38 → 0.16 | 0.31 → 0.18 | 0.31 → 0.19 | 4,292 → 4,352 |
| Receipt, `front --lsp` | 13.70 → 0.99 | 0.19 → 0.22 | 14.71 → 0.90 | 4,008 → 3,564 |
| Compiler, `flint lsp` | 55.94 → 5.60 | 55.39 → 3.33 | 56.75 → 3.91 | 73,428 → 76,048 |
| Compiler, `front --lsp` | 401.03 → 10.83 | 1.59 → 1.59 | 448.47 → 11.87 | 51,832 → 41,744 |
| Generated, `flint lsp` | 117.68 → 6.68 | 127.64 → 7.05 | 125.70 → 6.21 | 158,664 → 128,108 |
| Generated, `front --lsp` | 885.88 → 4.45 | 2.40 → 2.23 | 856.84 → 4.45 | 170,384 → 127,916 |
| Directory, `flint lsp` | 23.44 → 22.56 | 25.62 → 26.88 | 28.14 → 25.38 | 86,624 → 86,560 |

The [Flint index](../compiler/src/navigation.fl) reuses checked declarations and drops the edited module’s sites and those of its transitive importers. The [Zig index](../src/navigation.zig) keeps syntax, declarations and UTF-16 positions with each file. Both cache standard library declarations across edits. Document requests avoid walking unrelated bodies. References and call hierarchy still need a project-wide search.

## Changing dependencies still costs more than editing one file

With an unfinished function, generated-project completion fell from 210.67 to 3.02 ms in Flint and from 118.22 to 2.49 ms in Zig. Flint now keeps unchanged parses beyond the first syntax error. Changing an unsaved dependency and its caller can still trigger two expensive checks. The following medians include both notifications, diagnostics and the first definition response, in milliseconds.

| Project and server | Valid edit | Type error | Incomplete | Repair | Saved dependency | Unsaved dependency |
|---|---:|---:|---:|---:|---:|---:|
| Compiler, `flint lsp` | 99.61 | 28.41 | 2.69 | 90.86 | 198.29 | 194.26 |
| Compiler, `front --lsp` | 66.28 | 18.10 | 20.13 | 66.77 | 500.65 | 864.31 |
| Generated, `flint lsp` | 99.38 | 32.52 | 3.80 | 101.70 | 197.46 | 181.93 |
| Generated, `front --lsp` | 14.69 | 11.25 | 8.87 | 11.34 | 1,305.94 | 2,222.78 |

## Warm requests meet the targets, but compiler repairs still miss 10 ms

Times are in milliseconds. Launch and the first definition after 21 edit pairs are single observations. The remaining columns use 20 samples each.

| Project and server | Launch | First definition | Warm definition p95 | Completion median / p95 | Hover median / p95 | Repair p95 |
|---|---:|---:|---:|---:|---:|---:|
| Receipt, `flint lsp` | 2.98 | 0.35 | 0.07 | 0.06 / 0.08 | 0.06 / 0.06 | 0.27 |
| Receipt, `front --lsp` | 12.69 | 0.79 | 0.14 | 0.11 / 0.13 | 0.09 / 0.12 | 0.90 |
| Compiler, `flint lsp` | 120.21 | 18.13 | 0.10 | 0.10 / 0.13 | 0.07 / 0.09 | 90.47 |
| Compiler, `front --lsp` | 422.21 | 21.26 | 0.36 | 0.52 / 0.56 | 0.26 / 0.30 | 51.44 |
| Generated, `flint lsp` | 136.41 | 5.72 | 0.10 | 0.49 / 0.64 | 0.06 / 0.11 | 99.99 |
| Generated, `front --lsp` | 1,013.73 | 6.88 | 0.20 | 2.21 / 2.55 | 0.13 / 0.24 | 8.07 |
| Directory, `flint lsp` | 93.72 | 24.92 | 0.15 | 1.48 / 1.75 | 0.06 / 0.11 | 26.09 |

## The 0.19.1 baseline measured navigation and diagnostics

Both servers answered repeated definition requests in under 0.4 ms at p95. **The first request after an edit still builds the index.** On the compiler this took 52 ms in Zig and 361 ms in Flint. Neither server met the 10 ms repair target on the compiler.

| Project and server | First definition (ms) | Warm definition median / p95 (ms) | Session peak RSS (KiB) |
|---|---:|---:|---:|
| Receipt, `flint lsp` | 0.39 | 0.07 / 0.08 | 4,256 |
| Receipt, `front --lsp` | 13.83 | 0.09 / 0.15 | 3,544 |
| Compiler, `flint lsp` | 51.52 | 0.10 / 0.18 | 71,824 |
| Compiler, `front --lsp` | 360.66 | 0.24 / 0.32 | 28,600 |
| Generated, `flint lsp` | 130.25 | 0.14 / 0.34 | 158,148 |
| Generated, `front --lsp` | 834.95 | 0.19 / 0.22 | 101,880 |
| Directory, `flint lsp` | 24.23 | 0.06 / 0.10 | 86,796 |

The [Zig server](../src/lsp.zig) keeps one index per project and discards temporary tokens and inference tables after the request. Rebuilding the index on every request took 147 ms at p95 on the generated project. The [Flint server](../compiler/src/lsp_query.fl) uses the module name in each symbol ID to skip unrelated files. Searching every module’s declarations took 9.62 ms at p95 on the same project.

| Project and server | Launch to first check (ms) | Type error median / p95 (ms) | Repair median / p95 (ms) |
|---|---:|---:|---:|
| Receipt, `flint lsp` | 4.36 | 0.25 / 0.30 | 0.35 / 0.39 |
| Receipt, `front --lsp` | 14.26 | 0.60 / 0.72 | 0.78 / 0.96 |
| Compiler, `flint lsp` | 118.82 | 24.70 / 29.20 | 74.31 / 80.23 |
| Compiler, `front --lsp` | 353.78 | 6.27 / 7.76 | 47.46 / 54.52 |
| Generated, `flint lsp` | 128.94 | 25.24 / 28.17 | 83.16 / 94.16 |
| Generated, `front --lsp` | 977.77 | 5.58 / 7.81 | 5.64 / 6.90 |
| Directory, `flint lsp` | 92.91 | 20.82 / 22.71 | 20.86 / 22.74 |

## The 0.19.0 baseline measured diagnostics alone

The older run didn’t build a navigation index and used smaller compiler sources. The two releases’ session peaks and compiler timings aren’t matched comparisons.

The self-hosted server met the 10 ms warm p95 target for reporting and clearing errors on receipt and the generated project. On the compiler itself it reported an error in 7 ms at p95, but clearing it took 45 ms. The Zig server met both targets only on receipt.

| Project | Launch to first check (ms) | Type error median / p95 (ms) | Repair median / p95 (ms) | Peak RSS (KiB) |
|---|---:|---:|---:|---:|
| Receipt, `flint lsp` | 3.20 | 0.23 / 0.30 | 0.31 / 0.41 | 3,948 |
| Receipt, `front --lsp` | 11.55 | 0.61 / 0.70 | 0.77 / 0.95 | 2,960 |
| Compiler, `flint lsp` | 89.76 | 22.83 / 26.16 | 67.47 / 78.92 | 59,508 |
| Compiler, `front --lsp` | 325.42 | 6.34 / 7.05 | 36.96 / 44.56 | 23,524 |
| Generated, `flint lsp` | 133.61 | 25.18 / 29.97 | 83.38 / 98.05 | 126,424 |
| Generated, `front --lsp` | 1,098.74 | 5.83 / 8.72 | 5.87 / 8.08 | 77,420 |
| Directory, `flint lsp` | 103.49 | 24.32 / 28.10 | 24.47 / 26.20 | 86,768 |

## Reuse trades first-check time and memory for faster edits

For a like-for-like comparison during 0.19.0 development, the following runs used the same pre-optimization sources and benchmark driver from `84b8122` with both sets of binaries. Times are in milliseconds and peak RSS is in MiB. Launch is one observation per session.

| Project | Repair p95 before → after | Launch before → after | Peak RSS before → after |
|---|---:|---:|---:|
| Receipt, `flint lsp` | 0.45 → 0.63 | 3.10 → 3.91 | 3.8 → 4.0 |
| Receipt, `front --lsp` | 8.31 → 1.12 | 18.41 → 15.44 | 2.9 → 2.9 |
| Compiler, `flint lsp` | 98.25 → 76.20 | 123.36 → 100.07 | 55.8 → 55.7 |
| Compiler, `front --lsp` | 301.77 → 38.16 | 296.21 → 322.48 | 20.3 → 22.0 |
| Generated, `flint lsp` | 384.35 → 92.76 | 523.53 → 155.80 | 121.1 → 123.5 |
| Generated, `front --lsp` | 883.61 → 7.74 | 893.29 → 1,040.57 | 55.4 → 75.6 |
| Directory, `flint lsp` | 36.14 → 26.68 | 115.18 → 92.75 | 84.8 → 84.7 |

The [Flint server](../compiler/src/editor.fl) rechecks the active module and its transitive importers. It keeps one snapshot of the remaining modules per project, including checked bodies and solved contracts. Switching files, changing a dependency on disk or adding the first task import can rebuild that snapshot. The [specializer](../compiler/src/specialize.fl) reuses verified instances by full signature and replays calls, including worker transfer checks. Most generated functions are independent leaves. The compiler has a much larger graph of calls to replay.

The [Zig cache](../src/cache.zig) now holds up to 32,768 entries instead of 4,096, still capped at 32 MiB of payload. This fits the generated project’s 16,384 small functions. Host lookups reuse the hash state for the common compiler, target and runtime header prefix. The measurements combine both changes.

Both servers check only the newest valid edit in a consecutive burst for one document. In 0.19.1 they also stop between phases when a newer full edit arrives. Requests and other documents preserve their order. The driver waits for each diagnostic before sending the next edit, so these numbers exclude the benefit of cancellation.

## Repeat the comparison

On Linux with GNU time, Clang and SQLite development headers, run:

```sh
zig build -Doptimize=fast
(cd compiler && ../zig-out/bin/flint build --release && build/front --build)
python3 bench/editor.py zig-out/bin/flint compiler/build/front
```

The [driver](editor.py) starts each server in turn in a fresh project copy without a build directory. It uses the [front-end generator](frontend.py) for 256 modules with 64 functions each and one importing module. It leaves the OS file cache warm. Only `flint lsp` checks directory because `front` doesn’t support SQLite C imports.

Launch includes GNU time, initialization and the first successful check of `main.fl`. Each subsequent change sends the full source with an added private function returning `False` instead of an `Int`, or a repair with a new integer. After one warm-up pair the driver measures 20 pairs. Timing includes client JSON encoding, pipe transport and decoding the versioned diagnostic. It excludes editor debounce and rendering. The p95 is the 19th sorted sample. Peak RSS is the highest individual process peak for the session, including children, not their sum.

After the last repair, the driver requests the same definition 21 times and verifies the destination file and line. It reports the first request separately from the next 20. The targets are `pricing.calculate_tax`, `resolve.manifest`, `part_0.add_0` and `find_user` respectively.

The driver then requests completion, hover, rename and references at the same position, one character into the function name. It checks the expected name, every edit and reference range, and discards the first of 21 samples per method for warm timings. It doesn’t apply the rename.

The incomplete edit ends in an unfinished expression. After restoring the source, the driver sends the same text with a new version. The two-buffer case edits a caller that depends on a function present only in an unsaved import, then changes its integer again. The signature cases change just that function’s return type from `Int` to `Bool` and back. The driver waits for both the unchanged caller’s error or clearance and the edited dependency’s clean diagnostic.

Three more sessions put definition, completion or semantic tokens first after each edit. Each session cycles three times through a valid edit, a type error, an unfinished function after the target, a repair, a saved dependency change and an unsaved dependency change. The last two cases also edit the caller. Directory has no local dependency, so it skips those cases. The driver moves declarations and adds unique functions to catch stale locations, completions and token ranges.

`check_ms` runs from the first notification through the caller’s diagnostics. `request_ms` measures the next request alone. `edit_to_result_ms` spans both, including any additional checks triggered by a file notification or a second open buffer. The driver writes dependencies to disk outside the timer. It reports all three samples, their median and the maximum request time. Three observations aren’t enough to estimate p95.

A failed check can stop before the compiler verifies the whole program. The repair has to finish. These timings don’t isolate individual phases or measure a backlog of edits. The [protocol tests](../tests/lsp.py) also check that hints and definitions update when the dependency opens and closes.

Measured on 30 December 2026 with two available Intel Xeon CPUs at 2.60 GHz, Linux 6.1 x86-64, glibc 2.41, Zig 0.17.1 and Clang 19.1.7.
