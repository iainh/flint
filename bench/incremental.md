# Flint 0.2.0 incremental builds

Changing the receipt rate checked and generated **one of four functions**. The median resident edit took 19.697 ms, above the 10 ms target. The full link alone took 18.177 ms at the median. An unchanged CLI restart skipped all four body checks and all machine code generation but still linked, so the median wall time barely changed.

Each timing pair is median / p95 in milliseconds. Counts and bytes stayed constant across measured samples. The executable was 50,224 bytes.

| Receipt workload | Wall | Link | Execution | Checked / generated | Bytes written |
|---|---:|---:|---:|---:|---:|
| Clean CLI | 21.815 / 27.065 | 18.127 / 22.831 | 0.929 / 1.214 | 4 / 4 | 120,375 |
| Unchanged CLI restart | 21.762 / 24.217 | 18.219 / 20.488 | 0.941 / 1.579 | 0 / 0 | 115,785 |
| Resident rate change | 19.697 / 23.140 | 18.177 / 21.562 | 0.959 / 1.157 | 1 / 1 | 116,446 |
| Unsaved type error | 0.322 / 0.408 | None | None | 1 / 0 | 0 |

Peak RSS in KiB was 9,218 / 9,252 for the clean CLI and 9,224 / 9,300 for the warm CLI. GNU time reported one peak for each resident session: 9,300 KiB for watch and 3,124 KiB for the editor. These are the largest individual process peaks, including linker children, not sums. Bytes include complete cache records, the staged runtime, object and executable, excluding filesystem metadata and linker scratch space.

## Clean builds cost more on the function chain

The [clean harness](clean.py) measured 20.946 / 24.903 ms for hello world and 51.065 / 65.809 ms for the 1,000-line chain. The chain's median rose from [25.251 ms in 0.1.0](README.md) to 51.065 ms. A cold build now writes a Core record and a native fragment for each of 250 functions. These runs don't isolate the cost of those writes. The chain's median link time was 19.421 ms.

## Reproduce the measurements

Run the [validation commands](../README.md#validate-the-compiler). On 29 December 2026 the Linux 6.1.190+ x86-64 orb had two available Intel Xeon CPUs at 2.60 GHz, glibc 2.41, Zig 0.17.1 (`-Doptimize=fast`), GCC 14.2 and GNU ld 2.44.

The [incremental harness](incremental.py) shuffles four workloads each round with seed 13, discards five warm-ups per workload and reports 50 samples each, with nearest-rank p95. Filesystem caches are warm. Fresh CLI processes start with either no project cache or a cache populated by a previous build. Wall time includes GNU time startup and process exit.

Watch measures saving `pricing.fl` through the publication reply using `watch --stdio`, excluding automatic polling latency. The harness uses rates 15–19 for warm-up and 20–69 for measurement so no edit can reuse an old version. Every native build uses `cc -pie` and runs separately with input `200` to verify the output and status. Editor timing covers sending an unsaved division by `False` through receiving the expected diagnostic at line 2, column 17. The editor checks disk sources again between samples.
