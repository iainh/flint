# Specialize higher-order calls across ordinary Flint helpers

**Proposal, implemented in 0.24 for release builds.** When a helper always receives the same callback code, pass the captures as ordinary arguments and call that code directly. Start with private function instances that type specialization already separates. This gives project code the same opportunity as `list.fold` without requiring a known library name, an annotation or a handwritten loop.

The first target is a forwarding wrapper around a recursive worker. A hand-specialized version removed 4,590 of the 4,783 remaining heap closures in the compiler's serial parser. That saved only 0.19% of all `malloc` calls. The case for this work rests on replacing one-off rules and exposing direct calls to [borrow inference](borrow-inference.md). The parser alone doesn't justify whole-program lambda set inference.

Both compilers copy a helper of up to 60 nodes for each callback they can see, without first asking whether an instance is shared. On the compiler's own release build that costs 2.5% more code in `flint` and saves 3.0% in `front`. Limits from 15 to 200 gave almost the same counts. [The bootstrap notes](../bench/bootstrap.md#helpers-call-visible-callbacks-directly) have the measurements. The trial below counts only the parser, where few closures remained. Compiling builds far more of them.

## Type specialization has already done most of the splitting

[The expression parser](../compiler/src/expr.fl#L370-L373) passes a lambda through an ordinary project function:

```flint
use nodes <- result.try(types.items(start, depth, False, fn(t, d) { expression(t, d, tasks) }, []))
```

The [`types.items` wrapper](../compiler/src/types.fl#L99-L123) passes its fourth argument to the eighth parameter of `items_in`. That worker calls `item(ts, depth)` and forwards `item` unchanged on the comma branch. The wrapper never invokes it. A rule that examines only immediate applications misses the entire path.

The expression parser also passes `use_param` and `pattern` to `types.items`. Looking at the generic definition mixes these callbacks together. In the self-hosted baseline LLVM, type specialization produced three `items` and six `items_in` instances. `types.items$0` had only the expression call as its caller. It alone entered `types.items_in$2` from outside the worker's self-call. That pair can change its private signature without adding a second copy of either body.

| Site | Current argument or call | Specialized equivalent |
| --- | --- | --- |
| `match` | Construct a closure over `tasks` | Pass this invocation's `tasks` |
| `items` | Forward `item` | Forward `tasks` |
| `items_in` | Call `item(ts, depth)` indirectly | Call `parse_item(ts, depth, tasks)` directly |
| Comma branch | Tail-call with the same `item` | Tail-call with the same `tasks` |

`parse_item` is the lifted lambda body. It calls `expression` with its three parameters. The worker still decides when to call it, when to stop and which error to return. No callback body moves across a branch. The same rule covers [the success arm of `result.try`](../src/result.fl#L139-L144) and [the recursive step of `list.fold`](../src/list.fl#L39-L44) when their instances have one target. Shared instances need a separate decision about cloning. Map fusion also changes traversal and evaluation order, so it keeps its own checks.

## The trial saved one box per wrapper call

I copied the compiler sources and specialized just this call by hand. I copied both helper bodies into `expr`, fixed `a` to `syntax.Expr`, replaced the callback parameter with `tasks: List(syntax.Import)` and lifted the lambda to `parse_item`. I kept the other parameters, branches and recursive call intact. This models the generated program, not the cost or coverage of an automatic pass.

I compiled both versions with the [experimental self-hosted compiler with standalone `result.try` and managed folds](closure-elimination.md#the-closure-savings-overlap-with-capture-transfer), then compiled the LLVM with Clang `-O2`. Both executables parsed the same **unchanged** 61 modules. Counts use the same serial allocation wrappers as the earlier trial. Text sizes use uninstrumented executables.

| `front serial` | Earlier trial | Plus specialized parser |
| --- | ---: | ---: |
| Heap closure boxes | 4,783 | 193 |
| Bytes in closure boxes | 191,320 | 7,720 |
| All `malloc` calls | 2,377,548 | 2,372,958 |
| Requested `malloc` bytes | 106,993,328 | 106,809,728 |
| Retain/release pairs | 4,453,468 | 4,453,468 |
| Executable text (bytes) | 1,754,915 | 1,754,755 |

The tree dumps and regenerated LLVM matched byte for byte. In the specialized parser's own LLVM, the worker still used `musttail` for recursion. It also emitted `fl_copy` on `tasks` immediately before the new direct call. The 183,600 bytes saved equal 4,590 × 40 bytes. There was no net reference-count saving. I didn't time this trial. The original type instances disappeared when their only caller changed. This size result doesn't predict what happens when both versions must stay live.

## Prove the code target and carry the actual values

Knowing the lambda's source location identifies its code. Two executions of that same lambda can capture different lists. A worker may share code across both calls only if each call supplies its own bindings. Never look up a capture by name in the worker or substitute a value from the first call.

1. **Start with concrete functions.** In `front`, run after [type specialization and existing fold lowering](../compiler/src/specialize.fl#L688-L698), before [ownership insertion](../compiler/src/llvm.fl#L1054). Index direct callers and all value uses. Keep exported, address-taken, foreign and task entry signatures intact. A public source helper can still have a private concrete instance in a closed executable.
2. **Follow one callback parameter.** Track each concrete function and parameter position. A visible lambda or resolved Flint function seeds a code identity. A forwarded parameter connects two positions. Join incoming identities until stable: no evidence yet, one identity or unknown. Conflicts and opaque inputs give unknown. An unchanged recursive edge adds no new target. Never optimize a cycle without a seed. Check every use by lexical binding, including patterns, guards and nested lambdas.
3. **Require a closed path.** Accept applications of the parameter and unchanged forwarding to other eligible positions. Reject the whole path on storage, return, capture by another lambda, unknown calls or a changed callback on recursion. Start with acyclic wrappers and self-recursion. Reject mutual recursion until the compiler can rewrite the whole group together. `@noescape` alone proves neither a target nor a call count.
4. **Rewrite the group together.** Reuse [Flint's free-variable discovery](../compiler/src/fold.fl#L51-L77) and [Zig's callback lifting](../src/specialize.zig#L2497-L2505). Give captures fresh parameters in a stable order at the original argument position. Replace callback applications with direct calls to the lifted body. Preserve argument evaluation, source locations and tail-call compatibility. Leave callback factories alone even if they always produce the same code. Recheck typed Core and run normal ownership analysis on every changed body. Invalidate dependent workers on body or capture changes, including warm builds.

For example, a recursive helper that passes `fn(x) { f(x + 1) }` instead of forwarding `f` builds a new environment each time. Treating that edge as unchanged would lose the accumulated offsets. Generating a new worker per iteration would prevent compilation from terminating. Keep the original closure path.

## Clone only when sharing blocks a measured win

First count how many calls qualify without cloning. For a shared instance, try one extra worker group for one known target, retaining the original for every other caller. Memoize by concrete callee, callback slot, concrete callback identity and ordered capture types. Reserve the worker before visiting a recursive edge. Runtime capture values never enter the key.

Charge the whole forwarding path against a program-wide budget in added Core nodes. Stop before cloning if the group doesn't fit. Don't specialize generated clones again or form products of callback choices. Compare against the no-clone build before choosing a default budget. A capture-free callback saves no heap box in `front`, and a wide environment can add stack arguments or break tail calls. Count direct calls, allocations, per-element retains, text size, peak memory and cold and warm build times separately.

The first comparison should include a project-defined equivalent of `result.try`, a fold with two captured buffers and a wrapper with two distinct callbacks of the **same** type. Compare the general pass alone with the [targeted lowering](closure-elimination.md) alone and both together. Retire a special case only if the general rule matches its coverage and cost. Keep the dynamic ABI for unresolved calls. No new C dispatch helper is needed.

## Prior work separates three decisions

- [Brandon et al., PLDI 2023](https://doi.org/10.1145/3591260) track sets of possible functions through polymorphic types and specialize by monomorphization. [Morphic's implementation](https://github.com/morphic-lang/morphic/blob/da679c49a33655f2562c58d7d8314659b81dea0c/crates/morphic_frontend/src/closure_specialize.rs#L11-L31) caches requests by identity and representation parameters, including types and global values. Flint can start with single targets after monomorphization. Revisit full sets if profiles show many hot callbacks arriving through records or branch joins.
- [Bergstrom et al., ICFP 2014](https://doi.org/10.1145/2692915.2628153) ask whether free variables can be rebound between creation and use. [Carr et al., ICFP 2025, listing 3](https://doi.org/10.1145/3747516) show why two invocations can supply different bindings with the same name. Explicitly forwarding values avoids needing a proof that a binding already in the worker is interchangeable with a capture.
- [OCaml Flambda §21.4](https://gallium.inria.fr/~scherer/tmp/htmlman/flambda.html) specializes recursive functions on invariant arguments. [GHC's selective lambda lifting](https://ghc.gitlab.haskell.org/ghc/doc/users_guide/using-optimisation.html#ghc-flag-fstg-lift-lams) limits extra arguments. Use recursion invariance as an eligibility test and measure argument costs on Flint's own calling conventions.

## Checks before enabling the pass

Compare both native compilers with unspecialized interpretation. Exercise zero, one and many callback invocations, early errors, effect order, shadowing, two simultaneously live environments from one lambda site and captures used again after the helper returns. Check a long recursive input for bounded stack use and a shared buffer for premature release. Verify that a changing callback, a stored callback and an unknown caller keep working through the generic path.

Inspect generated code for the absence of a heap box and indirect call on the eligible path. Check that adding a second target or an escaping use in another module restores a valid fallback on a warm build. Require deterministic output, bounded worker counts and matching bootstrap results before expanding the scope.
