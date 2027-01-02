# Carry fields across branches and calls

**Proposal, implemented in 0.24 for branches, small producers and recursive records.** Start with two ideas from GHC: let branches pass several values to shared code and specialize recursive calls that repeatedly build the same kind of record. Both extend optimizations Flint already has. Developers keep writing tuples, records, `case` and `use`. Neither change needs new syntax, a public calling convention or a C helper.

In a scratch copy of the self-hosted parser, eliminating two kinds of temporary values saved 123,268 allocations (5.18%) and 123,268 retain/release pairs. Serial parsing took 2.63% less time in the median pair. This was a hand transformation at two sites, not an automatic pass or a compiler-wide speedup.

## A branch can pass fields directly to its consumer

[The documentation scanner](../compiler/src/lexer.fl#L53-L80) reads naturally as a choice followed by a common action. In outline:

```flint
let #(module, items) = case end - from < 2 {
  True -> #(lines, docs)
  False -> …
}
case ts {
  Stopped(_) -> Docs(string.join(list.reverse(module), "\n"), items)
  Cursor(_, _, i, _, _) -> comments(s, next(ts), i, module, items)
}
```

Every returning branch already has the two values. The self-hosted compiler builds a heap tuple, stores its address in a common slot, then takes the tuple apart. The short-gap branch alone did this 29,978 times. Instead, give the common block two parameters. Each branch evaluates its fields in order and jumps to that block with the values. The block owns the incoming `module` and `items` and contains the final `case ts` once.

This is a **join point**: a local destination that can only be jumped to with all its arguments. It cannot escape, needs no closure and adds no call frame. GHC's [case-of-case transformation](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Core/Opt/Simplify/Iteration.hs#L2118-L2144) pushes the consumer into the producer's branches. [Maurer et al.](https://doi.org/10.1145/3062341.3062380) show how joins keep that transformation from duplicating the consumer. A naively copied continuation can grow exponentially across nested choices.

Flint already removes [local constructions followed by projections](../bench/bootstrap.md#match-tests-and-temporary-aggregates) when it can see the fields. The missing fact here is that **each incoming path** supplies the same shape, even though the fields differ.

- In Zig, [blocks already take arguments](../src/model.zig#L459-L465). Extend [aggregate elimination](../src/ir.zig#L505-L564) to replace one block parameter with its fields when every incoming edge supplies a fresh product and the receiving block only takes it apart. Rewrite all edges together before inserting ownership operations.
- In `front`, [Core has `Let` and `Match`](../compiler/src/core.fl#L9-L30), and [non-tail matches produce one word](../compiler/src/llvm.fl#L923-L950). Start with a flat, irrefutable destructure of a branch result. Extend [aggregate lowering](../compiler/src/aggregate.fl#L9-L35) to identify the field bindings before ownership analysis. Use a typed multi-binding join with one slot per field or equivalent block parameters. Restrict jumps to the enclosing join, check arity and types, and keep the interpreter and verifier in sync. Don't turn it into a heap lambda.
- Keep a single copy of the continuation. Only the chosen arm evaluates its operands, including discarded operands that might trap. Bind fresh temporaries before exposing pattern names. Preserve guard fallthrough, release unused owners on their original paths and keep tail recursion in tail position. If an arm returns an existing product, a whole-value alias survives or a guard needs the original box, leave the join boxed initially.

## Inlining can remove two boxes from a single `use`

[The expression parser](../compiler/src/expr.fl#L606-L653) calls `head(ts)` once in the source. Both success branches of `head` produce `Ok(Parsed(name, rest))`. The caller checks the `Result`, unpacks `Parsed` and continues. Even after [eliminating the continuation closure](closure-elimination.md), both boxes remain.

Inline this small producer at its sole call site. Both successes jump to one block taking `name` and `rest`. The error branch returns the original error without entering the success block. Keep `ts`, `depth`, `tasks` and `prefix` in scope. The remaining parser body is large, so duplicating it to save two boxes would be a poor trade.

This uses the same join as the scanner, with a different destination for each tag. It doesn't require returning an unboxed `Result` across functions. Keep the producer's original source locations for failures. Don't inline a recursive cycle, duplicate an effectful argument or replace a call whose failure or suspension convention differs from the caller's.

## The two sites account for every allocation saved

I counted executions immediately before each generated LLVM `fl_make*` call, identifying sites by function and instruction in the [standalone `result.try` plus managed fold trial](closure-elimination.md#the-closure-savings-overlap-with-capture-transfer). I then changed only a scratch copy of `lexer.comments` and `expr.named`. The scanner duplicated its small final match in two branches. The parser used a private `finish_named` function for the shared body. These simulate the data flow, not the final block layout or implementation cost.

| Temporary | Executions | Boxes saved | Requested bytes saved |
| --- | ---: | ---: | ---: |
| Scanner pair (40 bytes): short gap, unchanged docs or new docs | 29,978 + 2,164 + 88 | 32,230 | 1,289,200 |
| `Ok(Parsed(…))` (32 + 40 bytes): simple or qualified name | 37,803 + 7,716 | 91,038 | 3,277,368 |
| Total | | 123,268 boxes | 4,566,568 |

Both versions used the same experimental `front --llvm` and Clang `-O2` on Linux x86-64. Each executable parsed the same 61 unchanged modules from `compiler/`. I measured `malloc` and reference counts separately from site profiling. The glibc interposer counts requested bytes, not peak memory. Both runs made 14,242 `realloc` calls.

| `front serial` | Earlier trial | Two sites rewritten |
| --- | ---: | ---: |
| `malloc` calls | 2,377,548 | 2,254,280 |
| Requested bytes | 106,993,328 | 102,426,760 |
| Retain/release pairs | 4,453,468 | 4,330,200 |
| Executable text (bytes) | 1,754,915 | 1,754,531 |
| Median process time (ms) | 161.51 | 157.34 |

I pinned uninstrumented runs to one logical CPU, alternated order, discarded four warm-up pairs and measured 30 pairs. The trial won 25. The 2.63% figure is the median within-pair reduction. Tree dumps and LLVM regenerated from the unchanged project matched byte for byte. Both scanner back edges still used `musttail`. These results don't include the [higher-order parser trial](higher-order-specialization.md). Don't add the percentages. Malformed inputs, diagnostics, build time and memory residency still need separate checks.

The hottest sites weren't necessarily the best candidates. [Word](../compiler/src/lexer.fl#L208-L212) and [symbol](../compiler/src/lexer.fl#L345-L348) each construct a token inside a cursor, together accounting for 695,646 boxes. Other functions keep and inspect cursors. Flattening a token into every cursor could make snapshots larger or require rebuilding tokens. Trace whole-value uses before changing that representation.

## Split recursive state into worker arguments

[Call-pattern specialization](https://doi.org/10.1145/1291151.1291200), called `SpecConstr` in GHC, looks at the shapes passed to recursive calls. Type specialization knows that `state` has type `Stats`. Call-pattern specialization also knows which constructor supplied it and which fields the next iteration immediately needs.

```flint
type Stats { Stats(Int, Int) }

fn loop(n: Int, state: Stats) -> Int {
  case state { Stats(a, b) -> case n {
    0 -> a - b
    _ -> loop(n - 1, Stats(a + n, b + 3))
  } }
}
```

Generate a private worker taking `n`, `a` and `b`. A caller with a fresh `Stats` passes the fields directly. A caller with an existing `Stats` can enter through a wrapper that destructures it once. The recursive edge targets the worker, never the wrapper. Keep checked arithmetic in source order. This differs from [bounded recursive inlining](../src/recursion.zig#L1-L19): it removes an allocation on every iteration without unrolling the loop.

I built four modes of one probe with the repository's Zig release compiler and self-hosted `front --llvm` plus Clang `-O2`. Both gave the following counts at 4,096 iterations after subtracting nine common startup allocations:

| Source and handwritten equivalent | Original `malloc` calls | Equivalent | Output |
| --- | ---: | ---: | ---: |
| `loop(n, Stats(11, 2))` vs. separate worker arguments | 4,097 | 0 | 8,378,377 |
| Helper returns `Stats(n, 3)` on even inputs, `Stats(3, n)` on odd inputs; caller sums `a - b` vs. a branch returning the difference | 4,096 | 0 | 2,048 |

I checked outputs against independent sums and allocation counts at 0, 1, 2, 19, 4,096 and 100,000 iterations. The second comparison models inlining and branch simplification. It doesn't measure a multiple-return ABI.

Start with one flat product of scalar fields, fresh on every back edge and only destructured in the worker. Then try managed fields with aliases, snapshots and early exits. [GHC's reboxing example](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Core/Opt/SpecConstr.hs#L148-L177) shows how a surviving whole-value use can cause a second allocation. [Its recursive limit](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Core/Opt/SpecConstr.hs#L591-L613) addresses an infinite sequence of ever-deeper list patterns. Specialize only the outer shape, reserve the worker before following recursion and charge it against the [same budget as callback specialization](higher-order-specialization.md#clone-only-when-sharing-blocks-a-measured-win). Never specialize on changing field values.

## Which other GHC passes fit Flint?

Flint evaluates arguments eagerly and uses reference counting. GHC's [demand analysis](https://ghc.gitlab.haskell.org/ghc/doc/users_guide/using-optimisation.html#ghc-flag-fstrictness) also addresses lazy evaluation. Borrow the information about uses, fields and calls. Skip thunk updates, `seq`, partial-application machinery and type-class dictionary specialization.

| GHC technique | Decision for Flint | What would change the decision? |
| --- | --- | --- |
| [Demand and cardinality](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Core/Opt/DmdAnal.hs#L858-L892) | Track which fields a caller needs and whether it invokes a callback zero, at most one or many times. Keep escape and ownership facts separate. | Compare `result.try` with `fold` and a function that stores a callback without invoking it. An unused argument must still run if it can trap, diverge or perform effects. |
| [Worker/wrapper](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Core/Opt/WorkWrap.hs#L365-L408) | Implemented in 0.24 for a tuple or record that a small function takes apart. Keep ordinary entry points for indirect calls and exports. Prefer simplifying small single-use producers over adding workers. | A hot recursive or shared function still takes apart freshly built arguments after simplification. |
| [Constructed product results](https://doi.org/10.1017/S0956796803004751) | Implemented in 0.24 for `Result`. Release builds return the tag and field of a private function's `Result` in two registers to callers that only take it apart. Other callers use an entry that builds the box. | A record or tuple that many callers immediately destructure after joins and inlining. Returning an existing box this way must not allocate it again. |
| [Context-sensitive inlining](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Core/Unfold.hs#L251-L285) | Give credit for eliminating a known match, indirect call or allocation. Estimate the residual body after simplification. | Reject growth in nested branches, lost tail calls or duplicated consumers. Record the reason for every rejected hot site. |
| [Selective lambda lifting](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Stg/Lift/Analysis.hs#L46-L109) | Include added fields in other closures, register pressure and lost direct calls in the cost. | Reject lifting if one saved box makes a repeatedly allocated environment wider. Test across capture widths on each backend. |
| [Exitification](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Core/Opt/Exitify.hs#L4-L34) and [liberate-case](https://ghc.gitlab.haskell.org/ghc/doc/users_guide/using-optimisation.html#ghc-flag-fliberate-case) | Share loop exits as joins. Consider splitting on an invariant tag only when the loop repeats the test. | Measure repeated tests in generated code. Never move an effect or trap ahead of a possible zero-iteration exit. |
| Fusion and rewrite rules | Keep [Flint's existing producer/consumer checks](../compiler/src/fold.fl#L439-L481). Try a stream step represented by distinct jump destinations for yield, skip and done. | A strict `map` followed by a fold runs all maps first. Reject interleaving if it changes the first failure or effect. Avoid developer-written rules or compiler-only library markers. |

## Put simplification before ownership decisions

[GHC's pipeline](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Core/Opt/Pipeline.hs#L270-L344) alternates specialization and simplification. Its [phase-ordering note](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Core/Opt/CprAnal.hs#L152-L171) explains why splitting arguments can reveal fresh results. Flint can test a smaller sequence:

1. After type specialization and existing fusion, simplify local products and branch joins. Inline small, single-use producers into immediate matches. Repeat only on changed expressions with a size and iteration limit.
2. Summarize remaining parameter uses and recursive calls. Try one worker for a known callback or constructor shape, then simplify its new direct calls and matches. Recheck types, reachability and tail-call constraints. Invalidate dependent callers when a body changes even if the public type doesn't.
3. Infer [borrows](borrow-inference.md), then insert and verify copies, transfers and drops for the surviving values. A join with one borrowed and one owned input needs a common lifetime proof or explicit ownership on both edges. Never borrow through the release of the last parent.
4. Compare each pass alone and in combination. Require bounded stack and code size, matching interpreter results and diagnostics, unchanged failure order and identical bootstrap stages. Include an ignored trapping field, aliasing siblings, a failed guard, a returned snapshot, a recursive list that grows and a callback invoked only on exit. Measure clean and warm builds as well as parsing.

For the [C runtime reduction](reducing-c-runtime.md), try these passes first on a Flint parser returning a value and offset, then on a decoder carrying position and state. Count allocations per token or byte. A join can remove a temporary pair; it cannot remove a copied substring, prove a buffer unique or replace an operating system call.
