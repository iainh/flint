# Flint 0.5.1 measurements

An 800-edge caller-first chain took **9.4 ms** to check in a warm editor, down from **950 ms** in 0.5.0. Clean C projects took longer because Flint now rechecks headers before caching new declarations and publishing outputs.

## Declaration order no longer dominates editor time

The [chain benchmark](chains.py) moves the same annotated functions into reverse order. Each private function calls the next, ending at a public function that may suspend. The old checker repeatedly scanned the program. The [new checker](../src/contracts.zig) follows reverse dependencies from possible suspension points.

| Calls | 0.5.0 caller first | 0.5.0 callee first | 0.5.1 caller first | 0.5.1 callee first |
|---:|---:|---:|---:|---:|
| 200 | 22.08 ms | 2.45 ms | 3.39 ms | 2.44 ms |
| 400 | 130.18 ms | 5.26 ms | 4.76 ms | 6.76 ms |
| 800 | 950.24 ms | 11.83 ms | 9.37 ms | 9.53 ms |

Each cell is the median `total_ns` of five checks after one warm-up. The harness rejects parse or Core cache misses. This measures the whole compiler request after reading the project, including specialization and verification. It excludes JSON transport and linking.

## Keeping a fallback can force a copy per edit

The [array benchmark](arrays.py) fills an array of integers, then checks the sum. Both columns use 0.5.1. The fallback keeps the original array alive for the `Error` branch of `array.set`. `array.set_or_keep` can reuse an unshared buffer and returns it unchanged on a bounds miss. A live snapshot still requires a copy.

| Backend | Slots | Explicit fallback | `set_or_keep` |
|---|---:|---:|---:|
| Development | 16,384 | 54.17 ms | 1.79 ms |
| Development | 32,768 | 214.50 ms | 3.28 ms |
| LLVM | 16,384 | 55.00 ms | 1.39 ms |
| LLVM | 32,768 | 217.41 ms | 2.27 ms |

These are medians of five native processes including startup, initialization, checksum and cleanup. They exclude compilation. The Core interpreter retains arguments and doesn't promise in-place updates.

## Header checks cost time on clean builds

In a separate comparison of seven empty-cache development builds after one warm-up, median compiler time rose from 186 to 222 ms for directory and from 171 to 222 ms for sales. Receipt, which imports no C headers, took 26 and 18 ms respectively. These are `total_ns` samples, not process wall times. The extra Clang probes check transitive includes and optional headers, including newly created files. They detect changes between probes, not a change reverted before the next probe.

With directory idle for five seconds after its first successful build, a wrapper counted 37 Clang launches in 0.5.0 and four in 0.5.1. Flint now checks headers about once a second. An [editor regression test](../tests/incremental.py) checks that two unchanged requests share one AST dump without creating a build directory.

## Full linking still dominates receipt edits

The [incremental benchmark](incremental.py) measured a median 19.04 ms from save through publication, including 17.52 ms running the linker driver. An unsaved type error took 0.33 ms through the editor protocol. In a separate comparison, alternating `cc -fuse-ld=bfd` and `cc -fuse-ld=mold` gave median link times of 17.16 and 20.05 ms respectively. We discarded five warm-ups per linker, timed 30 builds each and checked the receipt output after every link. This small project gave no reason to switch linkers.

The [clean benchmark](clean.py) measured these median wall times over 50 builds per case after five warm-ups. These runs preceded the final diagnostic wording change.

| Project | Development | LLVM |
|---|---:|---:|
| Receipt | 24 ms | 62 ms |
| Directory | 264 ms | 341 ms |
| Sales | 269 ms | 361 ms |
| Tiles | 262 ms | 418 ms |

## Reproduce the benchmarks

The Linux x86-64 orb had two available Intel Xeon CPUs at 2.60 GHz, glibc 2.41, Zig 0.17.1, GCC 14.2, GNU ld 2.44, mold 2.37.1 and Clang 19.1.7. Build both compiler versions with `zig build -Doptimize=fast` and keep a separate copy of 0.5.0. Run these commands from the 0.5.1 checkout:

```sh
python3 bench/chains.py /path/to/flint-0.5.0
python3 bench/chains.py zig-out/bin/flint
python3 bench/arrays.py zig-out/bin/flint
python3 bench/incremental.py zig-out/bin/flint
python3 bench/clean.py zig-out/bin/flint --compare
xvfb-run -a python3 bench/clean.py zig-out/bin/flint --tiles
```
