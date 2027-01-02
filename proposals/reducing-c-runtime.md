# A smaller C runtime for Flint

**Proposal.** Make ordinary Flint fast enough to implement its own standard library. Start with a `case` on `bytes.get`. A developer should be able to extract a helper, match a `Result` or compose two library calls without having to know which spelling avoids a heap allocation. Use the same optimizations for application code and the library.

| Phase | What moves to Flint | Release check |
| --- | --- | --- |
| 1. Paths | Joining paths and finding components | Delete `src/path.c`. Run the same Flint cases through both interpreters and native compilers, including a Windows bootstrap. |
| 2. Input and numbers | Batch tokenization, integer parsing and selected byte scans | `src/batch.c` and `fl_parse` are gone. Reject overflow without trapping. Compare throughput and allocations. |
| 3. Binary data and text | Encoding, Unicode lookup and text traversal | Port one binary encoder and one Unicode operation without allocating per byte or building tables at startup. |
| 4. Platform services | Policy shared by Linux and Windows | Replace one duplicated filesystem operation with a Flint implementation over narrower native calls. Preserve errors, ordering and cleanup. |

Decide on each phase separately. Keep allocation, OS calls and synchronization native. Before adding a primitive, show an ordinary Flint program that needs it, measure the cost and try improving an existing operation first. A faster spelling is a useful experimental control, not a requirement we should put in the user guide.

The [roadmap](../ROADMAP.md#make-ordinary-code-allocate-less) separates three ownership decisions. [Borrow a field](field-projection-borrowing.md) while its parent stays live, [transfer it](field-transfer.md) when the parent dies and the field escapes, and [infer reader parameters](borrow-inference.md) so extracting a helper preserves those savings. None of these eliminates a temporary `Result` box on its own.

## Where ordinary Flint pays for temporary values

These are whole-process `malloc` counts from small Flint programs, including argument handling and printing. Each row ran with 16, 256 and 4,096 units of input. The Zig-based `flint` 0.22.0 compiler gave identical counts in development and release builds on Linux x86-64 with glibc 2.41. Each fresh process received a mode and one input string via `args.all()`. A preloaded counter intercepted `malloc` and `realloc` separately. The driver checked the full output against an independently computed answer.

| Operation | 16 | 256 | 4,096 |
| --- | ---: | ---: | ---: |
| Find a component start with `case bytes.get` | 25 | 265 | 4,105 |
| Same search with `bytes.get_or` | 8 | 8 | 8 |
| Split integers and count tokens | 41 | 521 | 8,201 |
| Split, `list.try_map` with `int.parse`, then sum | 74 | 1,034 | 16,394 |
| Match UTF-8 codepoints and sum their values | 74 | 1,034 | 16,394 |
| Trim one space from each end | 9 | 9 | 9 |
| Split names and join them again | 41 | 521 | 8,201 |
| Split names, sort with `string.compare` and join | 132 | 2,760 | 56,328 |

Only the two path searches perform identical work. The other controls isolate stages or show scaling. These are allocation counts, not timings, and exclude `realloc`. The token and name probes exercise library code in memory, outside stdin and directory enumeration. Measure those boundaries separately before replacing C.

Three compiler techniques recur across the ports:

- **Keep the owner live while reading.** Extend [borrowed reads](../src/ir.zig) and [last-use analysis](../compiler/src/live.fl) through small helpers. [Ullrich and de Moura](https://arxiv.org/abs/1908.05647) infer borrowed parameters in an eager functional language. [Brandon et al.](https://doi.org/10.1145/3798221) infer lifetimes and insert reference counting where needed. The [Flint borrowing experiment](borrow-inference.md) shows why extracting a byte reader into a helper costs a retain and release per byte. Start with private readers. Retain an owner when a value escapes or the proof fails.
- **Remove temporary values between a producer and its consumer.** [Coutts, Leshchinskiy and Stewart](https://doi.org/10.1145/1291151.1291199) expose list operations to ordinary compiler optimizations. Flint evaluates eagerly. Don't interleave callbacks, skip a trap or move I/O just because the intermediate list has one use. `@no_suspend` and `@noescape` don't prove purity.
- **Reuse storage at the point it would be released.** [Lorenzen and Leijen](https://doi.org/10.1145/3547634) show why retaining dead objects for speculative reuse can increase peak memory. Prefer nearby, layout-compatible replacements. Check exclusivity before overwriting anything and measure peak memory with snapshots retained.

These papers motivate experiments. Their performance results apply to their own languages and workloads. The Flint measurements above are the baseline for deciding which experiments to run.

## Count the code we have to maintain

At the proposal baseline, `wc -l src/*.c` counts 5,268 lines across all targets. A Linux executable doesn't include the Windows implementations. These counts describe maintenance work, not binary size or time spent in each component.

| Source | Lines | Boundary to preserve |
| --- | ---: | --- |
| [Bytes](../src/bytes.c), [bit arrays](../src/bit_array.c) and strings | 1,097 | Storage, shared slices and measured fast paths |
| Filesystem and processes on [Linux](../src/fs_posix.c) and [Windows](../src/fs_win.c) | 1,833 | OS handles, platform encodings, blocking calls and cleanup |
| [Pool](../src/pool.c), task maps, scopes and [host admission](../src/host.c) | 597 | Synchronization, cancellation, callback admission and joins |
| [Core runtime](../src/runtime.c) | 1,593 | Allocation, reference counts, object layout, startup and traps |

Report the net change in handwritten C, including headers and compiler support, alongside the number of retired runtime entry points and compiler special cases. Count generated Unicode data, generated adapters and application shims separately. Moving code into a header or a compiler emitter doesn't retire an implementation. Keep C tests that exercise the C interface.

**In 0.24, `src` holds 8,157 lines of C and headers, down from 14,505 in 0.23.1.** Generated Unicode tables account for 4,658 of the 6,348 lines removed, and handwritten code for the other 1,690. The library gained about 2,700 lines of Flint, including documentation. What remains is mostly the work that this proposal keeps native:

| What remains in C | Lines |
| --- | ---: |
| Tasks, channels, actors, supervision and timers | 4,810 |
| Files and processes on Linux and Windows | 1,799 |
| Allocation, object layout, strings, arrays, input and startup | 1,282 |
| Bit array and byte storage | 266 |

Two small pieces could still move. Hashing and comparing strings stays in C because every symbol table in `front` uses it, and passing a key to a Flint walk would count a reference per lookup. The checks on file names stay next to the OS calls that they guard.

## Phase 1: Run one path implementation everywhere

**Implemented in 0.24.** [path.fl](../src/path.fl) replaces 82 lines of C. It gave the same answers as the old code on 300,000 random paths under each platform's rules. `basename` and `dirname` make the same number of allocations for a 16-byte component as for a 4,096-byte one. `process.host_target()` now works in both interpreters.

Replace the empty bodies in [path.fl](../src/path.fl) with ordinary `@no_suspend` functions. Here is the measured Linux search after trimming trailing separators. The input was `α/` followed by repeated `y` bytes. Both versions returned byte offset 3.

```flint
fn start(data: bytes.Bytes, end: Int) -> Int {
  case bytes.get(data, end - 1) {
    Error(_) | Ok(47) -> end
    Ok(_) -> start(data, end - 1)
  }
}
```

[The runtime](../src/bytes.c) already reads a byte with a fallback, then boxes `Ok` or `Error`. When a `case` immediately consumes that result, branch on the bounds check and pass the byte directly. The control used `bytes.get_or(data, end - 1, -1)` and matched `-1 | 47`. Keep the sentinel private to generated code. Reuse the borrowed read when its owner remains live. If the program stores the result in a list, it must still get an ordinary `Result`.

**First check:** the search should make a constant number of allocations as the component grows. Repeat with a helper around `bytes.get` and in a project module outside `flint/path`. Test indices −1, zero, the last byte and one past the end, including byte values 0 and 255. Verify the index expression runs once. Use the same immediate-match rule for `string.byte_slice` while retaining its UTF-8 boundary checks.

For `basename` and `dirname`, track root and component boundaries, then copy only the final range. ASCII separators never cut a UTF-8 scalar. For `join`, write `left <> "/" <> right` and check that the existing `fl_concat_many` path produces one output without an intermediate string. Returning either operand unchanged should need no output allocation. Count platform-query allocations separately so a fixed cost on short paths doesn't escape the scaling check.

Pass the Windows rule choice to private helpers. Follow the [editor's platform selection](../compiler/src/editor_path.fl) where available. First exercise `process.host_target()` in both interpreters. If either lacks it, implement that existing query there rather than teaching the interpreter three path algorithms. Native code must use the platform of the running binary: [Windows stage 1](../USING_FLINT.md#bootstrap-flint-on-windows) starts from LLVM emitted on Linux. Never bake the emitting machine's path rules into that IR.

Move the behavioural cases from [fs.c](../tests/fs.c) and [windows.c](../tests/windows.c) into Flint fixtures before deleting the old functions. Run them against the old and new implementations on the same platform. Include these distinctions:

| Input | Linux | Windows |
| --- | --- | --- |
| `join("C:", "b")` | `"C:/b"` | `"C:b"` |
| `join("a", "D:b")` | `"a/D:b"` | `"D:b"` |
| `dirname("//server/share/file")` | `"//server/share"` | `"//server/share/"` |
| `basename("a\\b")` | `"a\\b"` | `"b"` |

Also cover empty operands, repeated separators, embedded NUL, multibyte names, long paths and roots where `dirname(root) == root`. Keep `.` and `..` lexical. Verify the public functions still work in a worker-safe callback.

Retire the [intrinsic mappings](../compiler/src/intrinsic.fl), interpreter dispatch in [Zig](../src/interpreter.zig) and [Flint](../compiler/src/interpret.fl), and the declarations in [rt.h](../src/rt.h). Remove `path.c` from the Zig build and embedded sources, the self-hosted source linker, both runtime packaging scripts, Windows CI and standalone benchmark builds. Check a warm rebuild from the old cache as well as a clean build. No object should still require `fl_path_*`.

## Phase 2: Let the parser consume tokens directly

**Integer parsing and `task.read_ints` are done in 0.24.** [`int.parse`](../src/int.fl) and the [batch reader](../src/task.fl) are ordinary Flint. Release builds return the `Result` in registers, compare with a quotient by multiplying and lend the text to the digit loop. Against the C parser with a digit loop that checks each product, parsing takes 4–23% less time up to 10 digits and 21–55% more on 19 digits. Fusing a split with its consumer, described below, remains open.

**Float conversion is done too.** [decimal.fl](../src/decimal.fl) parses and prints Floats with correct rounding and without `strtod` or `snprintf`. [Printing takes 5–20% as long as the C loop](../bench/conversions.md#floats-are-converted-in-flint).

**`echo` and `string.inspect` follow.** [inspect.fl](../src/inspect.fl) walks a value and the layout of its type in Flint, so the C printer and the self-hosted interpreter's copy of it are gone. A program that formats a tree of 1,023 records takes 5% longer in `flint` and 33% longer in `front`.

The probe used alternating `12` and `-7` tokens with one space between them. `list.try_map(string.split(text, " "), int.parse)` followed by `int.sum` returned 10,240 for 4,096 tokens. Splitting and counting already cost 8,201 allocations. Adding parsing and summing cost another 8,193. Optimizing just the digit loop would miss the intermediate strings, lists and results.

Start with the [existing list fusion pass](../src/list_fusion.zig), which handles a narrow countdown producer and fold. Test a single-use split feeding a known `try_map` callback. Keep the source alive and pass token bounds to a private specialization of the same parser. Match the parse result directly as in phase 1. Construct the requested `List(Int)` once. If a callback retains a token, materialize the string it keeps. If its effects are unknown, keep the ordinary calls. [Ellmann and Neumann](https://www.vldb.org/pvldb/vol19/p3579-ellmann.pdf) combine parsing and processing over input buffers. Borrow that idea without introducing parallel reads or speculative execution.

**The probe isn't a replacement for `task.read_ints`.** Splitting on one literal space preserves empty fields, while the batch reader skips runs of whitespace. Keep both contracts. Compare leading and repeated separators, tabs, CRLF and an invalid middle token. A later callback must never run after `try_map` fails. Conversely, an eager producer with an observable failure must finish before its consumer starts.

1. Keep stream locking and reads native. Give the Flint loop unambiguous data, EOF and read-error outcomes. Reuse an existing read operation if it preserves those distinctions. Don't impose a new line limit or treat an invalid record as EOF.
2. Tokenize in Flint and call `int.parse`. Preserve whitespace handling, input order, rejection of embedded NUL and the rule that reading finishes before CPU work starts. Check empty input, a final line without LF, a malformed last token and an input large enough to expose stack growth.
3. Implement `int.parse` through `int.base_parse` in Flint. Accumulate a negative value so the minimum `Int` fits. Check the bound **before** multiplication and subtraction because overflowing Flint arithmetic traps. Test both extrema, one past each, signs without digits and bases 2, 36 and out of range. Remove the native parser once no C or generated caller remains.

For decimal parsing, specialize the ordinary `base_parse(text, 10)` call so the loop can share its overflow bounds across digits. Compare it with a dynamic base of 10 and with bases 2 and 36. Keep `Error(Nil)` on malformed or overflowing inputs. Require no allocations per digit, no temporary token strings in the fused case and bounded stack use. Attribute the unavoidable result list separately. For the sum probe, don't accumulate early: an overflowing prefix followed by a bad token must return the parse error before any sum runs.

`bytes.skip_spaces`, `bytes.skip_ascii_word` and `bytes.decode` are ordinary Flint in 0.24. Neither compiler needs its own word scan any more. With these and the string port, parsing the compiler's sources takes about 2% less time. `bytes.skip_ascii_line` followed, along with `string.find`, `split` and `compare`, and the SSE2 and NEON code is gone. Searching for a short string takes [less time than with the C](../bench/strings.md). Scanning a line and ordering long strings take longer.

### Vectorize byte loops in the compilers

**This is planned after 0.24, which ships the scalar loops.** LLVM turns the Flint line scan into nearly the same code as a scalar C loop, and the two take the same time. The overflow check on the index costs nothing measurable. The rest of the gap is SIMD. Nanoseconds per line on x86-64, median of 15 runs with Clang 19:

| Line | C with SSE2 | Scalar C | Flint | Flint's loop as `<16 x i8>` LLVM |
| --- | ---: | ---: | ---: | ---: |
| 4 bytes | 2.1 | 5.3 | 4.0 | 2.4 |
| 30 bytes | 3.4 | 30 | 16 | 3.1 |
| 80 bytes | 13 | 56 | 54 | 6.2 |
| 1,000 bytes | 355 | 496 | 501 | 70 |
| Comments in Flint's sources | 8.0 | 32 | 31 | 5.7 |

The last column is hand-written. It stopped at the same offset as scalar C in every one of about 2 million scans. The C is slower on long lines because Clang adds each step's bit count to the index, so a step waits for the one before. Return from the block that finds the byte instead.

LLVM won't do this for us. Clang 19 doesn't vectorize a loop with a data-dependent exit. LLVM 21 does when the readable size is a constant, but reports "potentially faulting early exit loop" when it is a run-time length.

Recognize a self tail call that reads one byte with `bytes.get_or`, compares it with constants and steps by one. Apply the same comparisons to 16 bytes while that many remain, and finish with the scalar loop. LLVM vector types serve both x86-64 and ARM64.

**Choose the loops with care.** Vector word and space scans are 2 to 6 times faster alone, yet each made parsing about 1% slower, as in [an earlier trial](../bench/bootstrap.md#simd-helps-most-on-long-comments). One rule to test is to vectorize only a loop that stops on few byte values. The line scan itself changed the time to parse the compiler by less than 0.2%. Expect gains on long comments and in programs that scan long text.

## Phase 3: Make `BitArray` the binary builder

**Segment policy is done in 0.24.** [bit_array.fl](../src/bit_array.fl) now computes widths and slices, converts the smaller float formats and encodes and decodes UTF-8, UTF-16 and UTF-32. A `BitArray` is an ordinary Flint type that holds bytes, a first bit and a length, so reads and slices are Flint too. C keeps storage and two appends, in 95 lines instead of 450. A program that reads and writes every 16-bit float, 2 million binary64 numbers, every codepoint and 442,368 malformed sequences printed the same checksums and took 8% longer.

**Slices, lists and codecs follow.** `bytes.slice`, `to_string` and `from_list` are ordinary Flint, as are `concat`, `to_string` and `starts_with` for bit arrays. `flint` no longer recognizes a slice followed by `to_string`: returning the `Result` in registers does the same for every caller. An append reuses an accumulator's view as well as its bytes, and reading bits borrows them. 20,000 random inputs gave the same results as the C. On 280 KB of text, decoding base64 takes 2–3 ms instead of 130–180 ms and base16 7–14 ms instead of 105–135 ms, mostly because neither builds a view per digit. Joining 300,000 one-byte arrays is slower, at 11–14 ms instead of 7–9 ms in `flint`.

**Optimize `<<out:bits, ...>>` first.** The accumulator is already a valid immutable result after every append. Returning it finishes the build. Keeping it creates a snapshot. No public `Builder`, `freeze`, mutable slice or new syntax is needed for sequential encoding.

### What to borrow from other builders

| Prior art | How it works | What fits Flint |
| --- | --- | --- |
| Tokio’s [`bytes` 1.12.1](https://docs.rs/bytes/1.12.1/bytes/struct.BytesMut.html) | `BytesMut` owns a unique writable region. `split_to` separates a prefix in constant time, `freeze` shares it immutably at no copy cost and `try_reclaim` can recover space without allocating. | Share completed data. Defer disjoint writable regions until a streaming reader needs to retain one frame while filling the next. |
| Zig [0.17.1](../.zigversion), `std/array_list.zig` and `std/Io/Writer.zig` | `ArrayList(u8)` separates length and capacity. `ensureUnusedCapacity` checks growth once before several writes. `Writer.fixed` uses supplied space; `Writer.Allocating` grows. `toOwnedSlice` can remap or allocate and copy. | Reserve once for known widths. Keep initialized length separate from capacity. Don't force an exact-size allocation at the end. |
| [Erlang binary construction](https://www.erlang.org/doc/system/binaryhandling.html) | A leading accumulator allows reuse. The compiler can select a cheaper append when older versions aren't needed and the append can't fail. | Recognize ordinary tail recursion and folds. Keep the general append path for snapshots and uncertain ownership. |
| [Gleam `BytesTree`](https://hexdocs.pm/gleam_stdlib/gleam/bytes_tree.html) | Joining fragments shares them. Each partial leaf gets padding. | Use [Flint’s existing tree](../src/bytes_tree.fl) for prepends, branching and length-prefixed frames. Its cached byte count lets us build the header last and flatten once. |

Rust’s [`BufMut.advance_mut`](https://docs.rs/bytes/1.12.1/bytes/buf/trait.BufMut.html#tymethod.advance_mut) requires the caller to prove the bytes are initialized. Zig’s `writableSliceGreedy` leaves advancement to the caller. Flint's `@borrow` and `@noescape` restrict escape. Neither proves exclusive access or initialization. Keep that responsibility inside the primitive that writes the data.

### Flint already reuses bytes, but pays for every field

[The append path](../src/bit_array.c) can take the first segment as its accumulator. It requests power-of-two capacity, copies shared data when necessary and clears unused bits in the final byte. Each nonempty integer push still goes through [buffer reuse](../src/runtime.c) and builds a fresh three-field view. Spare capacity survives in the allocation, but the next push doesn't know how much is available.

I measured a tail-recursive loop starting at `<<>>` and returning `out` after 16,384 iterations. Both rows produce 65,536 bytes. The final program checked the bit length. The counts below subtract an otherwise identical zero-iteration run.

| Append expression per iteration | `malloc` calls | `realloc` calls | Non-null reallocations that moved |
| --- | ---: | ---: | ---: |
| `<<out:bits, 65, 65, 65, 65>>` | 65,536 | 65,536 | 1 |
| `<<out:bits, 0x41414141:32>>` | 16,384 | 16,384 | 1 |

The Zig-based `flint` 0.22.0 compiler gave the same counts in development and release builds on Linux x86-64 with glibc 2.41. A preloaded counter intercepted `malloc` and `realloc` and compared old and returned addresses. This measures allocator traffic, not copied bytes or elapsed time. Packing fields cuts calls by three quarters but still makes one pair per iteration.

### Express the codec in Flint

Use the existing opaque `UtfCodepoint` to validate once. The encoder can then describe the UTF-8 prefix and payload bits directly. A field takes the low bits of its value. For example, `6:3` writes `110` and `2:2` writes `10`.

```flint
import flint/bit_array
import flint/list
import flint/result

@no_suspend
fn encode(out: BitArray, cp: bit_array.UtfCodepoint) -> BitArray {
  let value = bit_array.utf_codepoint_to_int(cp)
  case value {
    _ if value < 128 -> <<out:bits, value>>
    _ if value < 2048 -> <<out:bits, 6:3, (value / 64):5, 2:2, value:6>>
    _ if value < 65536 -> <<out:bits, 14:4, (value / 4096):4, 2:2, (value / 64):6, 2:2, value:6>>
    _ -> <<out:bits, 30:5, (value / 262144):3, 2:2, (value / 4096):6, 2:2, (value / 64):6, 2:2, value:6>>
  }
}

fn checked(out: BitArray, n: Int) -> Result(BitArray, Nil) {
  use cp <- result.try(bit_array.utf_codepoint(n))
  Ok(encode(out, cp))
}
```

The following checks passed in both native build modes. `list.try_fold` stops on invalid input. The shared prefix ends three bits into a byte, so a byte-only builder would need another packing step.

```flint
let prefix = <<5:3>>
let assert Ok(a) = list.try_fold([65, 233, 8364, 128512], prefix, checked)
let assert Ok(b) = checked(prefix, 0)
assert list.try_fold([65, 0xd800], prefix, checked) == Error(Nil)
assert a == <<5:3, "Aé€😀":utf8>>
assert b == <<5:3, 0>>
assert prefix == <<5:3>>
```

Keep `checked` at the raw integer boundary. The existing `push_codepoint` already receives a validated value. When moving the example into [bit_array.fl](../src/bit_array.fl), name the helper `encode_utf8` to distinguish it from the base16 and base64 encoder. Route UTF-8 codepoint segments to it in both compilers. Using `:utf8_codepoint` inside that implementation would call itself. Leave UTF-16 and UTF-32 on the existing path until their own ports pass. Count C removed only when the old branch has no remaining caller.

### Make the common append cheap in two steps

1. **Combine fields.** Start with adjacent fixed-width, big-endian integer fields totalling at most 32 bits. Mask each field before packing. Preserve evaluation order, evaluate each expression once and avoid checked arithmetic overflow. Use one existing integer push even for an unaligned destination. Leave dynamic widths, other byte orders and potentially reordered effects on the reference path. Compare both compilers against the interpreters. This step needs no new C entry point.
2. **Reuse the view as well as its storage.** Follow [the ownership rules](../DESIGN.md#verify-reuse-before-overwriting-storage). Require a consumed, exclusive view over exclusive, growable backing storage with no live observer. Track proven capacity privately across consecutive appends. Never infer spare room from length alone: a string-backed value of the same length may have an exact-size allocation. Check the new bit length before growth, initialize the new range and publish the updated length last. Preserve the source before any move when appending a value to itself. If proof fails, copy the visible bits and leave all older versions intact.

Keep this optimization local. A private accumulator can stay unboxed across a proven loop, but must become a normal `BitArray` before an unknown call, capture, return or branch that retains a snapshot. Compare this approach with reusing an exclusive view in the runtime before adding a new compiler representation. A last use of a slice alone says nothing about who else owns its bytes.

### Decide with a decoder and a branching workload

[Base16 and base64 decoding](../src/bit_array.fl) now append to `<<out:bits, ...>>` in the recursive call instead of reversing a list of chunks. Measure input-tail views and `Result` allocations separately from output growth. For the simple append loop, doubling the output should add at most a constant number of growth calls and no per-field view allocation.

Retain every 64th prefix in a second run and compare with `BytesTree`. Test self-append, overlapping slices, a retained matched tail, a shared string owner, all seven partial-byte offsets and growth just across a capacity boundary. Check old and new contents after each branch. For UTF-8, cover scalar-width boundaries, surrogates and out-of-range values. Use distinct field values to catch reversed order. A tree pads each leaf, so compare trees only for whole-byte fragments.

Keep binary I/O separate. [Bytes](../src/bytes.c) holds whole octets and `bytes.slice` copies; `BitArray` views share storage. If an I/O port needs a bridge, share a full, aligned backing allocation, copy a subview when necessary and reject partial final bytes. Never round up silently or validate arbitrary binary data by converting through `String`. Defer random writes, public capacity controls and mutable splits until a measured consumer needs them.

### Let a pattern advance through text without allocating a tail

The following probe summed 4,096 copies of `é` to 954,368. It made 16,394 `malloc` calls. Each additional scalar added four calls. [The current reader](../src/bit_array.c) constructs a codepoint, a tail view, a pair and a result. Sharing the input bytes saves copying, but the loop immediately takes those values apart.

```flint
fn count(input: BitArray, n: Int) -> Int {
  case input {
    <<cp:utf8_codepoint, rest:bits>> -> count(rest, n + bit_array.utf_codepoint_to_int(cp))
    _ -> n
  }
}
```

Extend the fixed-prefix reader's offset approach to variable-width matches. Carry one owner, a bit position and an end position through the loop. Pass the decoded scalar directly to its consumer. Advance only after the entire pattern and guard succeed. A failed guard must let the next arm retry at the original position. Materialize a tail if a caller saves it, including a capture in a returned closure. [Gustafsson and Sagonas](https://doi.org/10.1017/S0956796805005745) describe sharing tests across binary patterns. [Erlang’s match contexts](https://www.erlang.org/doc/system/binaryhandling.html) illustrate when a cursor can replace intermediate tails.

**Strings are done in 0.24.** [string.fl](../src/string.fl) and [unicode.fl](../src/unicode.fl) replace 338 lines of C and two generated headers. They gave the same answers on 20,766 inputs, and every codepoint kept its properties. [The measurements](../bench/strings.md) cover each operation. Only an unchecked copy remains native.

Use the same loop for grapheme traversal. Express the state in Flint with `case` arms for regional indicator parity, emoji joiners and Indic linkers. Keep that state in scalar loop arguments when it doesn't escape. `string.length` needs a count; `string.to_graphemes` needs the actual pieces. Share the boundary rules without making the former allocate the latter. Check [Unicode 17 UAX #29, §§3, 6.3 and 7](https://www.unicode.org/reports/tr29/tr29-47.html) and its grapheme break tests. Keep the generated grapheme and case tables static, with their version and licence. Test case expansion and contextual final sigma separately from segmentation.

### Compose trims without copying the middle twice

Until 0.24, Flint defined `trim` as `trim_end(trim_start(text))`. It now finds both ends before copying once. With one space on either side of 4,096 `z` bytes, the process requested 16,659 bytes from `malloc`, versus 12,529 for `trim_end` alone on the same input. The operations return different strings. The extra 4,130 bytes illustrate why counting allocations alone misses the cost of a long intermediate string.

Let consecutive non-escaping slices carry bounds into the original string. Scan from each end and copy the surviving range once. Return the input unchanged when neither end moves. If a caller saves the first trim, preserve it. Don't retain a large buffer indefinitely for a tiny returned string. Compare requested bytes as well as calls for unchanged, all-space, CRLF, non-breaking space and a four-byte final scalar. Keep the backward scan fast on a long line with a short suffix.

## Phase 4: Share platform policy without leaking handles

**Shared listing policy is done in 0.24.** [fs.fl](../src/fs.fl) sorts the names that one native `scan` returns in any order. Both adapters lost their sort and growing array. Listing a directory with about 2,000 matching files out of 4,096 takes about 1 ms longer than with the C sort in either compiler. `merge` still retains both fields of both lists before it knows which list it will take apart.

Start with `fs.entries_with_suffix`. Both platforms enumerate, classify, filter and sort. Keep directory handles and native filename decoding local to the OS adapter. Filter unrelated names **before** decoding them, or an invalid filename that Flint currently skips could fail the whole operation. Rewriting this as `fs.entries(path) |> result.map(...)` with a later filter would change which calls fail. Keep `@native_only` on enumeration. Close the directory before handing owned names to ordinary Flint code.

The proposed shared ordering step is `list.sort(names, by: string.compare)`. The probe split alternating `b/` and `a.fl` names on spaces, sorted them and joined them with spaces. At 4,096 names, adding the sort cost 48,127 extra `malloc` calls. That measures a list workload, not the difference between the two OS adapters and Flint. Compare against the complete native operation on a real source tree before removing either native sort.

[Flint's stable mergesort](../src/list.fl) already passes the untouched suffix to the next recursive call. Its merge builds a reversed prefix and [restores](../src/runtime.c) exclusive cells in place. Profile the remaining allocations by call site. Try passing the two results of `sort_prefix` directly to their match and reusing a consumed list cell for `[x, ..acc]` when its layout and ownership permit. Preserve a shared suffix even if an individual child has a reference count of one. Avoid a separate public in-place sort.

Compare exclusive input with an input retained for a second traversal. Check that repeated equal keys keep their original order, the comparator sees the same call sequence and the retained input never changes. [Cohen and Sakaguchi](https://arxiv.org/abs/2403.08173) provide the stability argument behind this family of mergesorts. Test directories such as `a/` alongside `a.fl`: adding the slash after sorting would put them in the wrong order. Measure the [compiler’s source walk](../compiler/src/source.fl) as well as isolated sorting.

Test a directory containing matching files, unrelated malformed names where the OS permits them, directories without the suffix and a failing enumeration. Verify deterministic order and handle closure on every exit. Keep subprocess creation, pipe draining, Windows quoting and atomic file replacement native until each has an equally specific portability test.

### Equality and hashing walk values in Flint

[structure.fl](../src/structure.fl) compares and hashes tuples, records, lists, dictionaries and sets. C keeps the comparison of values without fields, which `dict.get` also uses for its keys. Each step is a self tail call, because neither compiler guarantees a tail call between functions. Pending work is a list of values, following [Reynolds](https://doi.org/10.1145/800194.805852), so depth costs heap instead of stack.

Both versions gave the same answers on 490,000 pairs of generated values and the same dictionary order. These are the best of six release runs in nanoseconds on Linux x86-64:

| Operation | C, `flint` | Flint, `flint` | Flint, `front` |
| --- | ---: | ---: | ---: |
| Compare trees of 4,095 nodes | 250,303 | 340,797 | 351,693 |
| Compare 1,000 records | 108,224 | 90,307 | 130,800 |
| Compare 10,000 integers in a list | 184,270 | 92,997 | 180,828 |
| Compare a tuple | 51 | 47 | 58 |
| Compare dictionaries of 5,000 tuple keys | 251,305 | 352,805 | 422,486 |
| Look up 5,000 tuple keys | 689,124 | 851,423 | 937,888 |

A lookup with a compound key builds an entry for the key it finds, which the C version read in place. String and number keys still take the C path and don't change.

**The dictionary itself is Flint too.** [dict.fl](../src/dict.fl) is a trie whose branches hold an `Array` of 16 children. For 200,000 keys on the same machine, in milliseconds from single runs:

| Operation | C, `flint` | Flint, `flint` | C, `front` | Flint, `front` |
| --- | ---: | ---: | ---: | ---: |
| Insert integers | 196 | 60 | 198 | 75 |
| Insert strings | 274 | 107 | 275 | 124 |
| 3 million integer lookups | 289 | 345 | 407 | 376 |
| 3 million string lookups | 114 | 69 | 207 | 95 |
| Fold | 12 | 16 | 23 | 18 |
| Delete | 203 | 83 | 219 | 89 |

Memory for both dictionaries grows from 41 to 76 MB.

### Keep the application’s `use` blocks at the foreign boundary

Keep [the directory application's](../examples/directory/src/main.fl) `use db <- sqlite.with_connection(path)` and `use stmt <- sqlite.with_statement(db, sql)` unchanged. The [Zig](../src/foreign.zig) and [self-hosted](../compiler/src/cimport.fl) importers allow a subset of scalar calls. The [SQLite wrapper](../examples/directory/src/sqlite.fl) consequently sends input one byte at a time. This is a real missing capability. An optimizer cannot infer that a foreign function won't retain a pointer from a C prototype.

Follow [Yallop, Sheets and Madhavapeddy](https://doi.org/10.1016/j.scico.2017.04.002) in separating a binding description from the mechanism that calls it. Describe the input lifetime, length convention and output owner once. Generate a direct call or an adapter from that description. Lend `String` or `Bytes` for a synchronous non-retaining call, reject embedded NUL where required and copy retained data unless the binding supplies an ownership protocol. Keep temporary output slots private. For [SQLite column text](https://www.sqlite.org/c3ref/column_blob.html), obtain UTF-8 text, then its byte count, and copy before conversion, stepping, reset or finalization can invalidate it.

Hold the query and row count fixed while varying text length. The number of foreign calls should stay constant. Keep a result through the next step and statement finalization. Test NULL, empty text, invalid UTF-8, bind failure and cleanup failure. Preserve the first error and run cleanup exactly once. Verify that a closure still cannot return a scoped handle or send it to a worker.

Use [tiles](../examples/tiles/c/tiles.c) to evaluate floating-point arguments and structs passed by value. Generated adapters are acceptable where the target ABI requires them. Neither example counts towards the runtime reduction. Don't require a public unsafe memory API, general callbacks or variadic calls to ship the standard library ports.

## Decide whether to keep each port

Run the same public Flint program before and after each change. A C microbenchmark that calls a removed symbol can't compare both implementations. Keep the old revision as the reference rather than shipping two selectable paths.

For each optimization, compare three forms: the direct expression, the same expression behind a small helper and a control that keeps the intermediate value alive. The first two should have the same allocation growth. The third must preserve the saved value. Include an application outside `flint/` so a compiler shortcut keyed to a standard library function name alone cannot satisfy the check. Report build time and code size if specialization duplicates code.

- Check behaviour with `zig build test`, the self-hosted bootstrap and [standard library fixtures](../tests/stdlib.py). Exercise development and release builds, both Core interpreters where supported, `zig build test-arm64` and the [Windows workflow](../.github/workflows/windows.yml). Test the packaged runtime and source fallback.
- Alternate old and new release binaries on the same machine and input. Report paired medians, variation, allocations, peak memory and executable size. Include short and long inputs. Use [compiler workloads](../bench/frontend.md), [integer conversions](../bench/conversions.md) and [strings](../bench/strings.md) to choose realistic cases.
- Reject changed results, new traps, leaks, unbounded stack growth or per-byte allocation in a scan. If a representative workload repeatedly slows beyond measurement noise, keep the native implementation until the cost is understood and explicitly accepted. Report any trade-off alongside the C removed.

**First decision: make `case bytes.get` as cheap to allocate as `bytes.get_or`, then port paths.** Flint 0.24 does the first half by [writing `bytes.get` in Flint](../bench/bootstrap.md#bytesget-is-ordinary-flint), with no special case in either compiler. That gives ordinary application loops the same benefit as the standard library. Leave allocation, reference counting, scheduling and callback admission in C. Revisit those only with a separate design for code that must run before the managed runtime exists or while it is tearing itself down.
