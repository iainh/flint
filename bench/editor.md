# Flint 0.19.0 editor latency

Only receipt met the 10 ms warm p95 target for both reporting and clearing an error. On the generated project, clearing the error took 334 ms at p95. The server handles one change at a time, so edits can queue while a check runs.

| Project | Launch to first check (ms) | Type error median / p95 (ms) | Repair median / p95 (ms) | Peak RSS (KiB) |
|---|---:|---:|---:|---:|
| Receipt | 5.31 | 0.21 / 0.27 | 0.38 / 0.42 | 3,916 |
| Flint compiler | 95.77 | 16.10 / 18.66 | 59.72 / 69.46 | 50,936 |
| Generated, 257 modules | 342.72 | 25.22 / 26.21 | 313.60 / 334.31 | 123,752 |
| Directory, SQLite C imports | 91.60 | 20.22 / 25.41 | 21.34 / 24.20 | 86,948 |

Run `zig build -Doptimize=fast` and `python3 bench/editor.py zig-out/bin/flint` on Linux with GNU time, Clang and SQLite development headers. The [driver](editor.py) starts one server per project in a fresh copy without a build directory. It uses the [front-end generator](frontend.py) for 256 modules with 64 functions each and one importing module. It leaves the OS file cache warm.

Launch includes GNU time, initialization and the first successful check of `main.fl`. Each subsequent change sends the full source with an added private function returning `False` instead of an `Int`, or a repair with a new integer. After one warm-up pair the driver measures 20 pairs. Timing includes client JSON encoding, pipe transport and decoding the versioned diagnostic. It excludes editor debounce and rendering. The p95 is the 19th sorted sample. Peak RSS is the highest individual process peak for the session, including children, not their sum.

A failed check can stop before the compiler verifies the whole program. The repair has to finish. These timings don’t isolate individual phases, measure a backlog of edits or cover public signature changes. The [protocol tests](../tests/lsp.py) check multiple unsaved files and recovery separately.

Measured on 30 December 2026 with two available Intel Xeon CPUs at 2.60 GHz, Linux 6.1 x86-64, glibc 2.41, Zig 0.17.1 and Clang 19.1.7.
