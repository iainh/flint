# Transfer owned fields from discarded records

**Proposal, implemented in 0.24, including grouped transfer.** When a match needs an owned field and discards its parent, read adjacent scalar siblings first. Then let the existing `fl_take_field` consume the parent at its original release point. Developers shouldn't have to reorder record fields to make a match cheap.

This complements [field borrowing](field-projection-borrowing.md). A comparison can finish while the cursor lives. The scanner needs its source bytes after the cursor dies. It needs ownership, but the cursor may already hold the exact reference it needs.

## The lexer exposes a field-order dependency

In [lexer.next](../compiler/src/lexer.fl#L112-L120), the match `Cursor(_, s, i, l, c)` extracts the managed source `s` before three integers. [Zig's backend](../src/llvm_backend.zig#L860-L870) recognizes an owned projection immediately followed by a drop of its base. The three scalar loads break that adjacency. Both paths below start after the constructor test succeeds.

| Current lowering | Proposed lowering |
| --- | --- |
| Read and retain `s` with `fl_field` | Load `i`, `l` and `c` from the live cursor |
| Load `i`, `l` and `c` | Take `s` with `fl_take_field`, consuming the cursor |
| Drop the cursor | No separate drop |
| Pass owned `s` to the scanner | Pass owned `s` to the scanner |

Only the order of loads from a fully evaluated immutable box changes. Never reorder constructor arguments, guards or source expressions. [The self-hosted emitter](../compiler/src/llvm.fl#L525-L577) already selects a single direct managed binding among scalar siblings in eligible owned patterns. Its `transfer` rejects nested tags and aliases. Test parity before widening that rule. A nested token test in the first arm of `lexer.next` makes it a different case from the flat second arm.

## Last use and exclusivity answer different questions

The compiler proves it can give up **one parent reference** here. Only [the runtime](../src/runtime.c#L255-L272) knows whether that reference is the last one in the program.

| Parent state | What happens to the selected slot |
| --- | --- |
| Exclusive | Clear just its ownership bit. The child keeps its reference. Release the remaining fields and free the parent. |
| Shared | Retain the child before dropping this parent reference. Leave the other owners' fields and mask intact. |
| Borrowed or needed later | Don't call `fl_take_field`. Borrow for a read or use `fl_field` for an independent owner. |

Two slots can own the same pointer. Moving one transfers one reference. The other slot must still release its own. Conversely, a child with a count of one can sit inside a shared parent. Checking the child would authorize an invalid move. Even after a successful transfer the child can have aliases, so updates still need their own exclusivity check.

[Ullrich and de Moura, §§5–6](https://arxiv.org/pdf/1908.05647) distinguish borrowing from consuming uses and count shared versus exclusive cases at runtime. [Perceus](https://doi.org/10.1145/3453483.3454032) uses explicit reference operations and specialization to expose reuse. Flint can apply the narrower idea here without reserving a dead allocation for a future constructor. The parent is freed on the exclusive path.

## Measure borrowing and transfer separately

I built four release versions of the self-hosted compiler from the same sources with the Zig backend on Linux x86-64. The borrowing change recognizes string equality in `observations`. The transfer change looks past contiguous scalar fields of the same base before matching its drop. Neither changes the runtime. Counts below come from `front serial` over the compiler project, using the [instrumented runtime and linker wrappers](borrow-inference.md#one-reader-explains-most-of-the-measured-saving).

| Zig lowering | Successful increments | Atomic decrements | Pairs avoided |
| --- | ---: | ---: | ---: |
| Original | 4,782,671 | 4,782,671 | 0 |
| Equality borrowing only | 4,574,691 | 4,574,691 | 207,980 |
| Scalar siblings before transfer only | 4,607,020 | 4,607,020 | 175,651 |
| Both | 4,399,040 | 4,399,040 | 383,631 |

**The combined build removed 8.02% of pairs on this input.** All four printed `ok=61`. With uninstrumented runtimes their `front tokens` and `front tree` dumps matched byte for byte. Disassembly of `fl_lexer_next` showed the borrowed comparison, scalar loads and `fl_take_field` before `fl_lexer_start`. This experiment measured reference counting, not elapsed time, and didn't change `front`'s own code generator.

### A successful transfer can still require a retain

Group managed slots by the parent's reference count immediately before each wrapped operation. Exclude immortal children from the following table because retaining them doesn't increment a count. Compare the original build with transfer alone.

| Operation on a counted child | Original | Transfer only |
| --- | ---: | ---: |
| `fl_field`, exclusive parent | 1,510,191 | 1,334,540 |
| `fl_field`, shared parent | 286,965 | 100,303 |
| `fl_take_field`, exclusive parent | 493,887 | 669,538 |
| `fl_take_field`, shared parent | 463,475 | 650,137 |

Of 362,313 additional takes of counted children, 175,651 moved a reference and 186,662 still needed a retain. In `lexer.next` alone, the source field went from 359,494 increments to 183,979. Counting calls to `fl_field` alone would overstate the improvement. Keep the shared case in timing comparisons because the runtime still checks exclusivity.

## Implementation and release checks

1. Start from a verified, owned, managed projection of an owned box. Exclude borrowed outputs, borrowed bases, borrowed function entries and special representations such as raw line results. Scan within the block past only unmanaged projections of the same base. Require its exact drop next. Otherwise use the original lowering.
2. Emit each scalar load once, then the existing take at the drop. Preserve the original result identities. Skip the consumed drop. Stop at another managed projection, a guard, a call, a control-flow edge or any other instruction. Don't move a transfer ahead of a failing test or a live borrow.
3. Run both field orders in both compilers with distinct scalar values. Exercise an exclusive record, a retained snapshot read after extraction, two aliased slots, ignored managed siblings, nested patterns, failed guards and a child returned to a caller. Extend [the runtime alias and slot 63 cases](../tests/runtime.c#L27-L36) only if the runtime contract changes. Check final releases under a memory checker and preserve cleanup on cancellation.
4. Compare the four configurations above on the 0.24 compilers. Report exclusive moves, shared fallbacks, cleanup, uninstrumented runtime, compile time and peak memory. Confirm identical bootstrap output across stages of each configuration. Don't add these counts to measurements from a different compiler revision or workload.

## Transfer several fields with one parent release

**Prototype grouped transfer after single-field transfer.** On the compiler's own sources, this removed another 308,984 retain/release pairs and reduced median serial parsing time from 171.84 to 164.44 ms. An all-shared control got slower. Keep the existing lowering available until we know how the shared path behaves on application workloads.

Consider [the parser's `named` function](../compiler/src/expr.fl#L622-L630):

```flint
use parsed <- result.try(head(ts))
case parsed {
  syntax.Parsed(name, rest) -> {
    case syntax.text(rest) {
```

Both `name` and `rest` must survive the `Parsed` box. In the generated continuation, `flint owned` shows two consecutive projections followed by the parent's drop. Single-field lowering retains `name` and takes `rest`. When the box is exclusive, destroying it immediately releases the reference to `name` that could have moved instead. Calling `fl_take_field` twice would consume the same parent twice.

### Keep ownership decisions in the compiler

The scratch Zig backend loaded all the selected words while the box was live. At the original drop it emitted one internal call, `fl_take_fields(parent, slots)`, where `slots` is a 64-bit mask of the managed fields that need owners. The call returns nothing. The already loaded values become owned at that point. There is no result tuple, temporary array or user-visible builder.

1. Match a contiguous run of direct projections from one owned box followed by its drop in the same block. Require at least two distinct managed slots. Allow intervening scalar fields but leave them out of the mask. Exclude borrowed inputs and results, special representations, duplicate slots, nested loads and intervening calls or guards. Fall back to the original lowering if the proof fails.
2. Verify the selection against the constructor layout before loading. Each selected field needs exactly one owner. Don't let a loaded word escape between the loads and the call. A runtime mask check alone comes too late to validate a load.
3. In the runtime, check the parent's count once to choose the path, using the acquire load from [single-field transfer](../src/runtime.c#L255-L272). For an exclusive parent, clear the selected bits. For a shared parent, retain every selected slot while this reference still protects the parent. Leave the shared mask unchanged. In both cases call [ordinary `fl_drop`](../src/runtime.c#L163-L204) once. It handles unselected children and a concurrent release by another owner.

Count slots, not pointer identities. If slots 0 and 63 contain the same pointer, both outputs need a reference. If the program projects slot 0 twice, one bit can't supply two owners. Keep the ordinary copies. Never infer that a transferred child is itself exclusive.

[Koka's `specializeDrop`](https://github.com/koka-lang/koka/blob/a9a8d4bb9a29b063d3c8276c56ea377957d82e9f/src/Backend/C/Parc.hs#L356-L409) builds different cleanup paths for unique and shared constructors. It needs known children to optimize the unique path. Flint already has a managed-slot mask and an iterative destructor, so a single selection mask can leave unselected cleanup to that destructor. Before adding a C entry point, compare this design with generalizing the existing take implementation. Keep layout and atomic operations in one place.

### Most opportunities came from exclusive boxes

I added grouped transfer to the scratch build with **both** earlier optimizations. I counted one group per dynamic call, including slots containing immortal values. The savings column excludes immortal children and the last managed field, which single-field transfer could already move. These runs selected slots in increasing order. For arbitrary field orders, compare with the last managed projection in program order, not the highest set bit.

| Selected managed fields | Exclusive groups | Shared groups | Additional pairs avoided |
| ---: | ---: | ---: | ---: |
| 2 | 209,235 | 92,545 | 164,728 |
| 3 | 83,950 | 2,044 | 57,387 |
| 4 | 6,844 | 464 | 13,390 |
| 5 | 23,985 | 0 | 69,485 |
| 6 | 976 | 0 | 3,994 |
| Total | 324,990 | 95,053 | 308,984 |

The independent whole-process counters fell from 4,399,040 to 4,090,056 increments and the same number of atomic decrements, a **7.02% reduction** beyond the earlier work. The reduction from the original 4,782,671 pairs was 14.48%. Two-field groups explain 53% of the additional savings. A pair-only operation would miss nearly half.

Grouping return addresses by the enclosing symbol attributed 168,623 avoided pairs to [generated closure dispatchers](../src/specialize.zig#L2297-L2314) and 45,519 to `fl_expr_0lambda0_named`. These are machine-code sites after optimization. Don't assume the self-hosted backend will see the same distribution. Its [closure unpacker](../compiler/src/llvm.fl#L964-L984) distinguishes a borrowed environment from an owned one. Never consume the borrowed environment. Test that distinction separately from [ordinary pattern bindings](../compiler/src/llvm.fl#L498-L577).

### The shared path needs a separate benchmark

I compared release builds without counters in the same compiler project on Linux x86-64, glibc 2.41, Intel Xeon 2.60 GHz, pinned to one logical CPU. After four warm-up pairs, I alternated which executable ran first for 30 pairs. Wall time includes process startup through exit. Both printed `ok=61`. The `tokens` and `tree` dumps matched byte for byte.

| `front serial` | Borrowing and single transfer | Plus grouped transfer |
| --- | ---: | ---: |
| Median wall time | 171.84 ms | 164.44 ms |
| p95 wall time, nearest rank | 176.17 ms | 169.42 ms |
| Executable text, GNU `size` | 2,266,552 bytes | 2,226,280 bytes |

Grouped transfer won all 30 pairs. The median within-pair reduction was 4.10%. This measures one compiler workload on one machine, not a general speedup.

For a counterexample, a Clang `-O3` C loop held a snapshot of a two-string record. Each iteration copied the parent reference, extracted both fields, checked their lengths in a weighted sum and dropped both owners. The baseline used `fl_field` then `fl_take_field`. The alternative loaded both words and passed mask 3. Across 20 timed batches per variant of 500,000 iterations after warm-up, median CPU time rose from 21.84 to 23.90 ms. Every extraction still needed both retains. The experiment doesn't isolate which instruction caused the regression.

### What remains before adoption

- The scratch runtime passed eight AddressSanitizer and UndefinedBehaviorSanitizer cases with leak detection. They varied shared versus exclusive parents, aliased versus distinct outputs and whether another managed sibling escaped. They included slot 63, an immortal child and an unselected alias. Add compiler-level cases for reordered fields, repeated slots, guard failure and borrowed closures. Stress concurrent final releases separately.
- Compare the mask helper against a compiler-generated shared path that retains the already loaded children. Measure snapshot-heavy and mostly exclusive applications, build time, code size and peak memory. Keep single-field lowering as the control. Don't decide from reference counts alone.
- Check both native compilers, cold and cached links against the matching runtime, and bootstrap parity. Only the scratch Zig backend emitted the new operation. No production runtime symbol or ownership convention has changed.
