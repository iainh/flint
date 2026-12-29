# Two workers cut self-parse time by 29%

On a two-CPU Linux host, the Flint front end parsed and resolved its own ten modules in 24.8 ms with two workers and 34.8 ms serially. The 257-file project took 40% less time with two workers. The two-file receipt calculator was faster serially. Four workers did not improve median time over two on this host.

| Project | Mode | Median ms | p95 ms | Median MiB/s | Median peak RSS (KiB) |
|---|---|---:|---:|---:|---:|
| Receipt, 664 bytes | Serial | 2.47 | 2.76 | 0.26 | 1,860 |
| Receipt | 2 workers | 2.80 | 3.11 | 0.23 | 1,970 |
| Front end, 67,146 bytes | Serial | 34.79 | 47.22 | 1.84 | 4,506 |
| Front end | 2 workers | 24.80 | 33.39 | 2.58 | 4,894 |
| Generated, 694,869 bytes | Serial | 474.28 | 519.03 | 1.40 | 48,260 |
| Generated | 2 workers | 284.48 | 338.25 | 2.33 | 49,204 |

The [driver](frontend.py) times a fresh process, including GNU time startup, manifest and file reads, lexing, parsing, import resolution, output and cleanup. It checks the file count, exit status and absence of diagnostics. Throughput uses source bytes only. Peak RSS measures resident memory for the process, not cumulative allocation. The generated project contains 256 modules of 64 functions each and one importing module. These results measure the Flint front end alone, not a complete compile or a comparison with Zig.

`--serial` uses `list.map`. `--parallel` uses `task.map` and returns parse errors as values. Both inspect results in path order after parsing. The [parity suite](../tests/frontend.py) makes the earlier file more expensive to scan and checks that it still supplies the diagnostic. It compares tokens, desugared trees and locations against the [Zig reference](../src/frontend_reference.zig) independently of the timing runs.

## Reproduce the 240 samples

Run from the repository root with Zig 0.17.1, Clang, Python 3 and GNU time. This run used Clang 19.1.7, glibc 2.41 and two available x86-64 Intel Xeon CPUs at 2.60 GHz. Each round shuffles the three projects across serial mode and one, two and four workers with seed 13. Discard the first round and report medians and nearest-rank p95 over 20 rounds. The [summary](frontend-summary.csv) includes every configuration and can be regenerated from the [raw samples](frontend.csv).

```sh
zig build -Doptimize=fast
(cd compiler && ../zig-out/bin/flint build --release)
python3 bench/frontend.py compiler/build/front --output frontend.csv > frontend-summary.csv
python3 bench/frontend.py --summary bench/frontend.csv
```
