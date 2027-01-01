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

## Polling cancellation without the queue lock

With two workers, removing the per-item mutex cut median wall time by 51% for cheap integer callbacks. The uneven managed workload took 6% less time with two workers and about the same time with one. The cheap workload still gained little from adding a second worker to the new build.

| Work | Workers | Median ms, old → new | p95 ms, old → new | Median peak RSS KiB, old → new |
| --- | ---: | ---: | ---: | ---: |
| Cheap | 1 | 48.55 → 43.14 | 59.51 → 53.36 | 24,658 → 24,658 |
| Cheap | 2 | 85.82 → 42.44 | 100.27 → 55.35 | 24,672 → 24,662 |
| Uneven | 1 | 109.62 → 110.26 | 122.06 → 125.37 | 42,480 → 42,204 |
| Uneven | 2 | 104.82 → 98.14 | 122.33 → 110.12 | 42,482 → 42,210 |

Booth and Lane’s [An Adaptive Self-Scheduling Loop Scheduler](https://arxiv.org/abs/2007.07977) uses adaptive chunks and work stealing to balance scheduling overhead against irregular work. Flint already shrinks claims near the tail. Larger claims wouldn’t reduce the mutex traffic here: a runner must check cancellation before **each** callback, even inside a claim. We kept the claim policy and check the group and its ancestors with atomic loads. Admission, cancellation writes and joins still use the queue lock.

The uneven case also saves one ownership byte per item. An infallible managed-to-managed map owns a reference in every slot after join, even on cancellation. The measured RSS difference is smaller than the 400,003-byte allocation because peak RSS measures the whole process. The comparison includes both changes and doesn’t isolate their effects on managed callbacks.

Build revision `085692f` and the changed tree with Zig 0.17.1 (`zig build -Doptimize=fast`). Run `python3 bench/tasks_pool.py OLD_FLINT NEW_FLINT` three times on Linux with GNU time. Each [batch](tasks-pool.csv) built fresh `--release` executables with Clang 19.1.7, discarded one shuffled warm-up round and timed 20 shuffled rounds on two logical Xeon CPUs at 2.60 GHz. The table pools 60 samples per cell and uses nearest-rank p95.

Wall time includes GNU time, startup, creating 400,003 items, mapping, folding in order and cleanup. The cheap case uses the integer expression above. The uneven case returns the original box except on every 97th item, where it runs 1,024 modular arithmetic steps and returns a new box. All 480 measured runs matched the independent checksums. These timings don’t measure map alone or predict scaling beyond two workers.

## Ready CPU jobs and external submissions

The shared queue handled 393,979 uneven jobs per second with four workers. The median external p95 was 468 µs, compared with 427 µs for jobs submitted by a worker. With two workers, the gap widened to 387 µs. Keep the shared queue until a per-worker Chase–Lev implementation improves throughput without worsening external or worker delays on the same workload. These measurements establish a baseline, not a comparison with work stealing.

| Work | Workers | Elapsed (ms) | Jobs/s | Worker p95 (µs) | External p95 (µs) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cheap | 1 | 128.53 | 63,756 | 2,214 | 1,643 |
| Cheap | 2 | 23.51 | 348,466 | 503 | 691 |
| Cheap | 4 | 19.17 | 427,276 | 211 | 231 |
| Uneven | 1 | 203.35 | 40,285 | 2,823 | 2,746 |
| Uneven | 2 | 47.90 | 171,033 | 1,220 | 1,607 |
| Uneven | 4 | 20.79 | 393,979 | 427 | 468 |

The [driver](pool_queue.c) starts one worker callback and one external submitter together. Each submits 32 groups of 128 fresh CPU jobs, joining each group before starting the next. Cheap jobs run 64 xorshift steps. Every eighth uneven job runs 8,192 steps instead. No pinned continuations enter the ready queue. With one worker the parent can keep its permit while helping its own children, so these times include contention between the two submitters.

Elapsed time starts before submitting the parent and ends after both submitters finish. Each delay starts before admission and ends on callback entry. The table reports medians of 40 rounds per cell, with nearest-rank p95 calculated separately for each submitter in each round. All 8,192 results per round matched the serial computation. The [raw samples](pool-queue.csv) include two batches in opposite worker-count orders. Each process discards one warm-up per workload.

Run from the repository root. The baseline used `src/pool.c` at `48ae8f2`, Clang 19.1.7 and four logical Intel Xeon CPUs at 2.60 GHz on x86-64 Linux.

```sh
clang-19 -O2 -std=c11 -pthread -Isrc bench/pool_queue.c src/pool.c -o build/pool_queue
for n in 1 2 4 4 2 1; do FLINT_WORKERS=$n build/pool_queue; done
```

## Actor state reuse and scope cleanup

The [server](actor_state.fl) reused its array on all 1,000 exclusive edits and copied it on all 1,000 edits with a live snapshot. Both compilers gave the same counts in development and release builds with one and four workers on x86-64 Linux.

Each round starts with a reply that shares the server’s 1,024-element array. The caller keeps that snapshot while two messages update slots 0 and 1 in order. The first edit must copy the array. The second can reuse the new buffer. A FIFO call returns the next snapshot before the caller checks both slots in both versions. The [counter](actor_state.c) compares the input and output addresses of `fl_array_set_or_keep` without retaining the array. It counts buffer reuse, not allocations for messages or replies.

In a separate scope, two servers store each other’s mailboxes. Calls confirm both links before scope exit. Both stop callbacks observed a linked peer and completed before the scope returned. AddressSanitizer and LeakSanitizer reported no errors in the eight instrumented runs.

Run from the repository root with compilers built from this checkout:

```sh
python3 tests/actor_state.py zig-out/bin/flint
python3 tests/actor_state.py compiler/build/front
```

The [test](../tests/actor_state.py) runs each compiler’s executable first. On Linux with GCC and `libasan`, it also relinks the generated `program.o` with the counter and a sanitizer-instrumented C runtime (GCC 14.2 here). Other hosts run only the snapshot and cleanup assertions.
