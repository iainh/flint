# Integer conversion and UTF-8 validation

**Flint 0.24 formats integers in Flint, which is slower.** `int.to_string` shares one loop with the other bases. Formatting 7 takes 54 ns in `flint` and 57 ns in `front`, where the C took 11 ns. A 19-digit number takes 158 and 188 ns instead of 18 ns. The formatting rows below measure the C that it replaced.

Formatting 500,000 decimal integers took 6.5–10.0 ms instead of 25.3–29.5 ms. Parsing benefits most on long inputs. Checking an ASCII prefix in 16-byte blocks cut validation time by 89% for ASCII text. These are shared runtime measurements, not end-to-end compiler speedups.

| [Case](conversions.c) | Input | Before, ms | After, ms |
|---|---|---:|---:|
| format0 | 7 | 26.08 | 7.93 |
| format1 | −42 | 25.29 | 6.53 |
| format2 | 10001 | 26.05 | 6.94 |
| format3 | Minimum Int | 29.45 | 9.73 |
| format4 | Maximum Int | 28.38 | 10.00 |
| format5 | −1234567890123456 | 28.84 | 9.21 |
| utf80 | ASCII | 11.98 | 1.33 |
| utf81 | Source lines with π | 13.78 | 13.69 |
| utf82 | 東京 | 40.08 | 39.78 |
| utf83 | Alternating aπ | 39.70 | 40.74 |

That C wrote pairs of decimal digits from right to left, like Zig 0.17.1 `std.Io.Writer` and `std.fmt.digits2`. [Rust 1.85.1](https://github.com/rust-lang/rust/blob/1.85.1/library/core/src/fmt/num.rs#L253-L296) also groups pairs into fours. It used the scalar lookup technique discussed by [Champagne Gareau and Lemire](https://arxiv.org/abs/2604.26019), without requiring AVX-512. For parsing, [Rust’s checked loop](https://github.com/rust-lang/rust/blob/1.85.1/library/core/src/num/mod.rs#L1460-L1495) and Zig `std.fmt.parseIntWithSign` check arithmetic directly. Flint accumulates negative digits so it can represent the minimum signed integer.

[Keiser and Lemire, §4](https://arxiv.org/abs/2010.03090) describe combining two words to check their high bits. Trying this at every ASCII run as in [Rust’s validator](https://github.com/rust-lang/rust/blob/1.85.1/library/core/src/str/validations.rs#L217-L245) cost 31% on alternating `aπ` in an initial trial. Following Zig `std.unicode.utf8ValidateSliceImpl`, Flint now only probes the prefix, then validates every remaining scalar normally.

## Floats are converted in Flint

[decimal.fl](../src/decimal.fl) replaces C that called `snprintf` and `strtod` for each digit it tried. Printing takes 5–20% as long and parsing takes 53–98% as long. Every result is still correctly rounded.

| Nanoseconds per number, with a line of I/O | C | `flint` | `front` |
|---|---:|---:|---:|
| Print 2 decimal places, such as `417.25` | 1,172 | 237 | 304 |
| Print a random number below 1 | 3,754 | 390 | 431 |
| Print a random number from 1e25 to 1e250 | 8,766 | 484 | 686 |
| Print a random number from 1e−300 to 1e−260 | 6,639 | 606 | 647 |
| Parse the first group twice | 481 | 280 | 356 |
| Parse the second group twice | 506 | 349 | 442 |
| Parse the third group twice | 720 | 517 | 469 |
| Parse the fourth group twice | 652 | 193 | 600 |

Up to 15 digits need one rounded operation ([Clinger](https://doi.org/10.1145/93542.93557)). Other numbers multiply by a power of ten as a sum of two Floats ([Dekker](https://doi.org/10.1007/BF01397083)) and accept the result when the error cannot change its rounding ([Ziv](https://doi.org/10.1145/114697.116813)). Exact integers settle the rest: ties, numbers very close to one, and subnormals, which take about 55 µs. C's `strtod` and Flint gave the same bits for every text that both accept, out of 87,000 that include ties, both neighbours of each tie and 26,000 numbers around the subnormal boundary. `float.literal_bits` now rejects texts that are not Flint literals: C also read `.43`, with no digit before the point, and `1e-91`, with no point. Printing gave the same text for 150,000 numbers.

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
