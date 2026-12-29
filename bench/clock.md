# Hosting a Flint clock in C

The resident compiler reused both functions after a whitespace edit, but publishing the library and header still took 60.280 ms at the median. External link tools accounted for 58.831 ms. Rebuilding the C host took another 53.930 ms in a separate measurement. Running the linked host through SQLite cleanup took 1.312 ms.

## Linking dominates this two-function example

Values are median / p95 in milliseconds for the [clock library](../examples/clock/src/api.fl) with the development backend. Publication includes both library forms and the header. The link interval covers the partial link, symbol localization, archiving and shared link. The editor received an unsaved type error and published nothing.

| Case | Wall | Link | Functions checked / generated | Bytes written |
| --- | ---: | ---: | ---: | ---: |
| Empty project cache | 63.069 / 77.195 | 59.385 / 73.127 | 2 / 2 | 318,105 |
| Unchanged disk restart | 62.593 / 70.658 | 59.107 / 66.899 | 0 / 0 | 317,098 |
| Resident newline edit | 60.280 / 62.815 | 58.831 / 61.403 | 0 / 0 | 317,098 |
| Editor diagnostic | 0.329 / 0.407 | 0 / 0 | 0 / 0 | 0 |

Each request parsed one file. GNU time reported peak RSS of 58,596 / 58,648 KiB for cold builds and 58,602 / 58,672 KiB for restarts. The watch and editor sessions peaked at 58,684 and 3,720 KiB respectively, including warm-up. These are individual process peaks, not sums across concurrent processes.

## The host link is separate from Flint publication

`make run` rebuilt and ran the host after each publication. The harness then timed the executable directly, forced an archive-only dependency change with `make -W` and checked that an idle Make invocation left the host untouched. These are independent intervals in milliseconds.

| Case | `make run` | Host rebuild | Idle Make | Host through exit |
| --- | ---: | ---: | ---: | ---: |
| Empty project cache | 55.168 / 65.665 | 54.256 / 58.042 | 1.806 / 2.157 | 1.373 / 1.659 |
| Disk restart | 57.735 / 62.058 | 54.509 / 65.387 | 1.811 / 2.448 | 1.297 / 1.482 |
| Resident edit | 55.006 / 75.728 | 53.930 / 56.923 | 1.812 / 2.367 | 1.312 / 2.467 |

The static archive measured 84,216 bytes, the shared library 59,504 bytes, the header 917 bytes and the statically linked Flint host 60,928 bytes. The host uses system SQLite. Every run checked `hours=9,17,17 destroyed=3` and exit status zero.

## Reproduce the run

```sh
zig build -Doptimize=fast
python3 bench/clock.py zig-out/bin/flint --samples 10
```

On 29 December 2026 the orb had two available 2.60 GHz Intel Xeon CPUs, x86-64 Linux 6.1.190+, glibc 2.41, Zig 0.17.1, GCC 14.2, GNU ld 2.44, Clang 19.1.7, GNU Make 4.4.1 and SQLite 3.46.1. The [harness](clock.py) uses Python 3, GNU time and pkg-config. It shuffles the cases with seed 13, discards one warm-up per case and keeps filesystem caches warm. With ten samples, nearest-rank p95 is the maximum. This small library does not establish how much a larger project would gain from caching.
