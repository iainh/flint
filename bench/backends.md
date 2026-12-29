# Flint 0.4.0 backend comparison

LLVM reduced the sales executable by 17% and added 92 ms to the median clean build. The three-row report took about 1.7 ms in either mode. These short runs include process startup and SQLite cleanup, so they don't establish a throughput advantage for either backend.

## Cold project builds

Each pair gives the median and nearest-rank p95. Build time includes publication. Link time includes compiling any C adapters. Run time covers a separate invocation of the published file through exit. Peak RSS is the largest process reported by GNU time, not a sum. Function counts and executable sizes were constant.

| Project and mode | Build (ms) | Link (ms) | Run (ms) | Peak (KiB) | Functions generated | Executable (bytes) |
|---|---:|---:|---:|---:|---:|---:|
| Receipt, development | 21.563 / 28.323 | 17.759 / 23.663 | 0.995 / 1.630 | 9212 / 9300 | 4 | 49,928 |
| Receipt, release | 55.699 / 78.324 | 17.868 / 28.832 | 0.980 / 2.114 | 91108 / 91180 | 4 | 49,224 |
| Directory, development | 169.191 / 226.973 | 86.066 / 119.646 | 4.906 / 5.984 | 98314 / 98392 | 40 | 78,720 |
| Directory, release | 241.454 / 319.318 | 86.771 / 121.395 | 4.933 / 6.282 | 98320 / 98392 | 40 | 60,728 |
| Sales, development | 171.721 / 242.232 | 87.365 / 120.209 | 1.692 / 2.313 | 98320 / 98380 | 53 | 79,296 |
| Sales, release | 263.351 / 345.754 | 87.339 / 120.097 | 1.728 / 2.717 | 98320 / 98364 | 53 | 65,584 |

## Receipt edits still spend most of their time linking

The resident development build regenerated only the edited tax function. Its median link alone exceeded the 10 ms edit target. A warm restart reused all four functions but still linked. All three builds produced 49,928-byte executables. The editor reported an unsaved type error without writing files.

| Case | Wall (ms) | Link (ms) | Run (ms) | Checked / generated | Peak (KiB) |
|---|---:|---:|---:|---:|---:|
| Cold CLI | 21.608 / 26.741 | 17.777 / 22.829 | 0.945 / 1.239 | 4 / 4 | 9216 / 9304 |
| Warm restart | 21.441 / 26.936 | 17.934 / 23.029 | 0.971 / 1.225 | 0 / 0 | 9212 / 9296 |
| Save through publication | 19.365 / 21.181 | 17.822 / 19.674 | 0.959 / 1.197 | 1 / 1 | 9304 (session) |
| Editor diagnostic | 0.290 / 0.402 | None | None | 0 / 0 completed | 3596 (session) |

## Reproduce the measurements

Linux 6.1.190+ x86-64, two virtual Intel Xeon CPUs at 2.60 GHz, glibc 2.41, Zig 0.17.1, GCC 14.2, GNU ld 2.44, Clang 19.1.7 and SQLite 3.46.1. Both scripts shuffled cases each round (seed 13), discarded five warm-ups and recorded 50 samples per case on a warm filesystem. The [comparison](clean.py) started each build in a fresh project and checked receipt input 200, directory ID 7 and the sales fixture. The [incremental run](incremental.py) used separate projects for disk reuse, resident edits and editor requests.

```sh
zig build -Doptimize=fast
python3 bench/clean.py zig-out/bin/flint --compare
python3 bench/incremental.py zig-out/bin/flint
```
