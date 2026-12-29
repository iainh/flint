# Flint 0.11.0 skips unchanged development links

The median unchanged CLI build fell from 25.44 to 3.09 ms for receipt and from 69.08 to 3.36 ms for clock. Both wrote zero bytes on reuse. The unchanged clock archive also let Make skip rebuilding the C host: `make run` fell from 60.27 to 2.81 ms, measured separately.

## Edits still pay for a full link

Times are milliseconds. Wall shows median / p95. The other columns show medians for 0.10.0 → 0.11.0. Publication excludes link tools, subtracted per sample. Wall includes other work such as ownership checks and CLI startup. The two versions ran separately, so changes in full-link times can reflect machine load. Recording dependencies added publication work on misses.

| Workload | 0.10 wall | 0.11 wall | Check | Codegen | Link | Publish |
|---|---:|---:|---:|---:|---:|---:|
| Receipt clean | 25.21 / 30.37 | 21.01 / 25.63 | .85 → .70 | .35 → .32 | 21.06 → 17.10 | .36 → .70 |
| Receipt restart | 25.44 / 30.21 | 3.09 / 3.74 | .56 → .48 | .16 → .13 | 21.36 → 0 | .63 → .33 |
| Receipt rate edit | 21.85 / 26.97 | 19.46 / 23.21 | .42 → .34 | .19 → .15 | 20.08 → 17.37 | .60 → 1.07 |
| Clock clean | 65.57 / 83.43 | 60.05 / 70.97 | .67 → .55 | .14 → .13 | 61.93 → 55.66 | .49 → 1.27 |
| Clock restart | 69.08 / 78.80 | 3.36 / 3.94 | .46 → .44 | .05 → .05 | 64.09 → 0 | .79 → .58 |
| Clock offset edit | 64.21 / 72.65 | 58.74 / 64.98 | .37 → .32 | .10 → .10 | 62.35 → 56.51 | .78 → 1.39 |

Clean and restart use fresh processes with empty and primed project caches respectively. Edits time a source write through the resident watch reply. Each edit regenerates one function. The receipt edit still exceeds the 10 ms target.

The [reuse check](../src/link_cache.zig) assumes a trusted build directory and a stable system installation during each link. It recognizes the Debian-style x86-64 GCC 12+ layout with `libexec` and GNU ld.bfd. It tracks tools and system dependencies by path, inode and change time, hashes project inputs and reads back every output under the publication lock. It skips reuse for external C imports, custom drivers and release builds. [Regression tests](../tests/relink.py) cover damaged outputs with restored timestamps, late headers and competing executables.

## The system linker won both comparisons

Keep `cc` and its default linker. GNU ld 2.44 was fastest here. Each driver wrapper passes `-fuse-ld` and forces a full link even on unchanged restarts. These are fresh CLI wall times through publication and exit, median / p95 in ms. Each receipt ran outside the timer. Both clock libraries ran through a SQLite host that checked the hours and destructor count.

| Linker | Receipt edit | Receipt unchanged | Clock edit | Clock unchanged |
|---|---:|---:|---:|---:|
| GNU ld 2.44 | 21.71 / 28.84 | 21.24 / 29.54 | 66.63 / 82.67 | 68.52 / 89.19 |
| LLD 19.1.7 | 28.22 / 36.29 | 27.89 / 34.24 | 88.50 / 114.06 | 87.27 / 109.18 |
| mold 2.37.1 | 24.86 / 33.62 | 24.04 / 33.34 | 77.17 / 98.97 | 76.23 / 96.80 |

## Keep patching experimental

With GNU ld, the fastest full-link path in the resident experiment, a receipt rate edit took 18.48 / 19.98 ms versus 2.85 / 3.22 ms for a patch. The [prototype](patching.py) needs two untimed links to locate a single immediate byte, disables build IDs on both paths and assumes fixed tools and libraries. It copies an immutable image into a fresh staging file. It cannot repair arbitrary relocations, debug information or unwind tables. That limits the result to this fixture.

Every patched image matched a fresh link byte for byte and produced the expected receipt. All three linkers passed an interrupted staging write, ten alternating edits with running and pinned readers and full-link fallbacks for a changed divisor and a growing function. Production Flint still links every source edit.

## Reproduce the comparison

Linux x86-64, two virtual CPUs, Intel Xeon 2.60 GHz, glibc 2.41, GCC 14.2, Zig 0.17.1, `zig build -Doptimize=fast`. Use the 0.11 scripts with each compiler for the first two commands. Run the last two with 0.11. The filesystem was warm. The scripts shuffle cases with seed 13 and use five warm-ups and 50 samples except for clock's one warm-up and ten samples, where p95 is the maximum.

```sh
python3 bench/incremental.py zig-out/bin/flint
python3 bench/clock.py zig-out/bin/flint --samples 10
python3 bench/linkers.py zig-out/bin/flint --samples 50
python3 bench/patching.py zig-out/bin/flint
```
