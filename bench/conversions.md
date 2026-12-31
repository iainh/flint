# Integer conversion and UTF-8 validation

Formatting 500,000 decimal integers took 6.5–10.0 ms instead of 25.3–29.5 ms. Parsing benefits most on long inputs. Checking an ASCII prefix in 16-byte blocks cut validation time by 89% for ASCII text. These are shared runtime measurements, not end-to-end compiler speedups.

| [Case](conversions.c) | Input | Before, ms | After, ms |
|---|---|---:|---:|
| format0 | 7 | 26.08 | 7.93 |
| format1 | −42 | 25.29 | 6.53 |
| format2 | 10001 | 26.05 | 6.94 |
| format3 | Minimum Int | 29.45 | 9.73 |
| format4 | Maximum Int | 28.38 | 10.00 |
| format5 | −1234567890123456 | 28.84 | 9.21 |
| parse0 | 7 | 13.91 | 13.84 |
| parse1 | −42 | 13.98 | 13.81 |
| parse2 | 10001 | 14.82 | 14.07 |
| parse3 | Minimum Int | 33.18 | 19.09 |
| parse4 | Maximum Int | 33.16 | 19.49 |
| parse5 | −1234567890123456 | 28.66 | 17.86 |
| hex | 7fffffffffffffff | 30.03 | 18.96 |
| utf80 | ASCII | 11.98 | 1.33 |
| utf81 | Source lines with π | 13.78 | 13.69 |
| utf82 | 東京 | 40.08 | 39.78 |
| utf83 | Alternating aπ | 39.70 | 40.74 |

The [runtime](../src/runtime.c) writes pairs of decimal digits from right to left, like Zig 0.17.1 `std.Io.Writer` and `std.fmt.digits2`. [Rust 1.85.1](https://github.com/rust-lang/rust/blob/1.85.1/library/core/src/fmt/num.rs#L253-L296) also groups pairs into fours. We use the scalar lookup technique discussed by [Champagne Gareau and Lemire](https://arxiv.org/abs/2604.26019), without requiring AVX-512. For parsing, [Rust’s checked loop](https://github.com/rust-lang/rust/blob/1.85.1/library/core/src/num/mod.rs#L1460-L1495) and Zig `std.fmt.parseIntWithSign` check arithmetic directly. Flint accumulates negative digits so it can represent the minimum signed integer.

[Keiser and Lemire, §4](https://arxiv.org/abs/2010.03090) describe combining two words to check their high bits. Trying this at every ASCII run as in [Rust’s validator](https://github.com/rust-lang/rust/blob/1.85.1/library/core/src/str/validations.rs#L217-L245) cost 31% on alternating `aπ` in an initial trial. Following Zig `std.unicode.utf8ValidateSliceImpl`, Flint now only probes the prefix, then validates every remaining scalar normally.

## Reproduce the measurements

On Linux x86-64, Intel Xeon 2.60 GHz, Clang 19.1.7 and glibc 2.41, we discarded one warm-up pair and took the median of 12 alternating pairs. Integer cases include allocation and release. Validation checks 512 buffers of up to 64 KiB each. The driver prints nanoseconds. Median whole-process peak RSS was 1,708 versus 1,730 KiB. Neither optimization adds a heap allocation.

```sh
mkdir -p build/conversions
git show 085692f:src/runtime.c > build/conversions/base.c
for src in build/conversions/base.c src/runtime.c; do
  clang -O2 -DFLINT_NO_MAIN -Isrc bench/conversions.c "$src" -o "build/conversions/$(basename "$src" .c)"
done
for i in $(seq 0 12); do
  order='base runtime'
  if [ $((i % 2)) = 1 ]; then order='runtime base'; fi
  for version in $order; do
    echo "$i $version"
    /usr/bin/time -f '%M KiB' "build/conversions/$version"
  done
done
```
