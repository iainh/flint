# Flint 0.5.0 measurements

LLVM reduced the tile editor from 108,232 to 71,032 bytes, a 34% reduction. Its median clean build took 150 ms longer. The window benchmark measures startup through shutdown, including the delay before the driver sends Escape. It cannot tell us how long a click takes to paint or how quickly the editor renders frames.

## The tile editor builds 51 functions in each mode

Each pair shows the median and nearest-rank p95. The [clean benchmark](clean.py) starts a fresh process with an empty project cache on a warm filesystem. Build time includes executable publication. Link time includes compiling the C adapter. Peak RSS measures the largest build process, not their sum.

| Mode | Build (ms) | Link (ms) | Open through exit (ms) | Peak (KiB) |
|---|---:|---:|---:|---:|
| Development | 186.600 / 222.166 | 85.529 / 116.098 | 548.443 / 560.718 | 100284 / 100340 |
| Release | 336.228 / 374.928 | 85.529 / 105.926 | 547.671 / 563.207 | 100284 / 100328 |

The separate [interaction test](../tests/tiles.py) paints two tiles, undoes the second edit and paints a third. For a cleanup check, we linked the generated object and runtime with GNU ld's `--wrap=malloc` and `--wrap=free`. The peak number of live allocations was 33 with integer hashing and 29 with a constant hash. All four combinations of backend and policy ended with zero. These counts exclude allocations inside shared libraries such as raylib.

## Receipt edits still spend most of their time linking

The [incremental benchmark](incremental.py) changes one tax rate per edit. The median resident edit missed the 10 ms target. The link alone took 17.584 ms. The editor reported an unsaved type error without generating code or writing files. Each executable was 51,280 bytes.

| Case | Wall (ms) | Link (ms) | Run through exit (ms) | Functions checked / generated | Peak (KiB) |
|---|---:|---:|---:|---:|---:|
| Cold CLI | 21.701 / 28.462 | 17.880 / 23.727 | 0.968 / 1.346 | 4 / 4 | 9204 / 9280 |
| Warm restart | 21.130 / 30.757 | 17.471 / 26.049 | 0.946 / 1.347 | 0 / 0 | 9204 / 9300 |
| Save through publication | 19.154 / 24.956 | 17.584 / 23.201 | 0.984 / 1.333 | 1 / 1 | 9304 (session) |
| Editor diagnostic | 0.302 / 0.436 | None | None | 0 / 0 completed | 3616 (session) |

## Reproduce both runs

Linux 6.1.190+ x86-64, two virtual Intel Xeon CPUs at 2.60 GHz, glibc 2.41, Zig 0.17.1, GCC 14.2, GNU ld 2.44, Clang 19.1.7 and raylib 5.5 under Xvfb with software OpenGL. Each script shuffled cases per round (seed 13), discarded five warm-ups and measured 50 runs per case.

```sh
zig build -Doptimize=fast
xvfb-run -a python3 bench/clean.py zig-out/bin/flint --tiles
python3 bench/incremental.py zig-out/bin/flint
```
