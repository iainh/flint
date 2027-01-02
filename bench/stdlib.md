# Buffered output cuts copying, but scanning still allocates per item

Building the same 85,844 bytes from 2,048 lines took 0.123 ms with a writer and 2.153 ms with repeated concatenation. The writer grows geometrically and reuses storage when it owns the only reference. Concatenation copies the entire prefix every time. The writer measurement includes `finish` and assumes no saved snapshots.

| Runtime operation | Input or output bytes | Median ms | p95 ms | Median MiB/s | Allocations | Bytes requested |
|---|---:|---:|---:|---:|---:|---:|
| Concatenate 2,048 lines | 85,844 | 2.153 | 2.378 | 38.0 | 2,049 | 86,751,615 |
| Write 2,048 lines | 85,844 | 0.123 | 0.183 | 668.3 | 14 | 348,477 |
| Write 32,768 lines | 1,452,340 | 2.055 | 2.714 | 673.8 | 18 | 5,647,293 |
| Read each byte | 1,943,860 | 106.339 | 118.440 | 17.4 | 1,943,860 | 77,754,400 |
| Decode each scalar | 1,943,860 | 160.937 | 178.940 | 11.5 | 3,494,504 | 153,758,176 |
| Hash the whole string | 1,943,860 | 2.500 | 2.609 | 741.5 | 0 | 0 |

`bytes.get` boxed a `Result` for every byte. Flint 0.24 [replaced that C function](bootstrap.md#bytesget-is-ordinary-flint) and the driver no longer times it. `bytes.decode` boxes both a `Rune` and a `Result` for each of 1,747,252 scalars. Measure these costs in the Flint lexer before choosing between bulk scanning and compiler optimizations. These are direct C runtime measurements, not parser timings.

## Reproduce the measurements

Run from the source checkout on Linux. This run used GCC 14.2.0 with `-O3`, glibc 2.41 and an x86-64 Intel Xeon at 2.60 GHz. The [driver](stdlib.py) generates 32,768 functions with multilingual comments and separate output lines. It shuffles five cases per round with seed 13, discards a warm-up round and reports nearest-rank p95 over 20 rounds. Each sample runs in a fresh process.

```sh
python3 bench/stdlib.py --samples 20 --output stdlib.csv > stdlib-summary.csv
python3 bench/stdlib.py --summary bench/stdlib.csv
```

The [harness](stdlib.c) excludes input preparation and process startup. It checks output byte for byte, compares scans with Python checksums and verifies hash stability and sensitivity to a changed suffix. GNU ld wrappers count allocation requests in linked objects, including the full new size of each `realloc`. They exclude internal libc calls. Requested bytes are cumulative, not peak memory. See the [raw samples](stdlib.csv) and [summary](stdlib-summary.csv).
