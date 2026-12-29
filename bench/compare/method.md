# Reproducing the seven-language comparison

From the repository root, run this command after installing the tools below. It builds the optimized Flint compiler, runs the workloads serially, writes `seven.csv` and prints the summary. Use a fresh output path to keep the [published samples](samples.csv) intact.

```sh
zig build -Doptimize=fast && python3 bench/seven.py --output seven.csv
```

From the extracted Linux release, run `python3 bench/seven.py --output seven.csv` to use the bundled compiler instead.

To summarize existing data without installing any compilers, run `python3 bench/seven.py --summary bench/compare/samples.csv`. To test one installation, add `--languages roc --samples 1` to the benchmark command. A subset changes the shuffle order.

## Use the same tools and cache boundaries

The reference machine ran Debian 13 on Linux 6.1.190+ x86-64 with two available Intel Xeon CPUs at 2.60 GHz, no extra CPU quota and a 3 GiB workload memory limit. The harness used Python 3.13.5, GNU time, glibc 2.41, GCC 14.2, GNU ld 2.44 and Clang 19.1.7. The system `cc` was GCC. Install `time`, `build-essential`, `clang-19` (as `clang`), `rustc`, `cargo`, `ocaml`, `ocaml-dune` and `erlang-base`. Put the remaining release binaries on `PATH`. The adapters linked below generate all application sources and specify the exact commands.

| Adapter | Development / optimized | Safety and runtime |
|---|---|---|
| [Flint](flint.py) 0.12.0 | Direct ELF / `--release` via Clang `-O2` | Checked signed 64-bit arithmetic. Embedded runtime, system libc. Project-local Core, native fragments and development link records. |
| [Zig](zig.py) [0.17.1](https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz) | `build-exe` Debug x86 / ReleaseFast LLVM | Debug safety checks, ReleaseFast checks off. `-lc` for I/O. Local `.zig-cache`, shared global toolchain cache. This measures direct compilation, not a `build.zig` project. |
| [Rust](rust.py) 1.85.1 | Cargo 1.85.1 offline dev / release, LLVM 19.1.7 | Dev uses incremental compilation, debug info and overflow checks. Release uses level 3 without those options. Local `target`, embedded std, system glibc and libgcc_s 14.2. |
| [OCaml](ocaml.py) 5.3.0 | Dune 3.17.2 dev / release, native classic `ocamlopt` | Dev `-opaque`, release permits cross-module optimization. Both include debug info and GC, use 63-bit wrapping integers and retain bounds checks. Local `_build`, shared Dune cache off. |
| [Gleam](gleam.py) [1.19.2](https://github.com/gleam-lang/gleam/releases/tag/v1.19.2) | `gleam build` for Erlang, no separate optimization level | Arbitrary-precision integers. Local build directory, no Hex dependencies. Fresh OTP 27.3.4.1, ERTS 15.2.7 BEAM JIT with default schedulers. |
| [Blood](blood.py) [0.0.26](https://github.com/anomalyco/blood/releases/tag/v0.0.26) | Offline `--dev` / `--release --opt 3`, LLVM IR via Clang | Checked unsigned arithmetic and bounds. Extract the whole Linux archive so `std-store` and `share` stay beside `blood`. Fresh `BLOOD_CACHE_DIR` per project. Native runtime and system libc. |
| [Roc](roc.py) [0.1.0](https://github.com/roc-lang/roc/releases/tag/0.1.0) | `--opt=dev` native / `--opt=speed` LLVM 22.1.8 | Checked U64. Static musl, runtime and basic-cli 0.29.0 included. `roc deps` fetches the pinned platform outside timing. A private `XDG_CACHE_HOME` shares only downloaded packages. |

## Compare the same calculation

All programs read a positive decimal integer from standard input and write one line. The [harness](../seven.py) rejects a nonzero exit or different stdout before recording a build group. All inputs fit the smallest integer range. Error handling for invalid input falls outside the comparison.

* Receipt calls a pricing module whose private helper truncates 13% of the amount. Input `200` prints `tax=26 total=226`.
* Chain calls ten modules in sequence. Each adds its index plus one to the next result. The leaf uses a private helper. Input `200` prints `255`. Rust declares the modules in one crate. OCaml uses a separate leaf interface.
* Batch sums the same tax on each index modulo 10,000 from 1 through the input, with a strict accumulator. Two million items produce `1298880000`. The oracle sums complete periods and a remainder independently. This measures a serial loop, not the parallel task example.

The private edit changes the tax rate to 15% or the chain leaf increment from 10 to 12. The public edit adds a parameter to the pricing function or leaf. Its immediate caller supplies 3, which the function adds to each result. The harness restores, builds and runs the original program between edits. It leaves unchanged files untouched. It checks batch edits at 10,007 items to cover the wraparound.

## Read the samples

One shuffled warm-up round precedes five measured rounds (Python seed 13). Each round shuffles language, workload and workflow groups. Within a development group the order is clean, unchanged, private, restore, public. Each group starts in a new directory with warm filesystem and installed toolchain caches. Clean means no previous project output. No dependency download belongs to a timed command.

CLI wall time includes GNU time, compiler launch, linking where applicable, publication and exit. Source generation and verification run outside it. `check` measures a separate fresh project: Zig uses `-fno-emit-bin`, Dune `@check` emits bytecode and type annotations, the others use their check commands. These perform different amounts of work.

Watch times start before writing sources and end at a successful build reply. Flint uses `watch --stdio`; Dune and Roc use `--watch`, including filesystem notification latency. The harness checks the new executable after each reply. The other selected CLI commands lack an equivalent built-in watch workflow. No external file watchers or language servers participate.

Startup measures a fresh process with input `1` through output and exit. Batch throughput uses a separate process given 500 ms to reach the input read, then times input delivery through checksum output, cleanup and exit. The delay is outside timing, not a readiness handshake. Any remaining startup counts against throughput. These rates include fixed I/O and shutdown costs.

The summary reports median and nearest-rank p95 in milliseconds. With five samples p95 is the maximum, so use it as a range indicator. Peak KiB is the largest GNU time `%M` observation, not the sum of simultaneous processes. Watch rows omit per-edit memory because the process persists. App bytes count the executable or Gleam `ebin` contents, excluding shared dependencies. The installed Erlang tree occupied 28,597,041 bytes including optional tools; this is a reference installation, not a minimum deployment size.
