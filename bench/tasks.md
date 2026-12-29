# Generic tasks on the integer workload

The 0.14.0 compiler produced a 656-byte larger executable. Median times fell, but the two-worker p95 rose by 3.46 ms. Both versions finished faster with one worker on this small calculation. These end-to-end timings don’t isolate scheduler cost or predict performance for heavier callbacks.

| Measurement | 0.13.0 median | p95 | 0.14.0 median | p95 |
| --- | ---: | ---: | ---: | ---: |
| Clean release build | 87.80 ms | 96.59 ms | 82.20 ms | 94.34 ms |
| One worker | 49.34 ms | 61.67 ms | 46.40 ms | 61.24 ms |
| Two workers | 67.80 ms | 78.48 ms | 60.53 ms | 81.94 ms |
| Application size | 98,208 B | 98,208 B | 98,864 B | 98,864 B |

## Reproduce the comparison

Use the released Linux x86-64 compilers or build both with Zig 0.17.1 and `-Doptimize=fast`. This run used two logical CPUs on an Intel Xeon at 2.60 GHz and Clang 19.1.7. The baseline executable matched the one in the 0.13.0 release archive.

```sh
python3 bench/tasks.py --baseline /path/to/0.13.0/flint --candidate /path/to/0.14.0/flint --output tasks.csv
```

The [driver](tasks.py) shuffles compiler and run order, discards one warm-up round and records 20 rounds. Each compiler starts with a fresh project and builds through linking. Both worker counts run the same executable. Timing includes process startup, reading the item count, constructing a list of 200,003 integers, applying `x * 13 / 100` with `task.map`, folding the results in order, printing and cleanup. All 80 timed runs matched the independent checksum `25166586`.

Run `python3 bench/tasks.py --summary bench/tasks.csv` to regenerate the [medians and nearest-rank p95](tasks-summary.csv) from the [raw samples](tasks.csv). The [mixed task test](../tests/generic_tasks.py) checks managed results and typed errors separately because 0.13.0 cannot compile that workload.
