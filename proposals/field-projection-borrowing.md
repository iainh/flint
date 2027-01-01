# Borrow fields through ordinary reads

**Proposal.** Let a read of a managed field use the reference its parent already owns. Require the parent to stay alive through the entire read under the existing release schedule. Apply the same rule to field access, destructuring and nested pattern tests in both compilers. No new syntax, runtime entry point or public calling convention is needed.

The [projection experiments](borrow-inference.md#borrow-the-token-text-but-own-the-source-buffer) found two separate gaps. Zig retained the text in `Cursor(Token(_, ".", _, _, _), ...)` for a borrowed comparison. The self-hosted compiler retained `p.data` on every iteration of a byte scan, even though the loop passed `p` on unchanged. Fixing one backend won't fix the other.

Flint 0.24 closes part of this. Both compilers now read `p.data` in that scan without touching its reference count. Over 4,096 iterations, Zig still makes 4,096 retains for a nested literal test like the cursor's. The self-hosted compiler makes none there, but still makes 4,096 when an explicit `case p { Packet(data, _) -> … }` replaces `p.data`.

## Decide at the last use of the field

Treat a read of `cursor.token.text` as a use of `cursor` through both projections. The intermediate `token` binding can disappear. The cursor must still own the path to the text. Never infer a lifetime from a matching type, field index or source name alone.

| Use | Decision |
| --- | --- |
| Compare text with a literal while the cursor stays live | Borrow through the comparison. Remove the retain and all drops of that borrowed result. |
| Read a byte while another argument consumes the only packet owner | Keep the owned field. Evaluating the first argument doesn't finish the read. |
| Return the text after destroying the cursor | Give the text an owner. Consider [field transfer](field-transfer.md) for a direct field. |
| Return the cursor on one arm and store its text on the other | Keep the original ownership on both paths until the compiler can prove each arm independently. |

## Extend the existing passes in three steps

1. **Recognize proven observations.** In [Zig's `observations`](../src/ir.zig#L675-L760), start with `fl_str_eq_borrow`. Preserve the existing root and single-predecessor checks. Share the lowered read contract with verification and ownership insertion. Don't let a read classification authorize a different representation for `read_line`. Add byte and prefix reads only after checking their operands and generated calls.
2. **Give field access and matching the same cost in `front`.** In [liveness](../compiler/src/live.fl) track the binding's root through a successful pattern and a single-result field selection. In [LLVM emission](../compiler/src/llvm.fl#L464-L578), omit `prepare`'s copy only with that proof. Omit the corresponding success and failure releases together. Keep suffix construction, shadowed names, unproven aliases and escaping bindings on the owning path.
3. **Check nested projections across guards.** Follow the root through each single-predecessor block. Verify that every transitive read precedes any release or transfer of the root on that path. A failed guard must leave the scrutinee valid for the next arm. Stop at unknown calls, captures, task handoffs and ambiguous joins. Keep the current ban on chained local loans until the verifier checks the full chain.

Use [Swift's guaranteed forwarding rule](https://github.com/swiftlang/swift/blob/main/docs/SIL/Ownership.md#guaranteed) to check dependent reads and [Morphic's separation of storage and access](borrow-inference.md#storage-ownership-differs-from-access-ownership) to keep heap masks unchanged. Once [private reader inference](borrow-inference.md#a-smaller-first-implementation-for-flint) can prove a callee reads a particular argument, its callers can use the same rule for that argument.

## Acceptance checks

- Run `p.data` and `case p` byte scans through both native compilers. Require matching byte sums and no extra reference count operations per iteration. Keep a scalar sibling as a control.
- Check generated code for a nested literal comparison with both matching and failing input. Preserve the owning return in `syntax.text`. Reject invalid ownership IR with a dead root on just one edge, even when the intermediate binding is still in scope.
- Exercise a guard that fails after reading, a captured child, two different roots at a join and an alias updated after a read. Compare old snapshots, cleanup and bounded stack use. Don't prolong a large parent's lifetime to save a retain.
- Compare uninstrumented time and peak memory separately from reference counts. Repeat [the four-way comparison](field-transfer.md#measure-borrowing-and-transfer-separately) after integrating the other performance work. The measured totals are baselines, not release thresholds.
