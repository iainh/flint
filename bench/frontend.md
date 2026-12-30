# Front-end performance

## 0.16.5: borrowing cuts parsing time by 24.4% on 257 files

Median parsing time fell 34.9% on the dense block and 23.6% on the compiler itself. Flint still took 2.37× as long as Zig on 257 files and 4.96× as long on the dense block. Peak resident memory barely changed on either input. Both parsers keep the syntax tree until they finish.

| Input | Zig ms | 0.16.4 ms | 0.16.5 ms | Zig KiB | 0.16.4 KiB | 0.16.5 KiB |
|---|---:|---:|---:|---:|---:|---:|
| Receipt | 1.94 | 2.41 | 2.39 | 1,156 | 1,972 | 2,032 |
| Front end | 4.18 | 11.76 | 8.99 | 2,690 | 3,564 | 3,546 |
| Generated, 257 files | 36.63 | 114.81 | 86.78 | 27,442 | 26,776 | 26,780 |
| Dense block | 24.11 | 183.74 | 119.57 | 28,296 | 25,386 | 25,390 |
| Early error | 2.79 | 3.07 | 3.03 | 2,692 | 2,926 | 2,922 |

On the generated input, the [0.16.4](frontend-165-baseline-alloc.csv) and [0.16.5](frontend-165-current-alloc.csv) serial profiles show calls to `fl_copy` falling from 3,823,517 to 1,306,592. String comparisons and byte reads borrow their inputs. The parser can also borrow a token while its cursor stays alive, then retain only the string it returns.

Each of 131,591 token slices now validates UTF-8 and copies the spelling without allocating two temporary `Result` boxes. That accounts for all 263,182 fewer allocations (2,003,465 to 1,740,283). Cumulative requests fell from 91,332,851 to 82,911,027 bytes. These short-lived boxes explain why allocation savings need not translate into lower peak memory.

The [300 samples](frontend-165.csv) and [summary](frontend-165-summary.csv) use 20 shuffled rounds after warm-up, two CPUs, Zig 0.17.1 and Clang 19.1.7 on x86-64 Linux. Both releases parsed the same 79,769 bytes of compiler source. For the allocation comparison, use each release’s object and runtime sources with the current profiler and inputs. The [LLVM comparison](llvm.md) isolates code generation changes from the ownership changes. Regenerate the summary with `python3 bench/frontend.py --summary bench/frontend-165.csv`.

## 0.16.4: parsing the generated project takes 30.9% less time

Throughput rose from 3.57 to 5.16 MiB/s and median peak resident memory fell 13.9%. The Flint front end took 3.3× as long as Zig on the generated project and 7.2× as long on the dense block. The table compares medians within the same run.

| Input | Zig ms | 0.16.3 ms | 0.16.4 ms | Zig KiB | 0.16.3 KiB | 0.16.4 KiB |
|---|---:|---:|---:|---:|---:|---:|
| Receipt | 2.15 | 2.97 | 2.73 | 1,152 | 1,984 | 1,970 |
| Front end | 4.81 | 16.93 | 14.25 | 2,688 | 3,852 | 3,536 |
| Generated, 257 files | 38.68 | 185.90 | 128.49 | 27,504 | 31,132 | 26,800 |
| Dense block | 28.67 | 303.11 | 206.68 | 28,296 | 33,222 | 25,400 |
| Early failure | 3.18 | 3.77 | 3.45 | 2,684 | 2,922 | 2,824 |

The [expression parser](../compiler/src/expr.fl) now forwards unchanged results through binary and pipe parsing. Ordinary statements skip the temporary `Ok` used for bindings, and positive integer expressions skip a callback and an intermediate `Parsed` value. These changes removed 700,000 allocations from the 100,000-statement block compared with the intermediate build below. The [0.16.3](frontend-164-baseline-alloc.csv) and [0.16.4](frontend-164-current-alloc.csv) serial profiles show 2,300,387 and 1,400,362 allocations respectively for the full release comparison.

The [300 samples](frontend-164.csv) and [summary](frontend-164-summary.csv) cover 20 shuffled rounds after warm-up with two workers, Zig 0.17.1 and 79,319 bytes of front-end source. Follow the reproduction steps below with the 0.16.4 checkout as the current version. Regenerate the summary with `python3 bench/frontend.py --summary bench/frontend-164.csv`.

### Intermediate build: lexer, box layout and wildcard projections

On 257 files, the Flint front end took 3.4× as long as Zig, down from 4.6× in the same run. Median peak resident memory fell 14.1%, just below Zig's. The dense block still took 9.2× as long as Zig. The two shortest inputs changed by less than 0.08 ms.

| Input | Zig ms | 0.16.3 ms | Current ms | Zig KiB | 0.16.3 KiB | Current KiB |
|---|---:|---:|---:|---:|---:|---:|
| Receipt | 2.48 | 2.74 | 2.81 | 1,152 | 1,972 | 1,976 |
| Front end | 5.04 | 20.34 | 16.39 | 2,688 | 3,848 | 3,554 |
| Generated, 257 files | 42.21 | 193.85 | 143.98 | 27,438 | 31,184 | 26,786 |
| Dense block | 28.89 | 336.71 | 267.11 | 28,296 | 33,228 | 25,406 |
| Early failure | 3.40 | 3.59 | 3.58 | 2,686 | 2,914 | 2,908 |

The [300 samples](frontend-gap.csv) and [summary](frontend-gap-summary.csv) use the two-worker setup below with 20 shuffled rounds and identical inputs, including 78,968 bytes of front-end source. Compare medians within this run: the machine also took longer to run Zig than in the original 0.16.3 comparison.

The [lexer](../compiler/src/lexer.fl) builds cursors directly and shares punctuation literals. The [runtime](../src/runtime.c) fits constructor tags in the header, saving eight bytes per box. [Pattern matching](../src/sema.zig) skips reads of fields matched by `_`, avoiding a retain and release for managed values.

On the generated project, [baseline](frontend-gap-baseline-alloc.csv) and [intermediate](frontend-gap-current-alloc.csv) serial profiles show allocations falling from 2,955,082 to 2,118,163 and cumulative requested bytes from 155,776,084 to 95,265,355. On the dense block, `fl_make` accounted for 1,800,262 of 2,100,362 allocations. Tracing generated constructor calls showed that all 500,042 `Result` and 300,003 `Parsed` boxes were freed before another 16 generated constructors ran. This led to the parser changes above.

To reproduce, build `front` in separate 0.16.3 and current checkouts using the commands below. Run `bench/frontend.py` in the current checkout with `--baseline` pointing to the 0.16.3 executable and `--reference` pointing to the optimized Zig reference. For allocation profiles, copy the current `compiler/src` into the disposable baseline checkout **after** building both executables. Run `python3 -B bench/frontend_alloc.py compiler/build/program.o` in each checkout without rebuilding. Each object needs its own runtime because the box layout changed.

## 0.16.3: typed trees reduce median time but use more memory on large projects

On the 257-file project, median parsing and import resolution took 6.0% less time. Throughput rose from 3.66 to 3.89 MiB/s. The p95 time rose from 192.91 to 194.80 ms. Peak resident memory rose 4.7%, even though the parser made 4.8% fewer allocations. Seven serial runs also showed higher median peak memory, from 29,640 to 30,968 KiB.

| Input | Zig ms | 0.16.2 ms | 0.16.3 ms | Zig KiB | 0.16.2 KiB | 0.16.3 KiB |
|---|---:|---:|---:|---:|---:|---:|
| Receipt | 2.24 | 2.55 | 2.73 | 1,156 | 1,944 | 1,970 |
| Front end | 4.52 | 17.62 | 16.60 | 2,688 | 3,600 | 3,826 |
| Generated, 257 files | 38.48 | 181.30 | 170.51 | 27,460 | 29,740 | 31,152 |
| Dense block | 25.89 | 307.05 | 293.28 | 28,300 | 34,812 | 33,230 |
| Early failure | 3.15 | 3.28 | 3.38 | 2,692 | 2,880 | 2,924 |

The [300 samples](frontend-163.csv) and [summary](frontend-163-summary.csv) compare both release executables with Zig on identical inputs, including the 78,567 bytes of 0.16.3 front-end source. The table gives medians over 20 shuffled rounds after a warm-up. Each fresh process used the same two CPUs on Linux x86-64 (Intel Xeon at 2.60 GHz, glibc 2.41, Clang 19.1.7, Zig 0.17.1). Runs include startup and file reads with a warm filesystem cache. They exclude tree printing. The `front` executable grew from 318,448 to 381,048 bytes.

| Serial input | 0.16.2 allocations | 0.16.3 allocations | 0.16.2 bytes requested | 0.16.3 bytes requested |
|---|---:|---:|---:|---:|
| Receipt | 2,401 | 2,331 | 149,956 | 144,665 |
| Front end | 244,946 | 235,356 | 13,186,643 | 12,476,563 |
| Generated | 3,102,540 | 2,955,082 | 165,970,408 | 155,776,084 |
| Dense block | 2,300,384 | 2,300,387 | 113,942,166 | 110,542,302 |

The [baseline](frontend-163-baseline-alloc.csv) and [current](frontend-163-current-alloc.csv) profiles measure cumulative allocation, not how many bytes remain live together. The [typed representation](../compiler/src/syntax.fl) stores integer values directly and gives locations their own records. On the dense block, `fl_make` accounted for 100,003 more allocations while the profiler counted 100,000 fewer outside its named operations. These counts don't isolate the cause of the peak memory increase on the generated project.

To reproduce, follow the 0.16.2 instructions below with 0.16.2 as the baseline (`front162` and `old.o`) and 0.16.3 as the current checkout. Substitute `./front162` for `./front161` and `bench/frontend-163.csv` for the archived samples.

## 0.16.2: fewer allocations cut parsing time by 30.4%

On the generated project, median throughput rose from 2.61 to 3.75 MiB/s and median peak memory fell 38.4%. The release `front` executable shrank from 321,560 to 318,448 bytes. Flint still took 4.8× as long as Zig on this project and 12× as long on the dense block. The two shortest runs changed by less than 0.03 ms each.

| Input | Zig ms | 0.16.1 ms | 0.16.2 ms | Zig KiB | 0.16.1 KiB | 0.16.2 KiB |
|---|---:|---:|---:|---:|---:|---:|
| Receipt | 2.18 | 2.52 | 2.54 | 1,156 | 1,964 | 1,984 |
| Front end | 4.35 | 20.41 | 15.49 | 2,636 | 4,340 | 3,446 |
| Generated, 257 files | 36.53 | 254.17 | 176.83 | 27,424 | 48,250 | 29,722 |
| Dense block | 25.30 | 444.84 | 303.12 | 28,300 | 58,190 | 34,782 |
| Early failure | 2.98 | 3.21 | 3.20 | 2,690 | 2,884 | 2,862 |

The [300 samples](frontend-162.csv) cover 20 shuffled rounds after warm-up on the same two CPUs. Each process reads, parses and resolves imports without printing a tree. The [summary](frontend-162-summary.csv) reports medians and p95. Compare releases within this run: all three read the 0.16.2 sources and share the same host conditions.

The [baseline](frontend-162-baseline-alloc.csv) and [current](frontend-162-current-alloc.csv) serial profiles link both objects against the 0.16.2 runtime. On the generated input, allocations fell from 7,955,630 to 3,102,540 and cumulative requested bytes fell from 343,277,236 to 165,970,408. Both backends now store literal strings and fieldless constructors in read-only memory. The lexer made 826,718 `bytes.get_or` calls without allocating a result. The dense block still required 2,300,384 allocations.

### Reproduce the 0.16.2 run

Build the 0.16.1 tag with the first two commands below. Save its `compiler/build/front` and `compiler/build/program.o` as `front161` and `old.o` in the 0.16.2 checkout. Run there with Zig 0.17.1, Clang, GCC, GNU ld, GNU time and Python 3 on Linux:

```sh
zig build -Doptimize=fast
(cd compiler && ../zig-out/bin/flint build --release)
zig build-exe src/frontend_reference.zig -O ReleaseFast -femit-bin=frontend-reference
python3 bench/frontend.py compiler/build/front --reference ./frontend-reference \
  --baseline ./front161 --output matched.csv > matched-summary.csv
python3 bench/frontend.py --summary bench/frontend-162.csv
python3 -B bench/frontend_alloc.py old.o > baseline-alloc.csv
python3 -B bench/frontend_alloc.py compiler/build/program.o > current-alloc.csv
stat -c '%s %n' front161 compiler/build/front
```

## 0.16.1: streaming cuts early failure memory by 98.5%

Flint 0.16.1 cut median peak memory by 98.5% on an early syntax error and 28.7% on a valid block of 100,000 statements. It parsed the generated project 10% faster than 0.16.0 but still took 7.2× as long as Zig.

| Input | Zig ms | 0.16.0 ms | 0.16.1 ms | Zig KiB | 0.16.0 KiB | 0.16.1 KiB |
|---|---:|---:|---:|---:|---:|---:|
| Receipt | 2.44 | 2.67 | 2.77 | 1,156 | 1,956 | 1,950 |
| Front end | 4.76 | 23.74 | 25.37 | 2,636 | 4,970 | 4,318 |
| Generated, 257 files | 37.71 | 302.39 | 272.28 | 27,432 | 49,188 | 48,244 |
| Dense block | 26.50 | 533.03 | 486.22 | 28,298 | 81,598 | 58,168 |
| Early failure | 3.21 | 607.50 | 3.56 | 2,692 | 190,062 | 2,884 |

Each cell shows median wall time or peak resident memory over 20 shuffled rounds after one warm-up. The [driver](frontend.py) pins all three programs to the same two CPUs and sets `FLINT_WORKERS=2`. Each process reads the same project, parses it and resolves imports without formatting a tree. GNU time startup and cleanup count towards elapsed time. The [300 samples](frontend-matched.csv) and [summary with p95](frontend-matched-summary.csv) use `baseline` for 0.16.0 and `flint` for 0.16.1. The early failure's byte rate counts the whole file, including the unparsed suffix.

The small timing differences need caution. In a separate 50-round check, parallel self-parse medians reversed order: 23.81 ms for 0.16.0 and 22.13 ms for 0.16.1. Serial medians were 35.18 and 34.39 ms. Even an empty source file took 1,924 KiB in Flint and 1,088 KiB in Zig. That 836 KiB gap already exceeds the 794 KiB gap on receipt. On larger inputs, retained trees and allocation volume warrant further work.

### Streaming removes the token list, not the syntax tree

The [lexer](../compiler/src/lexer.fl) shares a file snapshot between cursors. It only scans ahead when the parser asks. The early failure starts with `fn ( ` followed by 400,000 `()` pairs. All three programs read the file and report `src/main.fl:1:4: expected a name`. Flint 0.16.0 built the entire token list before rejecting `(`. The new parser stops there.

On valid input, the [statement parser](../compiler/src/expr.fl) retains an expression node and a statement node for each `1`, plus list cells, tags and values. To separate that cost from file size, I kept the dense source at 200,011 bytes and replaced statements with spaces. Over five runs each, median peak RSS grew from 1,996 KiB for one statement to 16,100 KiB for 25,000, 30,124 KiB for 50,000 and 58,176 KiB for 100,000. Zig grew from 1,148 to 28,304 KiB. Both parsers read the same number of bytes at every size.

### Most allocations came from strings and boxed values

| Serial input | 0.16.0 allocations | 0.16.1 allocations | 0.16.0 bytes requested | 0.16.1 bytes requested |
|---|---:|---:|---:|---:|
| Receipt | 6,185 | 6,030 | 286,904 | 283,388 |
| Front end | 607,225 | 591,966 | 25,792,602 | 25,467,013 |
| Generated | 8,137,662 | 7,955,630 | 346,778,690 | 343,277,236 |

The [0.16.0](frontend-alloc-160.csv) and [0.16.1](frontend-alloc-161.csv) profiles link each release's `program.o` against the same runtime and parse the same files. The [profiler](frontend_alloc.c) uses GNU ld `--wrap` in serial mode. It counts each allocation once under the outermost wrapped operation. Calls within the same object and internal libc allocations can escape interception. Requested bytes include the full new size of `realloc`, even for in-place growth. They measure cumulative work, not peak memory.

On the generated project, `fl_literal` and `fl_make` account for 84% of requested bytes. Another 826,769 `bytes.get` calls allocate 33 MB of boxed results. Streaming shortens token lifetimes but leaves most of this work intact. In a controlled self-parse, replacing two string comparisons per advance with a `Stopped` constructor cut allocations from 626,696 to 591,966. Typed trees can remove more string tags. The profile measures allocation volume, not the fraction of elapsed time spent allocating.

### Reproduce the 0.16.1 comparison

Use Linux with two available CPUs, Zig 0.17.1, Clang, GCC, GNU ld, GNU time and Python 3. From a 0.16.0 checkout, build `flint` and `front` with the first two commands below. Save `compiler/build/front` and `compiler/build/program.o` as `front160` and `old.o` in the 0.16.1 checkout. Run these commands there:

```sh
zig build -Doptimize=fast
(cd compiler && ../zig-out/bin/flint build --release)
zig build-exe src/frontend_reference.zig -O ReleaseFast -femit-bin=frontend-reference
python3 bench/frontend.py compiler/build/front --reference ./frontend-reference \
  --baseline ./front160 --output matched.csv > matched-summary.csv
python3 bench/frontend.py --summary bench/frontend-matched.csv
python3 -B bench/frontend_alloc.py old.o > alloc-160.csv
python3 -B bench/frontend_alloc.py compiler/build/program.o > alloc-161.csv
```

## 0.16.0: two workers cut self-parse time by 29%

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

### Reproduce the 240 samples from 0.16.0

Run from the repository root with Zig 0.17.1, Clang, Python 3 and GNU time. This run used Clang 19.1.7, glibc 2.41 and two available x86-64 Intel Xeon CPUs at 2.60 GHz. Each round shuffles the three projects across serial mode and one, two and four workers with seed 13. Discard the first round and report medians and nearest-rank p95 over 20 rounds. The [summary](frontend-summary.csv) includes every configuration and can be regenerated from the [raw samples](frontend.csv).

```sh
zig build -Doptimize=fast
(cd compiler && ../zig-out/bin/flint build --release)
python3 bench/frontend.py compiler/build/front --output frontend.csv > frontend-summary.csv
python3 bench/frontend.py --summary bench/frontend.csv
```
