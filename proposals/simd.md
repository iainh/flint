# Automatic SIMD for ordinary Flint loops

**Proposal.** Teach both Flint compilers to recognize safe loops in ordinary tail-recursive code and emit scalar LLVM IR that LLVM can vectorize in release builds. Flint proves which checks cannot fail. LLVM decides whether to process several elements per instruction (single instruction, multiple data, or SIMD) and chooses the width for the target CPU.

Start with counting bytes. This is the complete algorithm a programmer writes today:

```flint
import flint/bytes

pub fn count_a(b: bytes.Bytes) -> Int {
  count(b, 0, bytes.length(b), 0)
}

fn count(b: bytes.Bytes, i: Int, n: Int, total: Int) -> Int {
  case i < n {
    False -> total
    True -> {
      let hit = case bytes.get_or(b, i, -1) == 65 { True -> 1 False -> 0 }
      count(b, i + 1, n, total + hit)
    }
  }
}
```

`count_a(bytes.from_string("ABBA"))` returns two. A programmer should get the same answer, fallback values and overflow diagnostics on every backend. No vector types, new library functions, annotations or unsafe promises are required.

| Phase | Compiler change | Release check |
| --- | --- | --- |
| 1. Count bytes | Prove bounds and accumulator safety for a read-only scan. | Both compilers expose a vectorizable loop. Confirm vector code on a pinned reference target and measure it against the same optimized scalar loop. |
| 2. Count integers | Apply the same proof to contiguous `Array(Int)` reads. | Preserve `array.get` failures and shared snapshots. Demonstrate a gain on an application workload. |
| 3. Find the first match | Recognize pure scans with an early return where profiles justify them. | Return the first matching offset and preserve lexer diagnostics. Measure complete parsing as well as the scan. |

## Two checks kept LLVM from vectorizing the byte count

With Flint 0.23.1's Zig compiler on x86-64 Linux, the release build already turned the recursion into a loop and inlined `bytes.get_or`. The optimized loop still selected a fallback for an invalid index and called `llvm.sadd.with.overflow.i64` for `total + hit`. The index increment already had a no-overflow proof.

To isolate the two checks, the test called `count(b, 0, bytes.length(b), 0)` directly on a buffer read from standard input. The unmodified program returned 1,024 for `ABCD` repeated 1,024 times. Recompiling copies of the emitted IR with Clang 19.1.7 at `-O2 -fPIC` gave these results:

| Per-iteration bounds check | Checked addition to `total` | LLVM loop vectorizer |
| --- | --- | --- |
| Kept | Kept | Scalar |
| Removed | Kept | Scalar |
| Kept | Removed | Scalar, unrolled |
| Removed | Removed | Vectorized, width 2, interleave count 2 |

These were **manual IR experiments**. They establish that LLVM can widen this loop once both obstacles disappear. They do not establish a speedup, a preferred vector width or a general hit rate. The [arithmetic, list and stream benchmarks](../bench/programs) produced no successful loop-vectorizer remarks in the same survey. That says nothing about SIMD inside the separately compiled runtime.

To repeat the comparison, capture the `.ll` input to Clang during `flint build --release` before Flint deletes it. In separate copies, take the in-bounds edge unconditionally, replace the checked accumulator addition and its trap edge with `add nsw`, then combine both edits. Compile each copy with `clang -O2 -fPIC -S -emit-llvm -Rpass=loop-vectorize -Rpass-missed=loop-vectorize -Rpass-analysis=loop-vectorize input.ll -o optimized.ll`. Check the widened loads and reduction in `optimized.ll`. Use these edits only to diagnose missed optimizations. Production code needs the proof below.

## A single entry guard can justify every iteration

The helper accepts arbitrary integers. Its signature alone says nothing about the relationship between `n` and `b`, or how close `total` is to overflowing. One safe caller cannot justify removing checks for every caller.

For the first version, enter the fast loop only when `0 <= i <= n <= bytes.length(b)` and `0 <= total <= i`. Prove those conditions statically where possible. Otherwise test them once on entry, using comparisons that cannot overflow. Read the length without consuming the buffer. On failure, run the original checked body with the original arguments. Never clamp the range or raise a speculative error.

| Fact on entry to an iteration | What it proves |
| --- | --- |
| `0 <= i < n <= bytes.length(b)` | The byte exists. `get_or` cannot select its fallback. |
| `i < n` and `n` fits in `Int` | `i + 1` fits and is at most `n`. |
| `0 <= total <= i` and `hit` is zero or one | `0 <= total + hit <= i + 1`. The addition fits and the next iteration inherits the same bound. |
| The same immutable buffer and limit reach the recursive call | The length proof remains valid until exit. |

This proof covers every intermediate count. It also permits combining disjoint partial counts because their sum never exceeds the number of bytes processed plus the initial count. The guard is deliberately conservative. A nonzero initial total at index zero may be safe, but the checked path already handles it.

Two counterexamples belong in the regression suite. With `b` containing just `A`, `count(b, -1, 2, 0)` must perform two fallback reads and return one. With the same buffer and `total` initially at the maximum `Int`, scanning `A` must trap at the addition. Scanning `B` must return the maximum unchanged. A failed guard cannot predict which outcome applies.

## Where the proof belongs in Flint

Flint already [guards countdowns](../bench/ranges.md). The [Zig countdown recognizer](../src/countdown.zig) excludes managed values, and [local interval analysis](../src/ranges.zig) visits an acyclic control-flow graph. Independent intervals for `total` and `i` lose the relationship `total <= i`. Add a narrow read-only scan rule alongside countdowns. Keep the existing restrictions on other managed values.

1. **Recognize the recurrence.** In verified Owned IR on the Zig side and the corresponding function body in [self-hosted range analysis](../compiler/src/ranges.fl), match a direct self-tail call, an unchanged buffer and limit, a unit increment, a zero-or-one contribution and a single normal exit returning the accumulator. Match resolved operations and data flow, never function names, local spellings or the literal `65`. Reject unknown calls, observable fallback expressions, other possible traps, suspension and cancellation polls.
2. **Check ownership.** Borrow the buffer for the entire scan. Keep its owner alive through the last load and preserve the original drops on each exit. Read-only aliases are fine. Immutability alone does not justify LLVM `noalias`. Reject a candidate if the compiler cannot account for ownership operations in the loop.
3. **Emit two paths only when needed.** In the [Zig](../src/llvm_backend.zig) and [self-hosted](../compiler/src/llvm.fl) LLVM emitters, put the guard outside the loop. Route each back edge directly to its own loop header. The fast body loads an unsigned byte, compares it, widens the Boolean to `Int` and adds it to the count. Keep the checked body and its source locations intact. When the guard is statically true, omit the duplicate path for that entry.
4. **Let LLVM choose the instructions.** Supply a contiguous load with only the alignment Flint guarantees. Let LLVM choose a scalar loop, vector width, interleaving and how to handle the tail. Never read beyond the logical buffer or assume padding. Keep the target baseline and calling convention unchanged. Do not force vectorization or use host-specific CPU flags for distributed binaries.

Keep this optimization in release lowering. The interpreters and direct native backend provide independent checks on behaviour. Follow the self-hosted emitter's existing separation between release versioning and cached per-function development IR. Bound the analysis to the current function in phase one so edits to callers cannot invalidate hidden assumptions.

## Which loops should follow?

**Read-only integer arrays.** Recognize a count over `array.get` where a successful read contributes zero or one. Eliminate the `Result` branch only when the same array's length proves success and the `Result` itself never escapes. Otherwise keep the original `Error` arm. Use the read-only [array data view](../src/rt.h) and compare all 64 bits. In an array containing `0, 4294967296, 0, -1`, counting zero must return two. A low-half comparison returns three.

**Early exits.** A search must return the earliest match in memory order. If LLVM misses a frequent pure scan, compare an internal runtime substitution with the best scalar lowering. For example, [comment scanning](../src/bytes.c) already uses an SSE2 mask on x86 and a NEON “any match” test followed by scalar search on AArch64. Reuse that implementation only when the stopping predicate, invalid starts and EOF behaviour agree exactly. Report this as a runtime substitution, separately from LLVM vectorization.

The [quoted-string lexer](../compiler/src/lexer.fl) illustrates the limit. A scan can skip ordinary ASCII up to a quote, backslash, LF or high byte. The lexer must still process that byte and update the column correctly. A backslash at byte 15 can escape a quote at byte 16. Do not classify the next block independently or move a UTF-8 error ahead of an earlier escape. Profile the ordinary runs before extracting a pure scan from this state machine.

**Keep ordered work ordered.** Checked addition of arbitrary integers can overflow before later terms cancel. Regrouping `1e16`, `-1e16` and `1.0` changes a binary64 sum from `1.0` to `0.0`. Never enable fast math to raise coverage. Leave writes, managed elements, linked lists and opaque callbacks outside the initial rules. `@no_suspend` alone proves neither purity nor independence.

## Measure coverage separately from speed

Fix a corpus before tuning the recognizer. Include the example above, equivalent spellings with different predicates, integer array reads, first-match searches and negative controls with effects or dependencies. Add actual hot loops from [front-end workloads](../bench/frontend.md) and a read workload alongside [array edits](../bench/arrays.py). Keep synthetic and application results separate.

| Question | What to report per target |
| --- | --- |
| Does Flint recognize suitable loops? | Independently classify eligible source loops. Report how many Flint proved safe out of that set, including missed cases. |
| Does LLVM widen them? | Count confirmed vectorized source loops out of proven loops. Count each source loop once, excluding scalar tails and duplicate versions. Report runtime substitutions separately. |
| Does the vector path run? | Sample or instrument guard outcomes and vector-body iterations separately from timing. Report the share of baseline CPU time spent in loops that actually used SIMD, plus the share of elements handled by vector bodies. |
| Does it help users? | Compare end-to-end time, short-input latency, long-input throughput, release build time and executable size. |

Start with [LLVM optimization remarks](https://llvm.org/docs/Vectorizers.html#diagnostics) and a benchmark record keyed by source function and loop location. Distinguish “proof failed”, “proved safe”, “LLVM declined”, “vectorized” and “runtime substitution”. If a backend supplies no remarks, record “unknown” until inspecting the output. A future `--explain-vectorization` report should show the source location, failed proof or actual backend decision. A successful Flint proof alone cannot promise SIMD.

Compare today's release build, the proposed lowering with LLVM loop and SLP vectorization disabled for the test kernel, and the same lowering with normal optimization. The first comparison isolates the benefit of removing checks. The second isolates the additional benefit of SIMD. Interleave runs, consume results and publish raw samples, medians, spread, CPU, toolchain and flags on x86-64 and AArch64.

Run differential tests against checked execution for empty inputs, all alignments, lengths just below and above vector boundaries, high bytes, extreme signed arguments and retained aliases. Use a protected page after the last readable byte to detect overreads. Check both results and the first trap location. For searches, compare token spellings and diagnostics across split escapes and malformed UTF-8.

Ship a rule only with matching semantics and a repeatable workload gain beyond measurement noise, without a reproducible regression on common short inputs. If the proof alone wins, record a scalar improvement. Do not introduce a public SIMD API to meet a hit-rate target.

## Research and language precedents

| Source | Decision for Flint |
| --- | --- |
| Thomas Würthinger, Christian Wimmer and Hanspeter Mössenböck, [“Array bounds check elimination for the Java HotSpot client compiler”](https://doi.org/10.1145/1294325.1294343), PPPJ 2007. | HotSpot moves checks out of loops and can resume interpreted execution on failure. Flint can preserve error order ahead of time by branching to the original compiled loop. |
| Konrad Trifunović et al., [“Polyhedral-Model Guided Loop-Nest Auto-Vectorization”](https://inria.hal.science/hal-00645325/document), PACT 2009. | Loop transformations affect the profitability of vectorization. Expose a simple traversal before target costing. The first scan needs no general loop-nest optimizer. |
| [Julia's performance guidance](https://docs.julialang.org/en/v1/manual/performance-tips/#Performance-Annotations) and [GCC's vectorization examples](https://gcc.gnu.org/projects/tree-ssa/vectorization.html). | Julia can vectorize ordinary loops and also accepts programmer assertions. Keep the automatic path. Use GCC's examples of recognized and missed loops as a model for coverage tests. |
| [Zig vectors](https://ziglang.org/documentation/master/#Vectors) and [Rust's experimental portable SIMD](https://doc.rust-lang.org/stable/std/simd/). | Both separate logical operations from hardware instruction choice. Flint can retain that portability without exposing lane counts or changing its value representation. |
| Geoff Langdale and Daniel Lemire, [“Parsing gigabytes of JSON per second”](https://doi.org/10.1007/s00778-019-00578-5), *The VLDB Journal* 28 (2019), table 12. | Measure individual optimizations separately. A faster parser alone cannot identify which transformation helped. |
| Daniel Lemire, [“Scanning HTML at Tens of Gigabytes Per Second on ARM Processors”](https://doi.org/10.1002/spe.3420), *Software: Practice and Experience* (2025), and Alexandru Bolfa, [*Beyond Traditional Lexing*](https://repository.tudelft.nl/file/File_0dd21f86-ee80-49e2-b4d1-bdb56f84f265), TU Delft bachelor's thesis (2024). | Distinguish first-match scans from building a whole index. Measure token classes separately before changing the lexer. |
| John Keiser and Daniel Lemire, [“Validating UTF-8 in less than one instruction per byte”](https://doi.org/10.1002/spe.2920), *Software: Practice and Experience* 51 (2021). | Validation depends on neighbouring bytes across blocks. Keep [Flint's existing validator](../src/runtime.c) as the baseline rather than treating validation as independent byte comparisons. |
