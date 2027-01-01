# Concurrent SQLite lookups

With one CPU permit, the [self-test](../examples/lookup/src/main.fl) completed nine lookups while the tenth waited inside SQLite. With the two connections on `flint/actor` native owners, the median time from requesting cancellation to observing the finalized statement was 0.582 ms (p95 0.700 ms) over 20 runs on 1 January 2027. That interval includes the other nine replies. It excludes the initial 1 ms timer, the cancelled reply's trip over TCP and connection shutdown. The process times below include all three.

## The queue filled without losing a result

The regular connection refused admission 23 times at the median (p95 23). These are retries, not distinct requests. The [native owner](../src/native_owner.c) counts each unread completion against its capacity of one until the driver takes the reply. Even a finished query can therefore fill the one-slot queue. The driver retries after processing events instead of sleeping on the queue.

In a separate 100-exchange run with one CPU permit, Linux `/proc/<pid>/task/*/wchan` showed the driver waiting in `ep_poll` and four threads waiting on futexes. Two threads own SQLite connections. The CPU pool keeps one worker and one spare across exchanges. Wrapping `pthread_create` and querying `pthread_getattr_np` showed 8 MiB per new stack, or 32 MiB of concurrent stack reservations beyond the main thread. This measures virtual space, not resident pages. The run included 1, 10 and 64 requests.

Native waits suit the two thread-affine connections. Socket operation records let all clients share one waiting thread. A fibre per client would need a stack policy and still couldn't move an active SQLite call off its owner. This experiment didn't benchmark fibres or select a general suspension mechanism.

## A warm build still links

Median / p95 in milliseconds, using the development backend. The resident edit alternates trailing newlines. It measures publication without a semantic change. The editor receives an unsaved type error and writes nothing.

| Case | Wall | Link | Checked / generated functions | Bytes written | Process through exit |
| --- | ---: | ---: | ---: | ---: | ---: |
| Empty cache | 225.689 / 233.387 | 90.921 / 99.536 | 23 / 23 | 364,604 | 5.215 / 6.100 |
| Disk restart | 152.793 / 179.073 | 92.739 / 115.098 | 0 / 0 | 301,147 | 5.042 / 5.677 |
| Resident edit | 151.214 / 156.372 | 92.350 / 96.125 | 0 / 0 | 301,147 | 5.369 / 5.648 |
| Editor diagnostic | 28.221 / 33.585 | 0 / 0 | 0 / 0 | 0 | No executable |

Each case parsed one source file. Executables measured 148,552 bytes. GNU time reported peak RSS of 100,114 / 100,140 KiB for clean builds and 100,066 / 100,124 KiB for restarts. The resident sessions peaked at 100,132 KiB for watch and 86,884 KiB for editor, including warm-up.

## Reproduce the timings

```sh
zig build -Doptimize=fast
python3 bench/lookup.py zig-out/bin/flint --samples 10
```

On 29 December 2026 the orb had two available 2.60 GHz Intel Xeon CPUs, x86-64 Linux 6.1.190+, glibc 2.41, Zig 0.17.1, GCC 14.2, Clang 19.1.7, GNU ld 2.44 and SQLite 3.46.1. The [harness](lookup.py) uses warm filesystem caches, shuffles the four build cases with seed 13 and discards one warm-up per case. A separate copy prints cancellation counters. With ten samples, nearest-rank p95 is the maximum.
