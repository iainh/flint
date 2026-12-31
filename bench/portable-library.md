# Stable sorting and binary encoding

Both changes run in Flint, with the same public functions on both compilers.
The table shows median wall time in milliseconds, before → after. Peak RSS
changed by less than 0.1 MiB in every pair. The 36-byte encoding case mainly
measures process startup.

| Workload | Self-hosted compiler's program | Zig bootstrap compiler's program |
| --- | ---: | ---: |
| Sort 100,001 equal values | 182.70 → 101.48 | 111.62 → 57.54 |
| Sort 100,001 cyclic keys | 214.07 → 138.12 | 146.62 → 86.87 |
| Sort 100,001 scattered keys | 254.12 → 174.60 | 168.30 → 109.52 |
| Encode 36 bytes | 1.90 → 1.83 | 1.98 → 1.82 |
| Encode 384 KiB | 597.79 → 151.50 | 329.46 → 153.28 |
| Encode 1.5 MiB | 2,212.41 → 564.52 | 1,193.95 → 534.32 |

## Sorting passes the unused suffix to the next call

The old code measured every sublist and copied the left half at every split.
Following [Cohen and Sakaguchi](https://arxiv.org/abs/2403.08173), the new
sort measures the input once. Each recursive call returns a sorted prefix and
the remaining input. Unlike their alternating merge, Flint keeps its existing
ascending merge so it calls the comparator in the same order, including ties.

Run this program with `0`, `1` and `7919` on separate runs. Check the fold
against Python's stable `sorted(values, key=lambda x: x % 1009)` with values
`i * k % 100003` for `i` from 1 through 100,001.

```flint
import flint/list
import flint/int
import flint/io

fn make(n: Int, scale: Int, out: List(Int)) -> List(Int) {
  case n {
    0 -> out
    _ -> make(n - 1, scale, [(n * scale) % 100003, ..out])
  }
}

pub fn main() {
  let assert Ok(raw) = io.read_line()
  let assert Ok(k) = int.parse(raw)
  let input = make(100001, k, [])
  let sorted = list.sort(input, by: fn(a, b) { int.compare(a % 1009, b % 1009) })
  io.println_int(list.fold(sorted, 0, fn(h, x) { (h * 31 + x) % 1000000007 }))
}
```

## Encoding writes up to eight digits at a time

The encoder reads indices at bit offsets and packs ASCII digits into one
integer instead of slicing the alphabet and creating a string for every digit.
It uses scalar table lookups as in [Muła and Lemire, §2.2](https://arxiv.org/abs/1704.00605)
and Zig 0.17.1's `std/base64.zig`. It doesn't require AVX2.

Feed this program one line of `abcdef` repeated 6, 65,536 or 262,144 times.
Compare all three lines with Python's `base64.b16encode`, `b64encode` and
`urlsafe_b64encode` (strip trailing `=` only from the last result).

```flint
import flint/bit_array as bits
import flint/io

pub fn main() -> Nil {
  let assert Ok(line) = io.read_line()
  let input = bits.from_string(line)
  io.println(bits.base16_encode(input))
  io.println(bits.base64_encode(input, True))
  io.println(bits.base64_url_encode(input, False))
}
```

## Measurement conditions

Use a fresh project per build with each program as `src/main.fl`. Compare
the library at `a3a213d` with the changed library. Rebuild the Zig compiler
for each version because it embeds the library (`zig build -Doptimize=ReleaseFast`,
then `flint build --release`). For the self-hosted compiler, use the same
`front --build` executable with each source tree and a fixed runtime.

On x86-64 Linux, run one warm-up pair followed by ten alternating pairs per
case, one process at a time. Measure elapsed time around GNU time with
`-f %M -o rss`, piping input and capturing output. Timings include startup,
input, output and cleanup. They exclude compilation and the Python checks.
