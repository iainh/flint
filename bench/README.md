# Flint 0.1.0 clean builds

The receipt calculator took **22.482 ms** to build and **1.013 ms** to run at the median. The full link accounted for most of the build time in all three projects. Hello world missed the 10 ms median target and the 1,000-line chain missed 20 ms. The [roadmap](../ROADMAP.md#what-measurements-can-change) requires measurements, not a particular time.

Each pair is median / p95. The function count and executable size stayed constant across all 50 measured builds per project.

| Project | Build through publication (ms) | Full link (ms) | Execution (ms) | Peak RSS (KiB) | Functions rebuilt | Executable (bytes) |
|---|---:|---:|---:|---:|---:|---:|
| Hello world | 22.726 / 27.242 | 19.876 / 24.582 | 1.002 / 1.386 | 9,220 / 9,292 | 1 | 45,400 |
| 1,000 lines | 25.251 / 30.536 | 20.322 / 25.778 | 1.022 / 1.248 | 9,440 / 9,512 | 250 | 110,776 |
| Receipt | 22.482 / 27.583 | 19.735 / 24.223 | 1.013 / 1.376 | 9,198 / 9,312 | 4 | 50,224 |

## Reproduce the run

On 29 December 2026 the reference orb had two available Intel Xeon CPUs at 2.60 GHz, Linux 6.1.190+ x86-64, glibc 2.41, Zig 0.17.1, GCC 14.2.0 and GNU ld 2.44. From the repository root, with Python 3 and GNU time installed:

```sh
zig build -Doptimize=fast
python3 bench/clean.py zig-out/bin/flint
```

The [harness](clean.py) shuffles the projects each round with seed 13, discards five warm-ups per project and takes the 48th sorted sample for p95. Each build starts a fresh process with warm filesystem caches and no project cache. Version 0.1 has no resident or incremental mode. Every build repeats all checks, code generation and linking.

Wall time includes GNU time startup, compiler startup, debug and unwind data, `cc -pie`, publication and process exit. The link interval covers the `cc` invocation alone. Peak RSS is the largest individual process peak reported by GNU time, not the sum of concurrent processes. Execution includes startup, I/O and cleanup. The harness checks exit status and stdout separately for `Hello, world!`, `31125` and `tax=26 total=226` with input `200`.
