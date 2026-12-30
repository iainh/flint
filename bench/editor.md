# Flint 0.19.0 editor latency

Both servers met the 10 ms warm p95 target only on receipt. On the compiler itself, the self-hosted server took about three times as long to clear an error at p95 but used 64% less peak memory. Both servers handle one change at a time, so edits can queue while a check runs.

| Project | Launch to first check (ms) | Type error median / p95 (ms) | Repair median / p95 (ms) | Peak RSS (KiB) |
|---|---:|---:|---:|---:|
| Receipt, `flint lsp` | 5.79 | 0.37 / 0.46 | 0.57 / 0.65 | 4,036 |
| Receipt, `front --lsp` | 11.94 | 5.52 / 5.60 | 7.57 / 7.73 | 2,948 |
| Compiler, `flint lsp` | 131.08 | 19.76 / 23.01 | 73.21 / 88.77 | 57,132 |
| Compiler, `front --lsp` | 286.62 | 92.32 / 100.43 | 249.62 / 269.36 | 20,828 |
| Generated, `flint lsp` | 357.72 | 24.67 / 26.24 | 324.65 / 340.27 | 123,836 |
| Generated, `front --lsp` | 906.45 | 114.97 / 126.24 | 757.97 / 825.26 | 56,636 |
| Directory, `flint lsp` | 81.59 | 20.48 / 26.80 | 20.91 / 27.36 | 87,024 |

## Successful edits repeat most of the compiler work

The [Flint server](../compiler/src/editor.fl) reuses unchanged parses but checks the whole project, including the standard library. In a separate run, monotonic timestamps around the three calls in `check_project` showed where the 20 warm repairs spent time. On the compiler, type checking averaged 99 ms, contract analysis 56 ms and specialization including verification 82 ms. On the generated project they averaged 350, 113 and 278 ms respectively. Reusing checked bodies would require invalidating them when imported types or contracts change.

The Zig server caches checked functions, but the generated project exceeds its 4,096-entry limit. In a separate experiment, raising the limit to 32,768 while keeping the 32 MiB data cap and reusing the invariant part of each cache key cut generated repair p95 from 340 to 84 ms. Peak RSS rose from 123,836 to 126,336 KiB. The experiment changed both variables together. Neither change is in the candidate.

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
