# Trimming from the end

`string.trim_end` took 26.7 ns instead of 60.6 ns for a short line with CRLF.
Scanning backwards stops at the first non-whitespace scalar. If the string
changes, Flint still copies the retained prefix. All-whitespace input still
requires a full scan. The API and `whitespace` predicate are unchanged.

## Matched results

Median ns per call across 12 alternating pairs on Linux x86-64, Intel Xeon
2.60 GHz, GCC 14.2.0. Each process checks the result before timing repeated
calls on the same shared input, including `fl_copy` and `fl_drop`. These are
warm microbenchmarks, not whole-program timings. The last column gives
`malloc` calls and requested bytes per operation in **both** builds. It covers
the runtime's string allocations, excluding input setup and libc internals.
It does not measure peak RSS.

| Input | Before | After | Speedup | Calls / bytes |
| --- | ---: | ---: | ---: | ---: |
| Empty | 23.3 | 23.1 | 1.01× | 0 / 0 |
| 18 ASCII bytes, clean | 42.7 | 23.4 | 1.82× | 0 / 0 |
| Same line plus CRLF | 60.6 | 26.7 | 2.27× | 1 / 51 |
| 4096 copies of `café🍁` plus U+3000 and LF | 46,704 | 934 | 49.98× | 1 / 36,897 |
| 32,768 ASCII spaces | 50,566 | 30,207 | 1.67× | 1 / 33 |
| 16,384 U+3000 spaces | 35,427 | 29,892 | 1.19× | 1 / 33 |

To reproduce from the repository root in Bash, run the following and take
the median of the second field for each case in each binary's output.

```sh
d=$(mktemp -d)
git show 085692f:src/string.c > "$d/base.c"
for src in "$d/base.c" src/string.c; do
    cc -std=c11 -O3 -DFLINT_NO_MAIN -Isrc bench/string-trim.c src/runtime.c "$src" \
        -Wl,--wrap=malloc -o "$d/$(basename "$src" .c)"
done
for i in {1..12}; do
    order='base string'
    if ((i % 2 == 0)); then order='string base'; fi
    for v in $order; do taskset -c 0 "$d/$v" >> "$d/$v.txt"; done
done
cat "$d/base.txt" "$d/string.txt"
```

## Why reverse decoding works

[Zig 0.15.2 `trimEnd`](https://github.com/ziglang/zig/blob/0.15.2/lib/std/mem.zig#L1216-L1220)
walks backwards by element. Flint needs Unicode scalars rather than individual
bytes. [Rust 1.90 `trim_end`](https://github.com/rust-lang/rust/blob/1.90.0/library/core/src/str/mod.rs#L2221-L2223)
uses a [reverse search for the first rejection](https://github.com/rust-lang/rust/blob/1.90.0/library/core/src/str/mod.rs#L2563-L2574).
Like [Rust's reverse decoder](https://github.com/rust-lang/rust/blob/1.90.0/library/core/src/str/validations.rs#L78-L110),
Flint can locate the lead byte from the suffix because `String` is valid UTF-8.
Three consecutive continuation bytes identify a four-byte scalar, outside
[Unicode 17 White_Space](https://www.unicode.org/Public/17.0.0/ucd/PropList.txt).
Clausecker and Lemire describe this self-synchronizing encoding in
[Transcoding Unicode Characters with AVX-512 Instructions](https://doi.org/10.1002/spe.3261)
(2023, §2.2, Table 1). Flint uses scalar code and needs no SIMD extensions.
