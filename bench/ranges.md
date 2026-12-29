# A single sign test cut batch time by 40%

Flint 0.13.0 ran the [unchanged batch](compare/flint.py) in **2.93 ms** at the median, down from 4.88 ms in 0.12.0. Compiling it with `--release` took **3.95 ms longer**. The executable stayed at 52,344 bytes. These results describe one signed countdown, not all Flint programs.

Each pair is median / p95 across 20 shuffled rounds. [Raw timings](ranges.csv) and the [full summary](ranges-summary.csv) include the 22-million-item runs and file sizes.

| Countdown | 2 million items (ms) | Additional item (ns) | Clean release build (ms) |
|---|---:|---:|---:|
| Flint 0.12.0 | 4.88 / 7.11 | 2.07 / 2.57 | 60.59 / 70.27 |
| Local proofs only | 4.80 / 5.89 | 2.09 / 2.84 | 61.12 / 72.76 |
| Flint 0.13.0 | 2.93 / 5.45 | 1.13 / 2.11 | 64.54 / 71.20 |
| Zig 0.17.1 ReleaseSafe | 5.34 / 7.74 | 2.29 / 2.65 | Not measured |
| Blood 0.0.26 | 2.50 / 5.61 | 0.92 / 1.24 | Not measured |
| Roc 0.1.0 | 2.70 / 4.77 | 0.94 / 1.48 | Not measured |

These external controls count down from `n` to 1. The [original comparison](compare/README.md) counts up in those languages and uses Zig ReleaseFast. Flint and Zig here use checked signed integers. Blood and Roc use unsigned integers. Only the positive inputs match, and the timing distributions overlap.

## The recursive arm alone cannot prove the sign

The zero test establishes `i != 0`. A negative `i` also passes that test. In the baseline and local-only x86-64 loops, Clang emitted two sign corrections per iteration. After a single entry test, the nonnegative loop uses unsigned multiplication and shifts without those corrections. The accumulator addition still branches on overflow. The signed fallback retains both the decrement and addition checks.

The [eligibility check](../src/countdown.zig) requires a zero exit and a unit decrement on every recursive path. The [emitter](../src/llvm_backend.zig) only duplicates a loop when the new range proof permits unsigned division or remainder. The speedup justified that restriction. Local analysis alone left the batch loop's instructions unchanged.

The controls returned 1,298,880,000 for two million items and 223,337,623 after replacing the tax call with `(i % 97) * 7 / 3`. Counting up from 1 gave the original sum. `-101 % 97` returned −4. Starting the original loop at the minimum `Int` trapped at `src/main.fl:7:16`; starting at 10 with the maximum accumulator trapped at `7:27`. Both reported integer overflow and exited with status 70 at all three stages. See the [three-mode tests](../tests/ranges.py) for additional boundaries and joins.

## Clang accounts for most of the extra build time

The 6.5% median batch build increase crossed the 5% review threshold. In [40 more shuffled rounds](ranges-build.csv), clean builds took 59.97 / 62.23 ms at baseline and 64.02 / 68.04 ms with the guard. Compiling the captured LLVM alone took 41.50 / 43.79 and 45.19 / 47.48 ms respectively. That 3.68 ms median difference explains most of the 4.05 ms gap. The local-only stage took 60.25 / 62.25 ms overall and 41.15 / 44.50 ms in Clang.

For that follow-up, discard one warm-up, shuffle the three stages with Python seed 130 and time each fresh build, verify input 10007, then replay the corresponding captured `.ll` with `clang --target=x86_64-linux-gnu -x ir -O2 -fPIC -c input.ll -o -`. Use `seven.timed` on CPU 0 for both commands. The local-only compiler's longer checkout path added 32 bytes of debug information. Its batch object had the same text size as the baseline.

| Unrelated control | Clean release build (ms) | Launch through exit (ms) | Bytes |
|---|---:|---:|---:|
| Receipt, baseline | 53.30 / 60.70 | 1.90 / 2.12 | 52,312 |
| Receipt, local only | 53.76 / 62.71 | 1.89 / 2.55 | 52,344 |
| Receipt, guarded | 54.17 / 66.75 | 1.87 / 2.37 | 52,312 |
| Chain, baseline | 63.03 / 90.03 | 1.87 / 2.82 | 52,608 |
| Chain, local only | 62.42 / 76.45 | 1.86 / 2.39 | 52,640 |
| Chain, guarded | 61.86 / 82.92 | 1.81 / 2.21 | 52,608 |

## Reproduce the comparison

Use the [same machine and tools](compare/method.md) as the seven-language run: Debian 13, two Intel Xeon CPUs at 2.60 GHz and Clang 19.1.7. Build each compiler with Zig 0.17.1 and `zig build -Doptimize=fast` at `v0.12.0`, [the local-only revision](https://github.com/iainh/flint/commit/6afdacbf40cfa8b264211685a93d227cb8d414fb) and `v0.13.0`. Save each `zig-out/bin/flint` under the corresponding name below. From the v0.13.0 checkout:

```sh
taskset -c 0 python3 bench/ranges.py --baseline ./baseline --local-only ./local --guarded ./guarded --languages zig blood roc --output run.csv
python3 bench/ranges.py --summary run.csv
```

The [harness](ranges.py) discards a full warm-up and shuffles each round with seed 13. Flint builds use fresh projects and warm filesystem caches. External controls reuse one optimized binary each. All results must match the independent checksum and exit successfully. For each batch input the process gets 500 ms to reach its input read, without a readiness handshake. Timing covers input delivery through exit. Subtract the 2-million time from the 22-million time in each round and divide by 20 million before ranking. The p95 is the 19th sorted observation out of 20.
