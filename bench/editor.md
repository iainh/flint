# Flint 0.19.2 editor latency

Both servers met the roadmap targets for **warm completion and hover** on every project they support. The slowest completion took 2.46 ms at p95. These requests followed a definition lookup, so they exclude the first index build after an edit. That cost still matters: the first definition in the generated project took 933 ms in Flint.

| Project and server | Completion median / p95 (ms) | Hover median / p95 (ms) | First definition (ms) | Repair p95 (ms) | Peak RSS (KiB) |
|---|---:|---:|---:|---:|---:|
| Receipt, `flint lsp` | 0.03 / 0.04 | 0.06 / 0.08 | 0.26 | 0.30 | 4,172 |
| Receipt, `front --lsp` | 0.10 / 0.15 | 0.08 / 0.09 | 13.34 | 0.71 | 3,604 |
| Compiler, `flint lsp` | 0.09 / 0.11 | 0.09 / 0.11 | 46.93 | 84.20 | 71,220 |
| Compiler, `front --lsp` | 0.53 / 0.61 | 0.20 / 0.26 | 487.86 | 44.20 | 30,720 |
| Generated, `flint lsp` | 0.78 / 0.90 | 0.13 / 0.21 | 107.95 | 82.23 | 158,632 |
| Generated, `front --lsp` | 2.13 / 2.46 | 0.20 / 0.26 | 932.53 | 8.19 | 102,504 |
| Directory, `flint lsp` | 1.38 / 1.99 | 0.06 / 0.14 | 22.57 | 27.90 | 86,704 |

The [Flint server](../compiler/src/assist.fl) answers completion and signature requests from parsed documents without building the navigation index. The [Zig server](../src/lsp_navigation.zig) builds that index if it’s missing. Neither server met the 10 ms repair target on the compiler. The compiler sources grew between releases, so the two runs measure different workloads.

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

In 0.19.2 the driver then requests completion and hover at the same position, one character into the function name. It checks that each response includes the expected name and discards the first of 21 samples per method. This measures repeated requests in a valid file, not completion after every keystroke.

A failed check can stop before the compiler verifies the whole program. The repair has to finish. These timings don’t isolate individual phases, measure a backlog of edits or cover public signature changes. The [protocol tests](../tests/lsp.py) check multiple unsaved files and recovery separately.

Measured on 30 December 2026 with two available Intel Xeon CPUs at 2.60 GHz, Linux 6.1 x86-64, glibc 2.41, Zig 0.17.1 and Clang 19.1.7.
