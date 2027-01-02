# Flint compiler comparison

## 0.20.0 pipeline and nested-call parity

Every 0.20.0 pipeline optimization (immediate captures, known list callbacks and total scalar fusion, `Result`/`Option` chains, and single-allocation string chains) matches its handwritten nested-call equivalent in allocation count, allocated bytes, and executable size on both compilers, while preserving evaluation order and first-trap behaviour on effectful and failing controls. Individual matched before/after tables for each pass appear below.

| Workload | Compiler | Run median / p95 (ms) | Peak RSS (KiB) | Valgrind allocs / bytes | Executable (bytes) | Clean build (ms) |
|---|---|---:|---:|---:|---:|---:|
| Immediate capture, pipe | `flint` | 1.99 / 2.35 | 1,480 | 5 / 8,383 | 151,832 | 69.90 |
| Immediate capture, nested | `flint` | 2.69 / 3.14 | 1,478 | 5 / 8,383 | 151,832 | 65.22 |
| Immediate capture, pipe | `front` | 2.09 / 2.35 | 1,486 | 6 / 8,415 | 17,872 | 64.78 |
| Immediate capture, nested | `front` | 1.93 / 2.06 | 1,490 | 6 / 8,415 | 17,872 | 63.76 |
| List map/filter/fold, pipe | `flint` | 35.06 / 48.99 | 31,946 | 100,005 / 4,008,385 | 151,904 | 94.39 |
| List map/filter/fold, nested | `flint` | 40.70 / 46.96 | 31,966 | 100,005 / 4,008,385 | 151,904 | 90.73 |
| List map/filter/fold, pipe | `front` | 34.42 / 39.46 | 31,946 | 100,006 / 4,008,417 | 17,984 | 102.23 |
| List map/filter/fold, nested | `front` | 33.21 / 38.18 | 31,954 | 100,006 / 4,008,417 | 17,984 | 103.71 |
| Result/Option chain, pipe | `flint` | 33.85 / 36.77 | 1,484 | 8 / 8,484 | 151,968 | 94.66 |
| Result/Option chain, nested | `flint` | 33.41 / 34.51 | 1,496 | 8 / 8,484 | 151,968 | 95.16 |
| Result/Option chain, pipe | `front` | 29.07 / 30.08 | 1,482 | 9 / 8,516 | 17,936 | 103.02 |
| Result/Option chain, nested | `front` | 28.19 / 29.67 | 1,496 | 9 / 8,516 | 17,936 | 104.38 |
| Seven-part string join, pipe | `flint` | 18.52 / 19.16 | 1,502 | 100,005 / 6,108,384 | 224,392 | 92.38 |
| Seven-part string join, nested | `flint` | 18.75 / 22.20 | 1,484 | 100,005 / 6,108,384 | 224,392 | 89.87 |
| Seven-part string join, pipe | `front` | 18.63 / 20.60 | 1,496 | 100,006 / 6,108,416 | 18,024 | 118.11 |
| Seven-part string join, nested | `front` | 18.18 / 18.90 | 1,526 | 100,006 / 6,108,416 | 18,024 | 114.47 |

Measured on x86-64 Linux 6.1.190+, Zig 0.17.1 ReleaseFast, Clang 19.1.7, Valgrind 3.24.0, and stage-2 self-built `front` with prebuilt host runtime. Runtime columns are medians and p95 across 20 runs after warm-up (2,000,000 capture iterations, 650,000 list items, 500,000 Result/Option pairs, 300,000 seven-part string joins). Valgrind ran 100,000 iterations or items with zero leaked allocations. Clean builds are medians of five builds after warm-up.

Both compilers printed the same stage-ordered output across `map`, `filter` and `fold` and exited with status 0. In the failing controls, the second element overflowed before the first reducer invocation could panic. Both compilers exited with status 70. Pipes and nested calls gave the same results.

## SIMD helps most on long comments

Scanning 16 bytes at a time cut parse time on a comment-heavy file by 27% in Zig and 6% in Flint. On the compiler itself, both medians were within 1% of scalar scanning. Peak RSS changed by at most 122 KiB across these comparisons.

| Median parse time, scalar → SIMD | Flint `--serial` | Zig reference `--parallel` |
|---|---:|---:|
| Compiler | 99.28 → 100.20 ms | 21.59 → 21.61 ms |
| Generated, 257 files | 131.95 → 129.94 ms | 37.04 → 36.75 ms |
| Long identifiers and comments | 16.64 → 16.70 ms | 7.26 → 7.03 ms |
| Long comments, 8.27 MiB | 16.23 → 15.30 ms | 16.29 → 11.84 ms |

Compare within columns. We ran 20 alternating pairs after two warm-up pairs on two x86-64 Linux CPUs, including process startup and file reads. We compared release builds against `aa056f5` on identical inputs and checked that each pair produced identical token dumps. The generated project uses [frontend.py](frontend.py). The third row uses the 4,000-function workload below. The last file contains 4,096 lines of 64 spaces, `// `, 2,048 `a` characters, `π` and LF, followed by `fn main() { 1 }` and LF.

Following [Bolfa (2024), §§5.2, 5.4 and 5.7](https://repository.tudelft.nl/file/File_0dd21f86-ee80-49e2-b4d1-bdb56f84f265), the lexer chooses the stopping condition for its current state. In comments, LF and bytes with the high bit set return control to the scalar lexer. Vectorizing spaces and identifiers as well made the generated workload 1.9% slower in Flint and 1.2% slower in Zig in a separate trial, so both remain scalar.

## One LLVM process cut clean build time by 16% in Flint and 20% in Zig

The optional [flint-thinlto helper](../compiler/thinlto.cpp) saved about 1.1 seconds on a clean self-hosted build and 1.7 seconds with Zig. Both compilers produced byte-identical executables with and without the helper for each input. The self-hosted build used 7.4 MiB more peak memory. Zig’s peak changed by less than 0.1 MiB.

| Median, separate tools → helper | Self-built `front --build` | Zig `flint build --release` |
|---|---:|---:|
| Clean, s | 7.133 → 6.007 (−16%) | 8.338 → 6.669 (−20%) |
| Unchanged, s | 3.412 → 2.285 (−33%) | 3.204 → 1.555 (−51%) |
| String edit, s | 3.438 → 2.339 (−32%) | 3.190 → 1.594 (−50%) |
| Function edit, s | 5.221 → 4.287 (−18%) | 5.310 → 3.804 (−28%) |
| Clean peak RSS, KiB | 134,576 → 142,114 | 188,218 → 188,244 |
| Unchanged peak RSS, KiB | 134,576 → 142,120 | 162,574 → 162,662 |

We ran the [four-build sequence below](#thinlto-reused-three-of-four-partitions-after-a-function-edit) four times per compiler and mode on the same 46 source files, alternating the order. We used the same compiler binaries for both modes. For the control, we left `flint-thinlto` off `PATH`. For the helper run, we put it on `PATH` and made `llvm-extract`, `llvm-split` and `opt` fail. All 64 builds passed the output checks and added 4, 0, 0 and 1 native cache entries per sequence. That rules out a silent fallback to whole-module Clang. The measurements exclude building the helper itself.

The helper reads textual IR once, supplies the native data layout and separates constant data from code. It runs LLVM’s mandatory inliner, splits the code by symbol name and writes four bitcode objects with summaries and hashes. Only the data module and the four objects cross the process boundary. Clang still compiles the data and LLD still manages [ThinLTO caching](https://clang.llvm.org/docs/ThinLTO.html#incremental). See the [setup instructions](../README.md#speed-up-large-release-builds).

## ThinLTO reused three of four partitions after a function edit

Unchanged release builds took 48% less time with self-built `front` and 65% less with Zig `flint`. A same-length string edit reused all four code partitions. Changing an integer in a function rebuilt one. A clean `front` build took 11% longer, so this strategy pays off on the first rebuild in this workload.

| Median elapsed time, before → after | Self-built `front --build` | Zig `flint build --release` | New native cache entries per build |
|---|---:|---:|---:|
| Clean | 6.65 → 7.38 s | 8.80 → 7.74 s | 4 |
| Unchanged | 6.70 → 3.47 s | 8.58 → 2.99 s | 0 |
| String edit | 6.90 → 3.50 s | 8.29 → 2.88 s | 0 |
| Function edit | 6.63 → 5.32 s | 8.18 → 4.94 s | 1 |

| Cost, before → after | Self-built `front` | Zig `flint` |
|---|---:|---:|
| Peak RSS, clean build, KiB | 147,816 → 134,286 | 187,712 → 188,160 |
| Peak RSS, unchanged build, KiB | 146,992 → 134,254 | 183,350 → 162,686 |
| Executable, bytes | 1,320,424 → 1,319,304 | 1,928,488 → 2,062,984 |
| Generated compiler `--check`, ms | 894 → 971 | 887 → 836 |

We compared against `c71328a` on two x86-64 Linux CPUs with LLVM 19.1.7 and `FLINT_WORKERS=2`. Both versions compiled the same 46 files from that commit. Run four pairs per compiler, alternating which version goes first. Start each sequence without `build/`, rebuild unchanged, change `"ok="` to `"OK="` in `compiler/src/main.fl`, then change the module counter from `n + 1` to `n + 3`. Count new `llvmcache-*` files after each build. All eight cached sequences produced the counts above. Each generated compiler had to print `ok=46`, `ok=46`, `OK=46` and `OK=138` respectively with `--serial`. The `--check` row pools all 16 runs per version. Peak RSS measures the largest process, not concurrent memory use.

[Johnson, Amini and Li](https://doi.org/10.1109/CGO.2017.7863733) describe incremental ThinLTO. LLVM’s [cache key](https://github.com/llvm/llvm-project/blob/llvmorg-19.1.7/llvm/lib/LTO/LTO.cpp#L193-L221) includes the hashes of modules that supplied imports. In an earlier experiment with unrestricted imports, even a one-character edit invalidated all four entries.

[Flint](../compiler/src/link.fl) and [Zig](../src/llvm_backend.zig) instead link a fresh data object, inline mandatory helpers before splitting by symbol name and restrict optional inlining to each partition. LLVM hashes the remaining code and tracks dependencies. New declarations, different literal lengths or changed specialization can still affect several partitions. The [LLD cache](https://clang.llvm.org/docs/ThinLTO.html#incremental) lives alongside development entries in `build/.flint-cache`. A hit still requires parsing, IR generation, partitioning and linking.

### Preparing partitions accounts for the clean-build slowdown

Four more alternating pairs of `front --build --timings` measured 7.137 → 7.329 s end to end (+2.7%). The original 11% increase didn’t repeat at that size. Before publication, the median fell from 1.355 to 1.339 s. Publication, which includes the LLVM tools and final link, rose from 5.733 to 5.987 s.

To isolate the backend, we replayed one 5,498,294-byte `front --llvm` output through each pipeline four times, reversing the order every round. Each run started with an empty native cache and linked the same runtime object. The columns report independent medians.

| Backend only | Prepare bitcode | Optimize and link | Total |
|---|---:|---:|---:|
| Before partition caching | 1.374 s | 4.337 s | 5.708 s |
| Separate tools | 2.063 s | 3.940 s | 5.975 s |
| Separate tools without LLD cache reads or writes | 2.120 s | 3.801 s | 5.910 s |
| Experimental single-process preparation with caching | 1.103 s | 3.831 s | 4.929 s |

The new extraction and mandatory inlining steps took 351 and 492 ms respectively. Splitting and summary generation recovered some of that time. Disabling cache I/O alone left most of the slowdown in place.

The prototype used LLVM 19’s C++ API to remove data definitions, inline mandatory helpers, split the module, strip unused declarations and write four summaries without intermediate bitcode files. It kept the separate data object and final LLD command. All four executable pairs matched byte for byte. Repeating the edit sequence produced 4, 0, 0 and 1 new cache entries and the expected outputs. The integrated helper above also handles data extraction and target layout.

## Partitioned builds, ASCII scanning and compact syntax

Clean compiler builds took 28% less time with self-built `front` and 19% less with Zig `flint`. Both used less peak memory. The generated compilers took about the same time to check their sources across runs. The main cost was disk space, especially the relocatable object that Zig keeps for reuse.

| Median, before → after | Self-built `front --build` | Zig `flint build --release` |
|---|---:|---:|
| Clean build, s | 9.71 → 6.95 | 10.97 → 8.94 |
| Peak build RSS, KiB | 193,008 → 147,626 | 212,304 → 188,802 |
| Generated compiler `--check`, ms | 962 → 924 | 914 → 919 |
| Executable, bytes | 1,258,752 → 1,319,824 | 1,917,048 → 1,936,248 |
| Retained `program.o`, bytes | None | 3,093,608 → 4,983,448 |

We ran four alternating pairs with [bootstrap.py’s `sample`](bootstrap.py) on two x86-64 Linux CPUs, LLVM 19.1.7 and `FLINT_WORKERS=2`. Both toolchains built the same 46 compiler files from `5a0a750` (598,137 bytes). Each build started without `build/`. GNU time reports the largest process RSS, not the sum of concurrent processes.

Both [Zig](../src/llvm_backend.zig) and [Flint](../compiler/src/link.fl) use [ThinLTO](https://doi.org/10.1109/CGO.2017.7863733) for native modules of at least 4 MiB when compatible tools are available. Four partitions share summaries and run up to two backend jobs. These are local tuning choices. The final link discards unreachable sections without removing exports from `program.o`. Smaller modules, cross builds and failed partition attempts use whole-module Clang. These measurements predate the partition cache.

### Serial parsing used 20% less peak memory on compiler sources

These [frontend](frontend.py) measurements compare the two self-built tools directly, with ten alternating pairs after one warm-up pair. Token dumps include formatting and writing to `/dev/null`. The combined results include code generation differences as well as scanning and layout changes.

| Input and mode | Median ms, before → after | Peak RSS, KiB, before → after |
|---|---:|---:|
| Compiler, `--tokens` | 78.08 → 74.06 | 5,710 → 6,030 |
| Compiler, `--serial` | 116.69 → 106.02 | 15,446 → 12,284 |
| Compiler, `--check` | 962.89 → 938.39 | 46,126 → 42,192 |
| 257 generated files, `--serial` | 176.33 → 161.04 | 28,152 → 20,944 |
| 100,000 statements in one block, `--serial` | 127.81 → 111.65 | 25,718 → 13,524 |
| Long comments and identifiers, `--serial` | 44.72 → 20.63 | 5,924 → 5,164 |

The [lexers](../compiler/src/lexer.fl) scan runs of ASCII identifiers, spaces and comments. Following [Bolfa, §§5.2, 5.4 and 5.7](https://repository.tudelft.nl/file/File_0dd21f86-ee80-49e2-b4d1-bdb56f84f265), the lexer state determines which bytes can be skipped together. This benchmark predates SIMD and used scalar loops that resumed UTF-8 decoding at non-ASCII comment bytes. The last row stresses this path: 4,000 functions, each with 40 leading spaces before a comment of 120 `x` characters and `π`, then a function name containing 60 `z` characters and its index.

[Marmoset](https://arxiv.org/abs/2405.17590) chooses layouts from traversal patterns. Flint applies this idea manually in [its syntax tree](../compiler/src/syntax.fl): one word holds the line and column, and each statement holds its successor. Subtrees can still be shared. In a separate [allocation profile](frontend_alloc.py) on the updated 601,166-byte compiler sources, requests fell from 1,361,243 to 1,265,127 (7.1%) and cumulative requested bytes from 65,711,082 to 61,943,434 (5.7%). The dense block needed 1,400,481 requests instead of 1,700,483.

## Shared string length checks

Both LLVM backends share length checks across neighbouring literals or prefixes of the same byte length. A four-byte miss took 57% less time with `flint build --release` and 51% less with self-built `front`. The first arm barely changed. Median probe builds stayed within 2 ms of the baseline.

| Before → after, medians | `flint` | Self-built `front` |
|---|---:|---:|
| First literal `blue`, ms | 26.77 → 26.42 | 25.99 → 26.42 |
| Sixth literal `navy`, ms | 39.46 → 27.08 | 32.96 → 26.27 |
| Last prefix `io:abc`, ms | 50.45 → 26.53 | 43.72 → 26.61 |
| Short miss `z`, ms | 36.73 → 26.39 | 32.66 → 26.62 |
| Same-length miss `xxxx`, ms | 60.38 → 25.99 | 55.18 → 26.92 |
| Same-length miss p95, ms | 68.19 → 35.82 | 59.94 → 29.52 |
| Same-length miss peak RSS, KiB | 1,662 → 1,672 | 1,740 → 1,784 |
| Executable bytes | 168,416 → 168,416 | 148,840 → 148,840 |
| Clean build, ms | 137.18 → 139.05 | 166.51 → 164.88 |
| Editor error / repair, ms | 0.57 / 0.76 → 0.53 / 0.74 | 0.59 / 0.98 → 0.66 / 1.07 |

Inlining every borrowed comparison made [clean compiler builds](bootstrap.py) 6.8% slower with `flint` and 3.5% slower with `front`. The narrower rule left 911 of 1,082 borrowed comparisons in the self-hosted compiler as runtime calls. Four alternating pairs on identical sources after warm-up measured 10.61 → 11.09 s for `flint` and 9.83 → 9.55 s for `front`. Peak build RSS changed from 211,792 to 211,964 KiB and 191,920 to 192,702 KiB respectively.

To check the remaining `flint` slowdown, we pinned both versions to the same single CPU and alternated their order for ten more clean build pairs after warm-up. Median elapsed time was 10.835 → 10.812 s and median CPU time was 10.785 → 10.765 s. The mean paired elapsed-time change was +1.4% with a sample standard deviation of 4.1 percentage points. The larger regression didn’t repeat, though these runs can’t rule out a small cost.

Read the iteration count and string from stdin. Sum the one-based position of the first matching arm a million times in a tail-recursive loop. Try `blue`, `gold`, `pink`, `lime`, `teal`, `navy`, `red`, `green`, then the prefixes `id:`, `db:`, `fs:` and `io:` with ignored tails. Return zero on a miss. Use the [paired protocol below](#string-chains-and-aligned-bit-segments), replacing `acc + select(s)` with `acc + False` and back for editor timings. Valgrind counted 10 allocations per process at 100,000 iterations for every input before and after.

[Maranget, §1](https://cambium.inria.fr/~maranget/papers/ml05e-maranget.pdf) describes avoiding repeated tests while preserving first-match priority. [OCaml’s string matcher](https://github.com/ocaml/ocaml/issues/6269) discriminates by length before contents. [Zig](../src/llvm_backend.zig) and [Flint](../compiler/src/llvm.fl) expose the byte count and guarded `memcmp` to LLVM. The x86-64 output shared one equality check across six four-byte literals and one minimum-length check across four three-byte prefixes. The timings include LLVM’s short constant comparisons as well as the shared checks. [Tests](../tests/semantics_patterns.fl) cover embedded zeros, UTF-8, exact matches after failed guards and escaping suffixes.

## Fixed-width bit matches

Matching the same input 100,000 times now allocates nothing inside the loop. Constructing a fresh 64-bit input each time still allocates its bytes and view. The round trip took 51% less time with `flint` and 55% less with `front`. Peak RSS barely changed.

| Before → after, medians unless noted | `flint` | Self-built `front` |
|---|---:|---:|
| 300,000 round trips, ms | 44.65 → 21.71 | 61.82 → 27.55 |
| Runtime p95, ms | 56.63 → 24.68 | 67.29 → 29.82 |
| Allocations at 100,000 round trips | 800,010 → 200,010 | 1,000,010 → 200,010 |
| Bytes allocated | 33,108,647 → 8,908,647 | 39,508,647 → 8,908,647 |
| Peak RSS, KiB | 1,794 → 1,780 | 1,736 → 1,740 |
| Executable bytes | 392,128 → 394,344 | 148,600 → 148,880 |
| Clean build, ms | 658.56 → 654.07 | 164.99 → 163.52 |
| Editor error / repair, ms | 2.86 / 4.94 → 2.83 / 4.91 | 0.66 / 1.31 → 0.69 / 1.28 |

These are fresh paired runs of the [round trip below](#string-chains-and-aligned-bit-segments) against the aligned-segment compiler. To isolate matching, pass `<<191, 52, 18, 9>>` unchanged through a tail-recursive loop. Match `<<a:3, b:5-signed, c:16-little, _:bits>>` and add `a + b + c` each time. At 100,000 iterations the sum was 466,400,000. Valgrind counted 900,021 allocations with the previous `flint` and 1,100,021 with the previous `front`. Both now make 15, the same as at two iterations. With `<<7, 8>>`, both still print the custom assertion message and exit with status 70.

[Gustafsson, §5.2](https://erlang.org/euc/07/papers/1700Gustafsson.pdf) keeps the match position across recursive Erlang calls. Flint applies the idea **within one pattern**. [Zig](../src/sema.zig) and [Flint](../compiler/src/check.fl) check the length before reading fixed-width integers at immutable offsets. A named non-empty tail gets a [view that owns the backing bytes](../src/bit_array.c). An ignored tail needs none. Dynamic widths, UTF, floats and byte-alignment checks retain the general reader. `front` also retains it for literal fields and guards that depend on bindings. [Regression cases](../tests/bit_arrays.fl) cover short and excess input, signed fields, unaligned views and guard failure.

## String chains and aligned bit segments

Both compilers cut a seven-part join from six allocations to one. At this stage the faster 64-bit round trip still allocated the input, match result and tail. Peak RSS barely changed in either loop.

| Before → after, medians unless noted | `flint` | Self-built `front` |
|---|---:|---:|
| Seven-part join, ms | 43.78 → 28.27 | 42.53 → 28.06 |
| Aligned 64-bit write and match, ms | 53.63 → 47.48 | 78.87 → 67.66 |
| Join / bit runtime p95, ms | 52.61 / 66.60 → 35.41 / 51.76 | 49.46 / 81.20 → 29.23 / 76.41 |
| Join allocations at 100,000 iterations | 600,010 → 100,010 | 600,010 → 100,010 |
| Bit allocations at 100,000 iterations | 800,010 → 800,010 | 1,000,010 → 1,000,010 |
| Join / bit peak RSS, KiB | 1,750 / 1,802 → 1,760 / 1,804 | 1,772 / 1,774 → 1,746 / 1,756 |
| Executable bytes | 389,712 → 392,128 | 148,464 → 148,600 |
| Clean build, ms | 806.84 → 755.96 | 195.67 → 184.32 |
| Editor error / repair, ms | 3.03 / 5.38 → 2.99 / 5.24 | 0.76 / 1.42 → 0.78 / 1.42 |

Compare with the match and aggregate milestone below. Build both tail-recursive loops in one program. Read `300000` and a second line `s` from stdin. Count `n` down to 1 and print the accumulated sum:

- For `abcdefgh`, add `string.byte_length("[" <> s <> ":" <> s <> "/" <> s <> "]")` each time. Expect 8,400,000.
- For `bits`, run `let assert <<x:64-little>> = <<n:64-little>>` and add `x`. Expect 45,000,150,000.

Use two workers, shuffle the four toolchains, then build in reverse order. Discard warm-ups and measure eight clean builds, 20 runs per input and 20 editor pairs replacing `acc + x` with `acc + False` and back. Valgrind measured 30,908,648 → 6,108,648 allocated bytes for the join on both compilers. The timings include process startup and apply only to these loops.

[Vazou et al., §2.4, `assocP`](https://arxiv.org/pdf/1806.03541) prove append associativity for pure lists. That law applies to the **bytes** of evaluated strings. It does not allow moving effects. [Zig](../src/sema.zig) and [Flint](../compiler/src/llvm.fl) flatten only direct `<>` and standard `string.append` trees. They evaluate leaves once in source order and retain shared bindings. The [runtime](../src/runtime.c) follows [P1228R1, §I.B](https://open-std.org/JTC1/SC22/WG21/docs/papers/2019/p1228r1.html): check the total length, allocate once and copy each part to its final offset. [Tests](../tests/bootstrap.py) cover embedded zeros, aliases, output order and a panic before the last operand.

[Gustafsson and Sagonas, §6.2](https://erlang.org/workshop/2002/Gustafsson.pdf) measured the effect of byte alignment in Erlang. Flint's [shared runtime](../src/bit_array.c) checks the actual view offset after validating the width and available bits. For 8, 16, 32 and 64 bits it uses exact-width byte accesses or `memcpy`, so a byte-aligned view need not satisfy machine-word alignment. Other widths and bit offsets retain the chunk loop. [Wire fixtures](../tests/bit_arrays.fl) check both byte orders against fixed bytes and reject a one-bit truncation.

## Match tests and temporary aggregates

Both compilers removed two allocations per iteration from the field loop and reduced four identical prefix tests to one in the match loop. The old boxes lived for only one iteration, so the drop in allocation traffic made little difference to peak memory. These are focused loops, not whole-compiler speedups.

| Before → after, medians unless noted | `flint` | Self-built `front` |
|---|---:|---:|
| Record and tuple, ms | 24.39 → 3.16 | 40.94 → 3.29 |
| Repeated prefix, ms | 95.57 → 24.27 | 27.56 → 25.13 |
| Field / prefix runtime p95, ms | 28.32 / 110.33 → 3.51 / 27.47 | 44.70 / 29.00 → 3.84 / 28.48 |
| Field allocations at 100,000 iterations | 200,010 → 10 | 200,010 → 10 |
| Field / prefix peak RSS, KiB | 1,690 / 1,702 → 1,690 / 1,694 | 1,740 / 1,736 → 1,756 / 1,762 |
| Executable bytes | 166,192 → 165,952 | 148,464 → 148,464 |
| Clean build, ms | 133.30 → 135.45 | 164.06 → 160.85 |
| Editor error / repair, ms | 0.59 / 0.80 → 0.65 / 0.88 | 0.73 / 1.47 → 0.73 / 1.51 |

```flint
type Pair { Pair(left: Int, right: Int) }
fn fields(n: Int, acc: Int) -> Int {
  case n {
    0 -> acc
    _ -> {
      let pair = Pair(n + 1, n * 2)
      let #(a, b) = #(pair.right, pair.left)
      fields(n - 1, acc + a + b)
    }
  }
}
fn select(s: String, n: Int) -> Int {
  case s {
    "sample:" <> _ if n == 1 -> 1
    "sample:" <> _ if n == 2 -> 2
    "sample:" <> _ if n == 3 -> 3
    "sample:" <> _ -> 4
    _ -> 0
  }
}
```

Compare with the Result and Option milestone below. Compile both loops in one program. Read `1000000` and a second line from stdin. For `fields`, print `fields(n, 0)` (1500002500000). For `sample:x`, carry that string through a tail-recursive countdown summing `select(s, n)` from `n` to 1 (3999994). After warm-up, shuffle the four builds and reverse the order for eight clean builds per combination. Time 20 shuffled runs per input and 20 editor pairs changing `n * 2` to `n * False` and back. Valgrind counted 10 allocations in every prefix run at 100,000 iterations. Neither build times nor edit latency improved consistently.

[Maranget, §1](https://cambium.inria.fr/~maranget/papers/ml05e-maranget.pdf) motivates avoiding repeated tests along a decision path. [Zig](../src/sema.zig) and [Flint](../compiler/src/llvm.fl) reuse only the outer subject's tag or identical string comparison, including its length check. An alias names the same subject. Nested projections, guards and suffixes stay on their original paths. Zig also switched from consuming to borrowing the subject for prefix tests; `front` already borrowed it. The Zig timing includes both changes.

Following [Paraskevopoulou, §4.3.1](https://www.cs.princeton.edu/techreports/2020/006.pdf), [Zig](../src/ir.zig) reuses evaluated SSA operands and [Flint](../compiler/src/aggregate.fl) introduces private bindings before ownership analysis. Both preserve construction order, including discarded fields. A whole value passed to an unknown consumer still needs its box. The papers justify the underlying rules in their own settings. [Shared tests](../tests/bootstrap.py) exercise Flint's guard fallthrough, Unicode aliases, shadowing, captured references, escape and first panic.

## Result and Option chains

Both compilers removed a million short-lived allocations in the Valgrind run and came within 2% of handwritten `case` in the timed run. Peak memory barely changed: the old code freed each temporary before the next iteration.

| Before → after, medians unless noted | `flint` | Self-built `front` |
|---|---:|---:|
| Runtime, ms | 96.84 → 36.62 | 86.59 → 32.43 |
| Runtime p95, ms | 114.06 → 43.12 | 114.64 → 36.64 |
| Handwritten `case`, ms | 35.92 | 32.73 |
| Allocations at 100,000 rounds per path | 1,000,011 → 11 | 1,000,011 → 11 |
| Peak RSS, KiB | 1,696 → 1,716 | 1,738 → 1,742 |
| Executable bytes | 244,648 → 244,600 | 148,896 → 148,504 |
| Clean build, ms | 580.15 → 592.27 | 177.27 → 172.08 |
| Editor error / repair, ms | 1.48 / 4.88 → 1.46 / 4.74 | 0.69 / 1.51 → 0.77 / 1.68 |

```flint
fn step(a: Result(Int, Int), b: o.Option(Int), n: Int) -> Int {
  let x = a |> r.map(fn(v) { v + n }) |> r.map(fn(v) { v * 2 }) |> r.unwrap(5)
  let y = b |> o.map(fn(v) { v / 3 }) |> o.map(fn(v) { v + n }) |> o.unwrap(7)
  x + y
}
```

Import `flint/result as r` and `flint/option as o`. Read `500000` from stdin. Sum `step` as `n` counts down to 1, first with `Ok(4)` and `Some(9)`, then with `Error(2)` and `None`. Carry both inputs unchanged through each tail-recursive loop. Expect `375006250000` and `6000000`. For the control, match each input once and compute the same arithmetic or default directly. Compare to the list-fusion milestone using the setup below, with 20 timed runs and 20 editor pairs replacing `2` with `False` and back. For clean builds, shuffle the four combinations, then run them in reverse order. Discard one warm-up pair and measure eight pairs. The Zig build median rose 2.1%; the self-hosted build median fell 2.9%.

The [Zig](../src/specialize.zig) and [Flint](../compiler/src/fold.fl) passes use the optional-value example in [Chen and Parreaux, §§2.1 and 2.3](https://arxiv.org/html/2410.02232v2#S2.SS1). `map` and `map_error` preserve the tag. One match selects all the callbacks for that tag, in order. An immediately visible constructor also removes the match, following the case-folding rule in [Paraskevopoulou, §4.3.1](https://www.cs.princeton.edu/techreports/2020/006.pdf). Flint must still evaluate its payload once, even when a fallback discards it. The papers verify transformations in their own languages; [Flint's tests](../tests/bootstrap.py) check effects, failures and managed captures separately.

The chain can end in another map, `unwrap`, `lazy_unwrap`, `result.try`, `result.try_recover` or `option.then`. A returned variant keeps its final box. A dynamic callback or a computed eager default stops fusion at that call. Only the named library functions receive this treatment.

With an inline callback, none of these calls needs a `map` in front. [Standalone calls](../proposals/closure-elimination.md), including `use`, match the input and call the callback’s body directly, so its captures never move into a closure.

## Fields cross branches and loops without a box

When each branch builds a value that the next `case` takes apart, [Zig](../src/joins.zig) and [Flint](../compiler/src/joins.fl) pass its fields to the chosen arm. Release builds also open a small function for the match around its call. A loop that only takes its record apart [passes the fields](../compiler/src/state.fl) to the next step. Using the whole record anywhere in the loop keeps the box, and so does a worker with more than ten arguments.

| At 4,096 steps, either compiler | Before | After |
|---|---:|---:|
| Two `Int` fields, allocations | 4,096 | 0 |
| A `Bytes` field and two `Int`s, allocations | 4,096 | 0 |
| The same loop, retains in `flint` | 4,096 | 0 |

The compiler's own parser has no such loop, so these savings don't appear in its counts. Branches and small producers do: together they remove 234,642 of its allocations with `flint` and 169,472 with `front`.

## A discarded box hands over its fields

When a match is the last use of a box, both compilers load the fields it needs, then [release the box once](../src/runtime.c). If nobody else holds the box, its references move to the new names. Otherwise each child is retained while the box still holds it. Reading integers between two managed fields no longer prevents this, and several fields can move together.

| `front serial`, 30 pairs | `flint` | Self-built `front` |
|---|---:|---:|
| Retains, before → after | 4,160,261 → 3,707,332 | 4,376,526 → 4,220,354 |
| Median pair | 3.8% faster | 1.9% faster |
| Two strings from a box that stays shared | 0.4% faster | 8.2% slower |
| Four strings from a box that stays shared | 2.1% faster | 3.6% slower |

The last two rows are a loop that does nothing else, about 2.5 ns more per match with `front`. Its parser reads both kinds of box and still gains.

## Readers borrow what the caller keeps

Small functions often read one field of a record that their caller goes on using, as `syntax.text(cursor)` does. Release builds find the parameters that a function only reads and compile a [second version that borrows them](../src/borrow.zig). A call uses it when the caller needs the value afterwards. If any borrowed argument is at its last use, the call keeps the ordinary version, which can take fields out of the box and update them in place. The [self-hosted compiler](../compiler/src/lend.fl) adds only the versions that something calls, and keeps the ordinary call if one of the borrowed arguments is a new value.

| `front serial`, 30 pairs | `flint` | Self-built `front` |
|---|---:|---:|
| Retains, before → after | 3,707,332 → 2,378,585 | 4,220,354 → 2,776,183 |
| Median pair | 11.3% faster | 12.3% faster |
| Executable text, bytes | 1,664,380 → 1,734,780 | 1,725,924 → 1,805,732 |

Functions above 60 instructions keep one version. Raising that limit to 250 in `flint` removed only about 2,800 more retains and added 64 KB of code.

## Fields stay with a live parent

A field needs no reference of its own while the value it came from stays live. Both compilers now apply that to matches as well as `p.data`, and to fields passed to a [reader](../src/borrow.zig) or a runtime read. The [self-hosted compiler](../compiler/src/live.fl) decides at the last use on each path, so an arm that gives the parent away still retains what it keeps. `bytes.skip_spaces` and `bytes.skip_ascii_line` also gained [entries that borrow](../src/bytes.c) their input.

| `front serial`, 30 pairs | `flint` | Self-built `front` |
|---|---:|---:|
| Retains, before → after | 2,378,585 → 1,745,595 | 2,776,183 → 2,346,365 |
| Median pair | 3.7% faster | 3.1% faster |
| Executable text, bytes | 1,734,780 → 1,726,756 | 1,805,732 → 1,765,028 |

A scan of 4,096 bytes through `case p { Packet(data, _) -> … }` makes no retains in either compiler, and neither does a nested literal test.

## `bytes.get` is ordinary Flint

[`bytes.get`](../src/bytes.fl) used to box its `Result` in C, where neither compiler could see it. It is now a `case` on `bytes.get_or`. Release builds open it in the caller, so a `case` that takes the result apart at once branches on the byte. Over 4,096 reads that removes 4,096 retains and 4,096 allocations in both compilers. A saved `Result` is still a normal value, and development builds still allocate one.

The self-hosted compiler previously opened such a helper only within its own module, because a failed arithmetic check names the module being compiled. It now [also opens helpers](../compiler/src/joins.fl) that contain no checked arithmetic or lambda. That helps its parser as well.

| Self-built `front`, `front serial`, 30 pairs | Before | After |
|---|---:|---:|
| Retains | 2,346,365 | 2,150,032 |
| Allocations | 2,285,939 | 2,165,538 |
| Median pair | | 2.6% faster |
| Executable text, bytes | 1,765,028 | 1,794,748 |
| Emitting LLVM IR, 8 pairs | | 2.8% slower |

The parser built by `flint` doesn't change.

## Helpers call visible callbacks directly

A helper that receives a visible lambda or function gets a copy that calls that code directly and takes the captures as arguments. This covers wrappers, recursion and project code, in release builds only. The [Zig pass](../src/callees.zig) works on the block graph, where a closure's tag already names its code. The [self-hosted pass](../compiler/src/callees.fl) works on typed Core and lifts each lambda itself. The same goes for a lambda bound with `let` and called in that function. A callback that is stored, captured, returned or rebound stays a closure, and so does one with a capture whose name means something else by the time of the call.

The workload is `front --llvm` on the saved source. Each column compares two builds of `front` made by that compiler, with and without the pass. Neither pair runs the pass itself, so the times show only what the generated code gains.

| `front --llvm`, 10 and 15 pairs | Built by `flint` | Self-built |
|---|---:|---:|
| Allocations, millions | 31.4 → 26.8 | 32.8 → 28.0 |
| Median pair | 6.7% faster | 8.8% faster |
| Executable text, bytes | 1,823,192 → 1,868,784 | 1,919,420 → 1,862,348 |

Parsing alone gains little: 1.4% with `flint`, and no clear change with `front`. Few closures were left there.

The pass has a price. Clean release builds of the same source take 2–4% longer with `flint`, mostly in Clang. With `front` they take 2.3% less, because the faster compiler and the smaller program save more than the pass costs.

## Closures lend or give their captures

Some closures remain because the callback is chosen at run time. This matters when a loop calls one: the self-hosted compiler used to retain every captured buffer on every call. Now the entry moves the captures out when the call has the last reference, and lends them to a body that only reads them. `flint` already made no retains here.

These loops call a callback that `pick` chose from three, for 20 million calls in the first two rows and 5 million in the last. Medians of seven runs, built by `front`.

| Callback | Before, ms | After, ms |
|---|---:|---:|
| Kept, reads one buffer | 409 | 40 |
| Kept, reads two buffers | 623 | 46 |
| New for each call | 291 | 187 |

The compiler itself doesn't get faster, because it has few such closures left. Its code grows by 0.05%.

## Known callbacks and safe list fusion

For `list.fold` and `list.map_reduce`, both compilers can call a project function or inline lambda directly. The worker passes captured `Int` and `Bool` values as arguments. Dynamic callbacks and managed captures still use closures. This alone changes no callback order: `map_reduce` already interleaves its two callbacks.

Removing an intermediate list requires a separate argument. Start with the original accumulator. For each input, map once, then either skip the item or call the reducer once with that value. After any prefix the reducer has seen the same values in the same order. An effectful reducer can therefore run early only if all the work it overtakes always finishes without effects or traps. Both compilers require an inert scalar seed and only move inline scalar stages built from literals, local values, comparisons and integer division or remainder by positive literals. A preceding unproven stage finishes eagerly. [Regression tests](../tests/bootstrap.py) include an overflow on the second map element that must precede a panic on the first reduction.

Three papers inform these checks. Their results apply to their own models, not to Flint's full runtime:

- Wang and Nadathur [§§3.1 and 4](https://arxiv.org/html/1509.03705v3) verify closure conversion for a call-by-value language. The [Zig](../src/specialize.zig) and [Flint](../compiler/src/fold.fl) workers reuse the ordinary closure's lexical free variables, so a direct call receives the same bindings.
- Chen and Parreaux [§2.3 and Theorem 4.8](https://arxiv.org/html/2410.02232v2) show why evaluation order matters even for pure programs and prove contextual approximation for Lumberhack. Flint must also preserve observable output and the first failure.
- Kiselyov et al. [§§4.2, 6.1 and Theorem 1](https://arxiv.org/html/1612.06668v1) separate known operators from runtime data and generate loops without intermediate structures. Their allocation result for staged streams does not authorize reordering eager list operations.

Use the [list benchmark](programs/lists/src/main.fl) with `sum_rounds(range(650000, []), 1, 7)`. Replace `scaled` and `next` with this binding. Expect `162500007`.

```flint
let next = items
  |> list.map(fn(x) { x % 1000 })
  |> list.filter(fn(x) { x % 2 == 0 })
  |> list.fold(total, fn(a, x) { a + x + round })
```

| Before → after, medians unless noted | `flint` | Self-built `front` |
|---|---:|---:|
| Pipeline runtime, ms | 112.03 → 53.11 | 109.71 → 48.51 |
| Runtime p95, ms | 135.69 → 58.82 | 139.73 → 53.37 |
| Handwritten loop, ms | 49.09 | 49.55 |
| Peak RSS, KiB | 62,664 → 32,156 | 62,728 → 32,200 |
| Executable bytes | 236,376 → 235,944 | 148,912 → 148,512 |
| Clean build, ms | 605.04 → 587.95 | 214.36 → 205.01 |
| Editor error / repair, ms | 1.39 / 4.41 → 1.41 / 4.41 | 0.70 / 1.11 → 0.76 / 1.23 |

Compare against the immediate-capture milestone using the setup below: five clean builds, 20 runs and 20 edit pairs after warm-up. Replace `round` in the reducer with `False` and restore it for each pair. The self-hosted editor took 0.12 ms longer to report a repair in this run; its diagnostic path does not run the fusion pass.

The handwritten control uses a tail-recursive `case` on the list, binds `y = x % 1000` once and adds `y + round` on even values. Both controls and both generated loops finished on a 256 KiB stack. Zig Owned IR and self-hosted LLVM show direct callback calls, no callback retains or drops and the same list ownership operations as the handwritten loop. Valgrind counted 650,002 allocations and frees for each, down from 2,112,503 with separate stages.

To isolate specialization, use `list.map_reduce(items, total, fn(x) { x % 1000 }, fn(a, y) { case y % 2 == 0 { True -> a + y + round False -> a } })` with eight items and 100,000 rounds from seed 7. Expect `20002200007`. Removing the captured reducer environment cut allocations from 100,010 to 10 with both compilers, matching the handwritten loop.

Median runtime fell from 18.65 to 17.19 ms with `flint` and from 18.40 to 16.43 ms with `front`. The handwritten versions took 17.22 and 16.50 ms respectively.

## Immediate captures cost the same as direct calls in 0.20

For the loop below, `sub(n, _)(acc)`, `acc |> sub(n, _)` and `sub(n, acc)` produce identical Zig Owned IR, identical self-hosted LLVM and byte-identical release executables within each compiler. Previously Zig built a closure and dispatched on its tag. `front` allocated an environment and called through a function pointer. Both now call `sub` directly. The [effect trace](../tests/semantics_calls.fl) and [failing input](../tests/bootstrap.py) check why the temporary matters: the input runs once, before the other argument.

| Before → after, medians unless noted | `flint` | Self-built `front` |
|---|---:|---:|
| 2 million iterations, ms | 24.20 → 3.07 | 29.88 → 2.99 |
| Runtime p95, ms | 28.14 → 3.76 | 39.18 → 3.20 |
| Allocations at 100,000 iterations | 100,007 → 7 | 100,007 → 7 |
| Peak RSS, KiB | 1,674 → 1,706 | 1,736 → 1,784 |
| Executable bytes | 166,184 → 166,152 | 148,496 → 148,464 |
| Clean build, ms | 135.83 → 136.65 | 164.65 → 160.40 |
| Editor error / repair, ms | 0.47 / 0.69 → 0.50 / 0.74 | 0.46 / 0.76 → 0.46 / 0.74 |

This measures a loop that creates a capture on every iteration. Peak memory did not improve: the old loop dropped each closure before the next iteration. A separate `choose(x, _)(x)` probe with a runtime string retained the one copy needed to pass `x` twice, but removed the closure field read and closure drop. Valgrind found no leaks in either version. A tail-position `loop(n - 1, _)(acc + 1)` completed two million calls on a 256 KiB stack with both compilers.

```flint
import flint/int
import flint/io
fn sub(a: Int, b: Int) -> Int { a - b }
fn loop(n: Int, acc: Int) -> Int {
  case n {
    0 -> acc
    _ -> loop(n - 1, sub(n, _)(acc))
  }
}
pub fn main() {
  let assert Ok(text) = io.read_line()
  let assert Ok(n) = int.parse(text)
  io.println_int(loop(n, 0))
}
```

Compare against the proof-checking milestone immediately before this change. Linux x86-64, two workers, Zig 0.17.1 ReleaseFast, Clang 19.1.7, prebuilt runtime. Shuffle variants with seed 20, discard one warm-up and measure five clean release builds and 20 runs including GNU time startup. Input `2000000` must print `-1000000`. Measure allocations separately with Valgrind and input `100000`. For editor latency alternate `False` and `acc` in the application argument over stdio, discarding the first pair and timing 20 pairs through diagnostics.

## Explicit map_reduce saves two intermediate lists

On the same setup, compare the [list benchmark](programs/lists/src/main.fl) with `sum_rounds(range(650000, []), 1, 0)` and either `next` binding below in place of `scaled` and `next`. Both must print `105625325000`. The single pass saves 1,462,500 allocations per run. This requires a source change.

```flint
let next = items |> list.map(fn(x) { x * round }) |> list.filter(fn(x) { x % 2 == 0 }) |> list.fold(total, fn(a, x) { a + x })

// Single pass: decide whether to add the transformed value inside the reducer.
let next = list.map_reduce(items, total, fn(x) { x * round }, fn(a, x) {
  case x % 2 == 0 { True -> a + x False -> a }
})
```

| Eager stages → single pass | `flint` | Self-built `front` |
|---|---:|---:|
| Median runtime, ms | 98.73 → 44.93 | 91.64 → 44.26 |
| Runtime p95, ms | 114.70 → 49.84 | 113.59 → 58.06 |
| Median peak RSS, KiB | 62,666 → 32,196 | 62,710 → 32,228 |
| Valgrind allocations | 2,112,503 → 650,003 | 2,112,503 → 650,003 |
| Executable bytes | 236,376 → 235,944 | 148,912 → 148,656 |

Both compilers kept the eager order. On `[1, 2]`, printing `x` in the mapper and `x + 10` in the predicate gave `1, 2, 11, 12` in stages and `1, 11, 2, 12` in one pass. When mapping the second item and filtering the first both panic, the stages fail in the mapper and the single pass fails in the predicate. A compiler needs more than a non-escaping callback to justify that change.

## 0.18.5 halves the time for repeated list mapping and folding

The [unchanged program](programs/lists/src/main.fl) took 52% less time with `flint` and 59% less with `front`. Both compilers borrow live callback environments where safe, transfer fields from dying boxes and inline tag and field reads. The program still builds a list before folding it. Only the explicit [map_fold](../src/list.fl) version avoids that list and roughly halves peak memory on the large input.

| Workload | 0.18.4 median / p95 (ms) | 0.18.5 median / p95 (ms) | 0.18.5 `map_fold` median / p95 (ms) |
|---|---:|---:|---:|
| Map and fold, `flint` | 57.18 / 62.69 | 27.64 / 34.22 | 12.68 / 16.90 |
| Map and fold, `front` | 51.28 / 53.48 | 21.02 / 25.80 | 13.52 / 15.95 |
| Large list, `flint` | 120.28 / 129.17 | 87.18 / 98.06 | 43.82 / 48.08 |
| Large list, `front` | 113.70 / 128.02 | 79.31 / 89.96 | 45.13 / 52.41 |

With either compiler, the large input peaked near 61.2 MiB in both versions and 31.4 MiB with `map_fold`. Valgrind counted 814,152 allocations for each unchanged repeated workload and 1,652 with `map_fold`. To repeat the single-pass comparison, replace the `scaled` and `next` bindings with:

```flint
let next = list.map_reduce(items, total, fn(item) { item * round }, fn(acc, item) { acc + item })
```

This operation was called `map_fold` in 0.18.5. In 0.20, `map_reduce` interleaves the callbacks without building an output list. The benchmark arithmetic stays in range and has no other effects. Flint leaves separate calls alone because interleaving could change output or which operation traps first.

The [runtime samples](runtime-185.csv) cover 20 shuffled rounds after one warm-up on Linux x86-64 with two workers and seed 185. Each run checks the output. The repeated program uses 1,000 items × 650 rounds (105893287500), the large one 650,000 items × one round (211250325000). Times exclude compilation. Each toolchain uses its own library and `front` is self-built.

### Checking takes less time and fewer allocations

On the same 0.18.3 compiler project used below, `front --check` fell from 270.80 to 246.30 ms and `front --llvm` from 424.27 to 373.08 ms. Peak memory stayed near 17 MiB for checking and fell from 19.6 to 19.2 MiB for LLVM emission. The [contract checker](../compiler/src/contracts.fl) reuses signatures and skips temporary values for pure calls. Across the full update, Valgrind counted 2,664,244 allocations instead of 2,718,320 for checking and 4,379,462 instead of 4,631,955 for LLVM emission.

### Clean builds recover the initial slowdown

Compared with 0.18.4, `flint` took 7% less time at the median and won all five paired rounds. `front` took 2% less time and won four rounds, with overlapping times and a 976 KiB increase in Clang peak memory. The executables below are builds of the frozen compiler project, not the packaged tools.

| Driver | Clean build (s), 0.18.4 → initial → final | LLVM bytes, 0.18.4 → final | Clang peak RSS (KiB) | Executable bytes |
|---|---:|---:|---:|---:|
| `flint build --release` | 4.24 → 4.60 → 3.93 | 3,258,433 → 3,359,711 | 139,448 → 139,168 | 812,024 → 805,240 |
| `front --build` | 3.70 → 4.25 → 3.64 | 2,459,612 → 2,046,079 | 129,528 → 130,504 | 600,320 → 510,920 |

Both backends pass up to four fields directly to the runtime and limit inlining of pattern matches. Compared with the initial candidate, this cut LLVM `alloca` counts from 761 to 93 for `flint` and from 2,601 to 306 for `front`. Reusing the outer tag across match arms also removed 1,029 tag reads from `front` output.

The [build samples](builds-185.csv) use the same clean-build method as 0.18.4 below, with seed 185 and Clang 19.1.7 at `-O2`. Each module passed LLVM verification, each compiler emitted identical IR across rounds and every resulting executable checked the frozen project.

## 0.18.4 reduces Clang memory and halves peak memory for large reads

On the same 0.18.3 compiler project, `flint` emitted 46% less LLVM and Clang used 15% less peak memory. `front --check` took 24% less time. Median clean builds improved by 3–4%, though individual build times overlap across versions.

| Driver | LLVM bytes, 0.18.3 → 0.18.4 | Clang peak RSS (KiB) | Clean build (s) |
|---|---:|---:|---:|
| `flint build --release` | 5,981,714 → 3,258,433 | 164,776 → 139,388 | 4.28 → 4.17 |
| `front --build` | 2,618,650 → 2,459,612 | 133,096 → 129,576 | 3.77 → 3.63 |

The [Zig backend](../src/llvm_backend.zig) now passes values directly along single incoming edges and emits `phi` instructions only where control flow can arrive from multiple predecessors. This removed 29,220 of the initial candidate’s 31,810 `phi` instructions. The [self-hosted backend](../compiler/src/llvm.fl) shares repeated literals and diagnostic paths, reducing string globals from 2,129 to 656. It keeps the two layouts separate even when their bytes match.

The [build samples](builds-184.csv) cover five shuffled rounds after one warm-up, with two workers on Linux x86-64. Each round includes 0.18.3, the initial 0.18.4 candidate and the final candidate. Each run removed the build directory and used Clang 19.1.7 at `-O2`. The median wall time includes a wrapper that saved the LLVM input and measured Clang with GNU time. Clang compiles and links in one invocation for `front`, which used the packaged runtime. Each resulting compiler checked the same project. All six modules passed LLVM verification and contained 386 `musttail` calls.

### The final three changes cut checking time and executable size

The [contract checker](../compiler/src/contracts.fl) reuses completed proofs that a type’s fields can cross worker boundaries. It still checks the actual type arguments at every use. Both backends let LLVM optimize private functions across the module. `flint` preserves public symbols and the SQLite lookup callback that C calls by name. The executable sizes below refer to the compiler built from the frozen project, not the packaged toolchain.

| Measurement | Initial 0.18.4 | Final 0.18.4 |
|---|---:|---:|
| `front --check` | 385.14 ms | 299.18 ms |
| `front --llvm` | 554.28 ms | 477.60 ms |
| `flint` clean build | 4.37 s | 4.17 s |
| `front` clean build | 3.62 s | 3.63 s |
| Executable built by `flint` | 1,009,240 bytes | 812,024 bytes |
| Executable built by `front` | 642,656 bytes | 600,320 bytes |

### File and pipe reads no longer need a second full buffer

The [runtime](../src/runtime.c) reserves space for the byte array header and terminator before reading. It can then return the allocation directly. The [read benchmark](read.c) checks every byte of a 32 MiB file, either read directly or captured from `cat`. Both paths peaked near 33 MiB instead of 65 MiB.

| Workload | 0.18.3 median / p95 (ms) | 0.18.4 median / p95 (ms) | Median peak RSS (KiB), earlier → updated |
|---|---:|---:|---:|
| File read | 53.55 / 66.78 | 31.34 / 40.99 | 66,924 → 34,206 |
| Subprocess capture | 77.02 / 125.77 | 56.01 / 61.36 | 67,118 → 34,398 |
| Map and fold, `flint` | 64.13 / 73.72 | 64.99 / 81.57 | 1,776 → 1,746 |
| Map and fold, `front` | 55.10 / 62.57 | 55.43 / 59.36 | 1,754 → 1,764 |
| Large list, `flint` | 131.97 / 144.63 | 130.04 / 152.10 | 62,604 → 62,608 |
| Large list, `front` | 123.98 / 162.25 | 120.61 / 160.36 | 62,630 → 62,632 |
| Check compiler (`front --check`) | 395.30 / 437.20 | 299.18 / 339.88 | 17,626 → 17,606 |
| Emit compiler IR (`front --llvm`) | 569.06 / 651.43 | 477.60 / 532.47 | 20,256 → 20,096 |

The [runtime samples](runtime-184.csv) use 20 shuffled rounds after one warm-up, seed 184 and the list sizes below. Cleanup now scans only the set bits in a box’s ownership mask. List timings changed little and both 650,000-item lists still coexist at peak. The samples also include the 32 MiB writer as a control.

To repeat the reads, set `src` to each release’s `src` directory and run these commands from the 0.18.4 checkout. The input repeats all 256 byte values, including zero.

```sh
dir=$(mktemp -d)
clang -O2 -DFLINT_NO_MAIN -I"$src" bench/read.c "$src/runtime.c" "$src/fs_posix.c" "$src/process_posix.c" -o "$dir/read"
python3 -c 'import sys; sys.stdout.buffer.write(bytes(range(256)) * 131072)' > "$dir/data"
(cd "$dir" && /usr/bin/time -f '%e %M' ./read file && /usr/bin/time -f '%e %M' ./read pipe)
```

## 0.18.3 halves peak memory for streamed output

The [stream program](programs/stream/src/main.fl) appends one 8 KiB block 4,096 times, finishes the writer and checks all 32 MiB of output. The [runtime](../src/runtime.c) now grows an exclusively owned buffer with `realloc` and returns it as a string without a separate full-size copy. A later append to a shared writer preserves the finished snapshot. Peak RSS fell from 65.3 to 33.3 MiB with either compiler. The input matters: when the [C benchmark](stdlib.c) held the whole 32 MiB input and its separate lines in memory, both versions peaked near 98 MiB.

The runtime also skips the atomic decrement when only one owner remains. Shared values still use an atomic decrement, and read-only constants never change. The [self-hosted compiler](../compiler/src/llvm.fl) borrows both strings for equality checks when each operand is a literal or a binding that stays live. It keeps the consuming comparison when evaluating the right operand could release the left one.

| Workload | 0.18.2 median / p95 (ms) | 0.18.3 median / p95 (ms) | Median peak RSS (KiB), earlier → updated |
|---|---:|---:|---:|
| Stream, `flint` | 56.13 / 65.88 | 20.88 / 23.92 | 66,866 → 34,086 |
| Stream, `front` | 57.03 / 63.42 | 20.53 / 23.08 | 66,902 → 34,076 |
| Map and fold, `flint` | 67.54 / 79.57 | 61.07 / 73.61 | 1,740 → 1,734 |
| Map and fold, `front` | 57.52 / 64.03 | 53.83 / 60.87 | 1,760 → 1,798 |
| Large list, `flint` | 130.78 / 152.45 | 127.03 / 141.21 | 62,648 → 62,628 |
| Large list, `front` | 127.20 / 137.79 | 121.52 / 134.26 | 62,646 → 62,628 |
| Check compiler (`front --check`) | 391.91 / 418.66 | 364.65 / 391.08 | 17,602 → 17,594 |
| Emit compiler IR (`front --llvm`) | 571.57 / 643.86 | 546.31 / 595.68 | 22,626 → 20,256 |

The [raw samples](runtime-183.csv) use the same paired method and list sizes as 0.18.2 below, with seed 183, 20 measured rounds and the 0.18.2 compiler project as input. The first six rows time fixed executables, including output checks, without rebuilding. The [clean build runner](bootstrap.py) now includes the stream program too.

### The Zig compiler uses less memory, but Clang still sets the build peak

`flint` reuses [verification storage](../src/ir.zig) and [range analysis storage](../src/llvm_backend.zig) between functions. It writes LLVM through a 16 KiB file buffer instead of retaining the entire module. On the same 0.18.2 compiler project, median peak RSS fell from 105,056 to 96,256 KiB for a clean development build, 85,272 to 76,148 KiB for a repeat build and 96,456 to 63,076 KiB for a clean release build. The LLVM text and compiled program object matched byte for byte.

These are three interleaved runs per version, sampling the compiler process’s `VmHWM` in `/proc` at 1 ms intervals. GNU time measured Clang separately at 164,660 and 164,668 KiB. The 35% reduction applies to `flint` alone.

## 0.18.2 reduces allocations without reducing peak memory

The unchanged [list program](programs/lists/src/main.fl) took 29% less time with `flint` and 37% less with `front`. [Map](../src/list.fl) stores four transformed values per temporary block before building the result. It still calls the callback from left to right and leaves the input untouched. Valgrind counted 814,152 allocations per run instead of 1,302,302 with either compiler. Cumulative requested bytes fell from 52.1 MB to 36.5 MB. Peak RSS barely changed: the program still holds the original list and the mapped result at the same time.

Each time is the median / p95 in ms. The last column compares median peak RSS in KiB. The `flint` and `front` rows time the generated executables, excluding compilation.

| Workload | 0.18.1 | 0.18.2 | Peak RSS, earlier → updated |
|---|---:|---:|---:|
| Map and fold, `flint` | 100.71 / 123.49 | 71.28 / 82.76 | 1,720 → 1,742 |
| Map and fold, `front` | 100.18 / 122.94 | 63.35 / 79.56 | 1,736 → 1,798 |
| Large list, `flint` | 170.59 / 212.94 | 143.34 / 167.32 | 62,592 → 62,646 |
| Large list, `front` | 169.08 / 192.82 | 143.81 / 175.03 | 62,576 → 62,624 |
| Single fold, `flint` | 28.69 / 34.51 | 28.14 / 35.71 | 1,662 → 1,692 |
| Single fold, `front` | 28.90 / 34.71 | 29.55 / 34.53 | 1,694 → 1,696 |
| Check compiler (`front --check`) | 431.56 / 493.26 | 414.28 / 479.39 | 17,298 → 17,576 |
| Emit compiler IR (`front --llvm`) | 624.21 / 654.10 | 602.85 / 663.17 | 22,066 → 22,586 |

For the large list, change 1,000 items × 650 rounds to 650,000 items × one round. The expected sum changes from 105893287500 to 211250325000. For the single-fold control, keep the original sizes and replace the map and fold with `list.fold(items, total, fn(acc, item) { acc + item * round })`. Both versions needed only 1,652 allocations. This rewrite interleaves callbacks, so use it only when the order is safe. Flint never applies it automatically.

The [LLVM emitter](../compiler/src/llvm.fl) now writes arguments directly. Across both changes, `front --llvm` made 149,364 fewer allocations but used 520 KiB more peak RSS and had a slightly higher p95. Each compiler loaded its own library, so the emitted IR includes different implementations of `map`. With the library and project held fixed, both compilers emitted identical IR.

The [raw samples](lists-182.csv) cover 20 shuffled pairs after one warm-up per case, with two workers on Linux x86-64. Each release built its programs once with `flint build --release` and a self-built `front --build`. The last two rows use the 0.18.1 compiler project as input. The [timing wrapper](bootstrap.py) checked output on each run and recorded peak RSS with GNU time. Allocation counts came from separate Valgrind runs.

## 0.18.1 checking improvements

The final three optimizations came after the full build comparison below. These medians compare the earlier and updated 0.18.1 candidates on the same earlier compiler source, with two workers, one warm-up and 12 shuffled pairs per command. Peak RSS measures the process, including memory outside the heap. Neither `--check` nor `--llvm` runs Clang.

| Command | Earlier (ms) | Updated (ms) | Earlier peak (KiB) | Updated peak (KiB) |
|---|---:|---:|---:|---:|
| `flint check` | 96.25 | 57.06 | 52,362 | 36,030 |
| `front --check` | 486.85 | 383.46 | 18,150 | 17,288 |
| `front --llvm` | 662.25 | 556.87 | 22,922 | 22,040 |

The [one-shot check](../src/main.zig) skips caching typed bodies. Editor sessions still reuse them. The self-hosted compiler [matches built-in names directly](../compiler/src/contracts.fl) and [reuses resolved types without arguments](../compiler/src/unify.fl). Valgrind counted 5,714,190 allocations for `front --llvm`, down from 6,838,104. Both versions emitted identical LLVM IR.

## 0.18.1 cuts small builds to 84–94 ms

`front` now links a [precompiled runtime](../compiler/build-runtime.sh), rechecks only functions that depend on changed contracts and shares immutable closures when they capture nothing. In 20 matched rounds it rebuilt the compiler 11% faster than `flint` with 18% less peak memory. Keep `flint` as the default: small builds still took 11–47% longer, and the [feature gaps](#bootstrapping-still-needs-a-native-toolchain) remain.

Each cell shows median / p95 in ms. The first column comes from the earlier 0.18.0 run below. Only the last two columns ran in pairs on the same sources. The compiler itself changed between versions. See the [0.18.1 samples](bootstrap-181.csv) and [summary](bootstrap-181-summary.csv) for all phases, peak memory and executable sizes.

| Workload | 0.18.0 `front` | 0.18.1 `front` | 0.18.1 `flint` |
|---|---:|---:|---:|
| Build compiler | 4,785 / 5,219 | 4,264 / 4,624 | 4,816 / 5,229 |
| Build receipt | 741 / 825 | 85 / 105 | 58 / 71 |
| Build batch | 715 / 784 | 87 / 99 | 61 / 70 |
| Build arithmetic | 734 / 818 | 84 / 94 | 64 / 83 |
| Build lists | 743 / 815 | 94 / 115 | 85 / 112 |
| Run compiler on itself (`--check`) | 689 / 758 | 548 / 590 | 508 / 610 |
| Run arithmetic | 66.89 / 70.30 | 70.97 / 78.76 | 69.92 / 73.28 |
| Run lists | 117.97 / 136.90 | 106.64 / 121.10 | 100.99 / 123.04 |

Receipt publication fell from 727 to 69 ms at the median. The runner builds the host object once before timing, as in the archive. Without `build/front-runtime.o`, `front` still compiles the runtime from source.

Contract checking fell from 428 to 263 ms on the compiler itself. In a separate five-round test using the [400-call chain](chains.py) with `--build --timings`, caller-first `contracts_ns` fell from 2,050 to 11.4 ms and callee-first from 11.8 to 7.6 ms. The [checker](../compiler/src/contracts.fl) records resolved references on its first pass, then revisits affected callers in the same order as the old scans.

The list result depends on the run. With freshly built programs above, the `front` executable took 5.6% longer than the Zig-built one. In 30 shuffled runs of fixed executables, the medians were 115.9 ms for the old `front`, 93.4 ms for the new `front` and 94.3 ms for `flint`. Both comparisons use the same checksum. Neither establishes a consistent lead for the new code.

## 0.18.0 baseline

Keep the Zig implementation (`flint`) as the default. The compiler written in Flint (`front`) can rebuild itself without Zig, but it took **9.5–13.8 times as long** to build the four small programs. Its own rebuild took 11% longer and used 18% less peak memory.

## Small builds spend most of their time in Clang and publication

Each cell shows the median / p95 over 20 clean builds or runs. The compiler row builds `front` and runs the resulting binary with `--check` on its own source. The other rows run the program just built. The [raw measurements](bootstrap.csv) and [summary](bootstrap-summary.csv) include all phase times, both peak memory measurements and executable sizes.

| Project | Built by | Build (ms) | Build peak (KiB) | Run (ms) | Run peak (KiB) |
|---|---|---:|---:|---:|---:|
| Compiler | `flint` | 4,316 / 5,014 | 160,254 / 160,328 | 662 / 783 | 17,860 / 17,948 |
| Compiler | `front` | 4,785 / 5,219 | 131,706 / 131,772 | 689 / 758 | 17,842 / 17,944 |
| Receipt | `flint` | 53.65 / 57.26 | 91,102 / 91,164 | 1.90 / 2.06 | 1,668 / 1,772 |
| Receipt | `front` | 741.05 / 824.90 | 106,830 / 106,888 | 1.96 / 2.44 | 1,654 / 1,700 |
| Batch | `flint` | 55.03 / 60.45 | 91,854 / 91,916 | 2.13 / 2.55 | 1,748 / 1,848 |
| Batch | `front` | 714.98 / 783.51 | 106,826 / 106,868 | 2.19 / 2.52 | 1,786 / 1,868 |
| Arithmetic | `flint` | 59.24 / 69.44 | 91,994 / 92,024 | 66.89 / 70.30 | 1,656 / 1,740 |
| Arithmetic | `front` | 733.60 / 818.35 | 106,838 / 106,880 | 67.74 / 71.85 | 1,644 / 1,692 |
| Lists | `flint` | 77.97 / 90.52 | 92,316 / 92,380 | 95.83 / 114.32 | 1,726 / 1,832 |
| Lists | `front` | 742.57 / 815.01 | 106,804 / 106,856 | 117.97 / 136.90 | 1,780 / 1,816 |

For receipt, `front` spent 727 ms of a 741 ms median build in [publication](../compiler/src/link.fl). This includes optimizing the LLVM, compiling the C runtime from source, linking and replacing the executable. [The Zig implementation](../src/compiler.zig) calls Clang during code generation and links embedded runtime objects during publication. The measurements don’t isolate the cost of compiling the runtime alone.

The [arithmetic loop](programs/arithmetic/src/main.fl) ran within 2% at the median. The [list program](programs/lists/src/main.fl) took 23% longer with `front`. It maps a closure over 1,000 integers and folds the result 650 times. Startup and the timing wrapper account for part of every run, so the two short examples say little about sustained throughput.

## The compilers divide the work differently

These are the phase times for building the compiler, in ms (median / p95). Compare wall times above for the full cost. A blank phase means the compiler includes the work elsewhere or has no equivalent phase.

| Phase | `flint` | `front` |
|---|---:|---:|
| Parse and resolve | 5.40 / 7.28 | 22.16 / 28.17 |
| Foreign imports | 0.33 / 0.48 | |
| Load library | | 2.25 / 2.82 |
| Semantic checks | 104.64 / 118.50 | 119.67 / 141.69 |
| Contracts | 11.01 / 16.49 | 428.05 / 544.00 |
| Specialization | 15.04 / 20.49 | 94.95 / 113.23 |
| Ownership | 22.71 / 26.90 | |
| Code generation | 4,110 / 4,784 | 183 / 229 |
| Publication | 33.33 / 41.16 | 3,952 / 4,234 |

`flint` starts timing after reading the project snapshot. Its `check_ns` already includes the phases through semantic checking, and `link_ns` falls inside `publish_ns`. Don’t add either again. [The Flint driver](../compiler/src/main.fl) starts before reading the manifest, checks generic functions before specialization and tracks ownership during LLVM emission. Its seven phase durations sum to `total_ns` for each build. Percentiles of separate phases needn’t add up to the percentile of the total.

## Bootstrapping still needs a native toolchain

The [bootstrap test](../tests/bootstrap.py) uses `flint build --release` for stage 1. Each subsequent stage starts in a fresh directory with only Clang and the linker on `PATH`. All three stages emitted byte-identical LLVM for the compiler. Comparing project-relative LLVM before linking excludes native linker metadata. Each stage passed the same parser and conformance suites. This covers a subset of the language.

`front` still needs Clang 15 or later, a system linker, libc development files, pthreads, the Flint library sources and the C runtime and support files. Keep `src/` and `compiler/` beside the archive binary. Use `flint` for incremental builds, cross-compilation, C imports, exported libraries, task scopes and fallible task maps. A `front` closure [reserves one of 64 fields for its code pointer](../compiler/src/llvm.fl), leaving 63 captures versus 64 in `flint`. Diagnostic wording and order can differ.

## Reproduce the comparison

Both runs on 30 December 2026 used two Intel Xeon CPUs at 2.60 GHz on x86-64 Linux 6.1.190+, glibc 2.41, Zig 0.17.1, Clang 19.1.7, GCC 14.2 and GNU ld 2.44. Install Python 3 and GNU time at `/usr/bin/time`. Use the matching source checkout for each version:

```sh
zig build -Doptimize=fast
python3 bench/bootstrap.py zig-out/bin/flint --output bootstrap.csv > bootstrap-summary.csv
python3 bench/bootstrap.py --summary bench/bootstrap-181.csv
```

The [runner](bootstrap.py) builds stage 2 before timing it. It pins both compilers to the same two CPUs, sets `FLINT_WORKERS=2`, shuffles projects and compiler order within pairs and discards one warm-up round. It removes the build directory before every sample without flushing the OS file cache. Both builds use Clang `-O2` and request timings. The runner checks exit status, stdout and program stderr before saving a round.

Wall time includes process startup, [GNU time](https://www.gnu.org/software/time/manual/time.html) and timing output. Peak RSS is the largest individual resident set reported for the command or its children, not their sum. The CSV uses nanoseconds, KiB and bytes. The p95 is the 19th sorted value out of 20.
