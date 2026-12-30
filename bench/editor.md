# Flint 0.19.0 editor latency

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

The table above checks the current compiler. For a like-for-like comparison, the following runs used the same pre-optimization sources and benchmark driver from `84b8122` with both sets of binaries. Times are in milliseconds and peak RSS is in MiB. Launch is one observation per session.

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

Both servers check only the newest valid edit in a consecutive burst for one document. Requests, other documents and partial frames end a burst. Neither server cancels a check already in progress. The driver waits for each diagnostic before sending the next edit, so the numbers above exclude this benefit.

## Repeat the comparison

On Linux with GNU time, Clang and SQLite development headers, run:

```sh
zig build -Doptimize=fast
(cd compiler && ../zig-out/bin/flint build --release && build/front --build)
python3 bench/editor.py zig-out/bin/flint compiler/build/front
```

The [driver](editor.py) starts each server in turn in a fresh project copy without a build directory. It uses the [front-end generator](frontend.py) for 256 modules with 64 functions each and one importing module. It leaves the OS file cache warm. Only `flint lsp` checks directory because `front` doesn’t support SQLite C imports.

Launch includes GNU time, initialization and the first successful check of `main.fl`. Each subsequent change sends the full source with an added private function returning `False` instead of an `Int`, or a repair with a new integer. After one warm-up pair the driver measures 20 pairs. Timing includes client JSON encoding, pipe transport and decoding the versioned diagnostic. It excludes editor debounce and rendering. The p95 is the 19th sorted sample. Peak RSS is the highest individual process peak for the session, including children, not their sum.

A failed check can stop before the compiler verifies the whole program. The repair has to finish. These timings don’t isolate individual phases, measure a backlog of edits or cover public signature changes. The [protocol tests](../tests/lsp.py) check multiple unsaved files and recovery separately.

Measured on 30 December 2026 with two available Intel Xeon CPUs at 2.60 GHz, Linux 6.1 x86-64, glibc 2.41, Zig 0.17.1 and Clang 19.1.7.
