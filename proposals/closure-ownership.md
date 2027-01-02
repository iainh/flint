# Transfer or borrow closure captures

**Proposal, implemented in 0.24.** [Eliminate known closures](closure-elimination.md) first. For closures that remain, transfer captures when an invocation consumes the last owner. When the caller keeps the closure alive, borrow captures that the callback only reads. Transfer alone removed 305,817 retain/release pairs during serial parsing, but saved no additional pairs after eliminating standalone `result.try` closures on that workload.

A closure packages code with the values it captures. The compiler must answer two questions separately: who owns the package during this call, and which captured values need their own owners? A callback can return one capture and only inspect another. Neither how often the callback runs nor `@noescape` answers both questions.

In 0.24 neither compiler retains a captured buffer in the repeated reads below, for either spelling. Zig needed no new work: its dispatchers count as [readers](../src/borrow.zig), so they lend the captures on. In the [self-hosted compiler](../compiler/src/llvm.fl), a closure's entry takes the captures with the last reference and retains them for a caller that keeps the closure. Release builds also move each remaining lambda's body into a function of its own. If that function only reads a capture, the entry lends it. [The bootstrap notes](../bench/bootstrap.md#closures-lend-or-give-their-captures) have the measurements. The rest of this proposal describes the compilers before that change.

## Both compilers already borrow closures

The [Zig compiler](../src/specialize.zig#L2297-L2314) represents closures of one signature as variants. A generated dispatcher matches the variant and passes captures to a [lifted function](../src/specialize.zig#L2385-L2413). [LLVM emission](../src/llvm_backend.zig#L147-L172) can replace an adjacent copy and dispatch with a borrowed entry when the environment can't escape. The lifted function can still consume its arguments. In the [grouped transfer experiment](field-transfer.md#most-opportunities-came-from-exclusive-boxes), 168,623 avoided pairs occurred in dispatcher symbols. Those savings already count towards that experiment.

The [self-hosted compiler](../compiler/src/llvm.fl#L617-L641) stores a code pointer in slot 0, then the captures. Capture-free lambdas use immortal boxes. [Liveness](../compiler/src/live.fl#L175-L220) can borrow the callee when it remains live after the call. [The caller tags the low bit](../compiler/src/llvm.fl#L963-L984) of the environment argument. The callee clears it before reading fields. Today `unpack` retains every managed capture before it checks that bit to decide whether to drop the environment.

| Entry | What protects the captures? | What the body may receive |
| --- | --- | --- |
| Owned, exclusive | The invocation owns the last environment reference. | Move one owner per managed slot, then release the empty environment. |
| Owned, shared | Another owner still needs the environment. | Retain the required captures before releasing this reference. Never clear shared slots. |
| Borrowed | The caller keeps the environment alive. | Borrow proven reads. Retain anything the body consumes, stores or returns. Never release the caller's environment. |

**Check the borrow tag before exclusivity.** A borrowed environment may have a count of one precisely because the caller didn't make a copy. Taking its fields would break the next invocation. Conversely, owning an invocation doesn't imply that the environment is exclusive.

## Transferring exclusive captures reduced parsing time

I built an experimental `front` that loads the captures before releasing the environment. A private helper checked the borrow tag and, for owned calls, the parent's reference count. It transferred all managed slots only on the exclusive path. On both other paths it retained every managed capture as before. The body always got owners. This experiment didn't infer read-only captures or remove closure allocations.

I used the original and experimental `front --llvm` to compile the same unchanged compiler sources, then built each output with Clang `-O2` on Linux x86-64. This compares **self-hosted code generation**. Its baseline differs from the Zig-generated `front` in the field transfer proposal. Don't add the savings together.

| Capturing calls in `front serial` | Calls | Non-immortal managed captures |
| --- | ---: | ---: |
| Owned, exclusive | 185,308 | 305,817 |
| Owned, shared | 5 | 0 |
| Borrowed | 5,608 | 952 |

The counter includes closures with scalar captures and excludes capture-free entries. The independent runtime counters fell from 4,759,285 to 4,453,468 successful increments and the same number of atomic decrements, a 6.43% reduction. Only 12,013 saved increments came from environments with one managed slot. A single-field fast path would miss most of this workload.

| Uninstrumented `front serial` | Original | Transfer |
| --- | ---: | ---: |
| Median wall time | 165.70 ms | 160.81 ms |
| p95 wall time, nearest rank | 174.54 ms | 167.50 ms |
| Executable text, GNU `size` | 1,849,635 bytes | 1,780,859 bytes |

After four warm-up pairs, I alternated the order for 30 pairs pinned to one logical CPU in the orb. Both executables linked the same runtime with the trial helper available. Transfer won 27 pairs. The median within-pair reduction was 3.39%. This comparison includes inline field loads and the new cleanup path. It doesn't isolate their individual effects.

Both builds reported `ok=61` for serial and parallel parsing. Token dumps, tree dumps and the LLVM emitted when compiling the unchanged project again matched byte for byte. The workload barely exercised shared owned calls. It can't settle the [shared-path regression](field-transfer.md#the-shared-path-needs-a-separate-benchmark).

## Repeated reads need a different optimization

I returned one of three callbacks from a factory selected at runtime: `fn(i) { i }`, a `bytes.get_or` reader over `a`, or a reader adding bytes from `a` and `b`. Both reads use index `i` and fallback −1. A tail-recursive loop invoked the callback once per byte of `a`. These two loop bodies should have the same ownership cost:

```flint
run(f, n - 1, acc + f(n - 1))
```

```flint
let v = f(n - 1)
run(f, n - 1, acc + v)
```

| Extra retain/release pairs for 4,096 calls | No captures | One buffer | Two buffers |
| --- | ---: | ---: | ---: |
| Zig release, either spelling | 0 | 4,096 | 8,192 |
| `front --llvm`, nested call | 0 | 8,192 | 12,288 |
| `front --llvm`, named result | 0 | 4,096 | 8,192 |
| Named result with borrowed capture loads in scratch LLVM | 0 | 0 | 0 |

In the nested form, `front` copies `f` for the next iteration before evaluating the final argument. The current invocation consumes the original reference. With the named result it passes a tagged borrow and forwards the owner. Zig's Owned IR puts the copy next to the dispatcher call, where the backend can eliminate it. Both compilers still retain the buffers for the reader.

For the last row I verified that the only indirect call passed a borrowed environment. I changed the managed capture loads to borrowed loads and removed their matching drops. **That edit would be unsafe for an owned entry that drops the environment before the body.** All 75 combinations of five binaries, three callbacks and five input pairs matched independent sums and reference counts. Inputs included empty buffers, unequal lengths, UTF-8 and a 63,000-byte traversal. The table subtracts four startup pairs. For the 4,096-byte run, use `abé` repeated 1,024 times and `abc` as the shorter buffer.

## Implementation order and acceptance checks

1. **Transfer owned captures in `front`.** Reuse [grouped field transfer](field-transfer.md#transfer-several-fields-with-one-parent-release) instead of adding a closure-specific runtime API. Load the code pointer and captures while the environment lives. Keep slot 0 out of the mask. For one managed capture use the existing take operation, for several use one grouped take, and for scalar-only environments drop the owner normally. Never consume a borrowed entry. Test two slots aliasing one value, ignored captures and a closure returned from a closure.
2. **Remove the spelling difference.** Recognize a reference forwarded to the next call as a lender only if it survives the full intervening invocation. Preserve argument evaluation order, overflow traps and tail calls. Test a later argument that consumes the last owner and one that calls the same closure twice.
3. **Borrow read-only captures.** Apply [reader inference](borrow-inference.md#a-smaller-first-implementation-for-flint) to lifted capture parameters and [projection checks](field-projection-borrowing.md) to their roots. Start with the borrowed entry and scalar results. Keep ownership for unknown uses. Test a callback that returns a capture after its environment dies and a mixed callback that reads one buffer and saves another. Require no per-byte retains for either loop spelling with proven readers.
4. **Check real sharing before adoption.** [Worker calls](../src/task_map.c#L37-L60) receive owned copies through [the callback adapter](../compiler/support.c#L5-L24). Preserve transfer, placement, cancellation and scoped-handle checks. Exercise concurrent final releases and retained snapshots under memory checking. Compare application time, build time, peak memory and code size across both compilers. Verify warm builds, clean builds and bootstrap parity.

[Lean 4.19's `lean_apply_1`](https://github.com/leanprover/lean4/blob/v4.19.0/src/runtime/apply.cpp) passes fixed arguments directly from an exclusive closure and increments them on the shared path. Flint can reuse that distinction while keeping its borrowed entry. [Morphic's storage and access modes](borrow-inference.md#storage-ownership-differs-from-access-ownership) explain why an environment can own a field that a callback only reads. Neither requires a new callback type or a programmer-visible single-use promise.
