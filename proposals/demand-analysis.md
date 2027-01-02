# Infer how Flint functions use their inputs

**Proposal.** Start with two questions from GHC's demand analyser. How often can this invocation call a callback? Does the function need the original record or only some of its fields? Answer them on specialized Core before choosing workers. Let the ownership pass decide which values to borrow, move or release.

Flint already evaluates arguments eagerly. The opportunity is to **omit storage while preserving evaluation**. A callback factory can print even when the callback never runs. A discarded field can overflow. A function that calls a closure once can still share it with another caller.

## What 0.24 does instead

**The full analysis isn't in 0.24.** Simpler rules now remove the boxes that it was meant to find, so no measured case needs it yet:

- `case a, b` tests its values in place, and a small function that only takes a fresh tuple apart receives the fields. Field demand comes from the matches in that one function.
- A small function that matches on its argument, such as `result.unwrap`, opens at a call that makes the argument.
- [Callback specialization](higher-order-specialization.md) and [joins](ghc-optimizations.md) already remove the closures and intermediate `Result`s of chained `result.try` calls.

The `first` loop [below](#field-demand-can-remove-a-box-without-removing-a-computation) made 4,105 allocations when this was written. Both release compilers now make eight at startup and none in the loop. `keep` still builds its pair, because one path returns it.

Two boxes remain. `front` builds a `Result` when something that can trap comes between its binding and its use. Both compilers build one for a function too large to copy. Return to the analysis if a profile shows either one in a hot loop.

## Counting names misses calls across function boundaries

I built a read-only analyser for the [typed Core dump](../compiler/src/dump.fl#L202-L276) and ran it on the compiler itself. Of 608 named callback parameters with one matching `local` occurrence in the reachable dump, 370 had an upper bound of one call, 233 could be called repeatedly and five remained unresolved. Counting occurrences alone would lump all three together.

| Example | What one invocation can do | Why |
| --- | --- | --- |
| [`result.try`](../src/result.fl#L139-L144) | Zero or one call | Only `Ok` invokes `next`. |
| [`list.map`](../src/list.fl#L214-L223) | Zero or many calls | The wrapper mentions `transform` once. `map_into` invokes it once per element. |
| [`types.items`](../compiler/src/types.fl#L99-L123) | Zero or many calls | A wrapper forwards `item` to a recursive parser that can stop before invoking it. |
| [`projects.publish`](../compiler/src/projects.fl#L309-L314) | At most one call | Two nested [`opened` calls](../compiler/src/projects.fl#L14-L20) and a lock check can each skip the remainder. Each continuation runs at most once. |
| [`llvm.comma`](../compiler/src/llvm.fl#L39-L50) | Zero or many calls | A non-empty input invokes `emit` once, then a reducer captures it and can invoke it repeatedly. |
| [`editor.phase`](../compiler/src/editor.fl#L360-L362) | `fail` at most once; `next` escapes | `More(fn() { next(x) })` stores the callback for later. Zero immediate calls tells us nothing about its lifetime. |

### A small analysis resolves most callback positions

I ran `build/front --core` from `compiler/`. Starting at `main.main`, I followed direct calls and global function references, including names in nested lambdas. This left 3,683 of 3,804 functions. The unit below is a named function-typed parameter of a concrete function instance. Specializations count separately. These are static counts, not runtime calls, closures saved or independent source definitions.

| Analysis of 1,116 callback positions | At most once | May repeat | Unresolved |
| --- | ---: | ---: | ---: |
| Local applications only; forwarding is opaque | 364 | 0 | 752 |
| Propagate through direct parameters and recursion | 364 | 720 | 32 |
| Also scale calls inside literal lambda arguments | 370 | 740 | 6 |

No reachable named callback position in this sample had a zero bound. The six unresolved positions were `next` in five `editor.phase` instances and `finish` in `editor.check_project`. I treated storage, returned functions, unsupported aliases and unknown forwarding as unresolved. The nested-lambda rule applies only to a literal passed to a known parameter with a summary. It doesn't make the captured environment borrowable.

The local rule already found **364 of 370** at-most-once positions, including 305 `result.try` instances. The main gain from recursion was identifying repeated calls. If the only consumer is a one-shot optimization, start locally. Add forwarding when a consumer can exploit the distinction between repeated synchronous calls and unknown uses.

I repeated the scan after the [standalone `result.try` and managed fold experiment](closure-elimination.md#the-closure-savings-overlap-with-capture-transfer). The reachable graph changed to 4,286 functions and 736 callback positions. **Literal lambda arguments** at direct call sites changed as follows:

| Core supplied to the analyser | At most once | May repeat | Unresolved |
| --- | ---: | ---: | ---: |
| Repository compiler | 756 | 672 | 6 |
| Experimental lowering | 122 | 460 | 6 |

These counts exclude named functions and forwarded locals. A literal can be capture-free, cold or already cheap. Profile the remaining sites before choosing another optimization. The analysis didn't change emitted code.

## How GHC turns context into a function summary

[Sergey, Vytiniotis and Peyton Jones](https://www.microsoft.com/en-us/research/publication/theory-practice-demand-analysis-haskell/) describe GHC's shift to backward analysis. [Sergey et al., JFP 2017, §§3–6](https://doi.org/10.1017/S0956796817000016) extend it to higher-order cardinality and prove their analysis for call-by-need. The implementation references below use GHC 9.12.2. Neither the Haskell semantics nor that proof establishes ownership safety in Flint.

GHC asks: given how the surrounding code uses an expression's result, what does evaluating the expression require of its arguments and free variables? This mapping is a **demand transformer**. A [demand signature](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Types/Demand.hs#L2117-L2172) summarizes it at a particular call depth. It avoids reanalysing a definition in every possible context. A caller must supply enough arguments to use the signature. Flint can start with fully applied, resolved calls and one conservative summary per concrete function.

GHC's [cardinality intervals](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Types/Demand.hs#L389-L451) separate a lower bound (strictness) from an upper bound (usage). The six cases are impossible (`B`), absent (`A`), optional once (`M`), exactly once (`1`), at least once (`S`) and unrestricted (`L`). Impossible and absent differ: a returning branch that skips a callback contributes a possible zero. A path with no normal return doesn't establish what happened before it stopped.

The [sub-demand](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Types/Demand.hs#L617-L706) describes depth. `Prod` carries field demands and whether the box is needed. `Call` carries invocation count and demand on each result. `Poly` summarizes arbitrary depth. In [application and lambda analysis](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Core/Opt/DmdAnal.hs#L463-L500), an application asks for a call, then uses the function's argument demand to analyse the operand. A lambda peels off a call and scales free-variable uses by the number of invocations. Its parameters are fresh on each invocation.

Three operations matter for Flint:

| Situation | Combine demands | Example |
| --- | --- | --- |
| Alternatives | Join possible uses | `case b { True -> f(3) False -> f(7) }` calls `f` at most once. |
| Sequence | Add uses of the same binding | `f(3) + f(7)` can call `f` twice. |
| Repetition | Multiply outer calls by inner uses | A reducer that calls a captured `f` once per entry can call it many times overall. |

**Calls add, but demands on distinct call results join.** Reading both fields of one saved pair uses both fields of that pair. Reading the first field of `make(1)` and the second of `make(2)` doesn't mean either pair had both fields read. [GHC issue 21717 in the source notes](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Types/Demand.hs#L1245-L1268) explains the distinction. Keep the two call contexts separate if specializing; otherwise merge their possible needs conservatively.

Haskell also has to distinguish forcing a shared thunk from invoking the function it produces. In Flint, `let f = make()` evaluates `make()` once when control reaches the binding. Two applications of `f` don't repeat the factory. Scale the lambda body, never the factory, capture construction or earlier argument effects.

## A smaller solver fits eager Flint

Use an upper bound of `0`, `1` or `many` on callback entries per invocation, including entries before a trap, cancellation or nontermination. Track unsupported or escaping uses separately. For the prototype I reported either as unresolved. No lower bound is needed to optimize the optional case. An upper bound of one **never** authorizes moving a call out of a branch.

1. Index concrete functions and parameter positions. Resolve locals by binding, accounting for `let`, pattern aliases, guards and lambda shadowing. When the same callback fills two positions, combine both uses. Adding the bounds is conservative even when the callee chooses only one. Leave correlated alternatives for later.
2. Count a direct application of the tracked binding as one. For unchanged forwarding, substitute the callee's bound for that position. For a literal lambda argument, multiply its free callback uses by that position's bound. Cap sums and products above one at `many`. Mark unknown code, foreign or task handoffs, stores and returned captures opaque. Don't infer a contract from a name.
3. Count the match subject once and take the maximum over exclusive arms. A failed guard can run before another arm, so add guard work to the maximum of success and fallthrough. Flint [restricts guard syntax](../compiler/src/check.fl#L671-L691); this matters today for field reads. For short-circuit operands, summing both sides gives a safe upper bound. Don't throw away work that precedes an abnormal exit.
4. Iterate mutually dependent summaries from zero, publishing only after convergence. On a resource limit, make the affected group unknown and invalidate dependent results. A zero seed belongs only to known bodies being solved. An external or missing definition starts unknown. Use a dependency worklist for production; the experiment used synchronous whole-graph rounds.

For a countdown that invokes `f` only at the exit, the bound satisfies \(C = \max(1,C)\). Starting at zero gives `1`, then `1`. For `fold`, \(C = \max(0,1+C)\) with capped addition gives `1`, then `many`. A nonterminating loop that invokes `f` before every recursive call must also reach `many`. Counting only normally returning paths would miss it.

The richer scan initially classified 853 positions as at most once and 250 as zero. Only **370** remained at most once at convergence. The first unchanged scan was round 10 on repository Core and round 11 on experimental Core. [GHC's recursive-group solver](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Core/Opt/DmdAnal.hs#L2263-L2339) uses updated signatures within a round and discards uncertain facts on bailout. Its ten-round limit isn't a safe stopping rule for a different solver. Never use the last optimistic estimate as an answer.

## Field demand can remove a box without removing a computation

For the first product analysis, record a whole-value bit and a field mask for flat, single-constructor parameters. Union field needs across alternatives. If any path returns the original, passes it to an opaque helper or captures it, keep the box. Include uses through aliases of the subject, as [GHC's case-binder example](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Core/Opt/DmdAnal.hs#L858-L892) demonstrates. A wildcard alone proves nothing about other uses.

```flint
fn first(p: #(Int, Int)) -> Int { case p { #(x, _) -> x } }

fn keep(p: #(Int, Int)) -> #(Int, Int) {
  case p { #(x, _) -> case x > 0 { True -> p False -> #(1, 2) } }
}
```

`first` needs field zero. `keep` needs the original pair on one path. In a countdown from 4,096 I compared `first(#(n, n + 7))` with `{ let x = n let _ = n + 7 x }`. I built one program with `flint build --release` and again with `front --llvm` and Clang `-O2`. Both gave the following results using the same [allocation interposer](ghc-optimizations.md#the-two-sites-account-for-every-allocation-saved):

| Loop | Sum | `malloc` calls including nine startup calls |
| --- | ---: | ---: |
| Fresh pair passed to `first` | 8,390,656 | 4,105 |
| Handwritten field-only equivalent | 8,390,656 | 9 |
| Second field of `keep(#(n, n + 7))` | 8,419,328 | 4,105 |

With calls that print both operands at `n = 2` and `1`, both first-field versions printed `2, 9, 1, 8` then the sum `3`. Replacing the unused operand with `n + 9223372036854775807` produced integer overflow and exit 70 in both forms on both compilers. An automatic pass must also preserve the original source location. These are handwritten controls. They show the cost of the boundary, not a benefit over simply inlining `first`.

[GHC's boxity analysis](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Types/Demand.hs#L153-L198) avoids decomposing an existing record only to reconstruct it. [Its worker budget](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Core/Opt/DmdAnal.hs#L1863-L1886) prioritizes outer fields before deeper ones. In Flint, try local simplification first. Split a remaining hot private parameter only if the [worker](ghc-optimizations.md#split-recursive-state-into-worker-arguments) can actually accept the fields. Leave recursive data, mixed tags and managed fields boxed initially. For managed fields, prove release timing and alias safety before dropping the parent or a discarded child.

## Demand informs optimization, ownership remains a separate check

| Fact | Safe use | Still required |
| --- | --- | --- |
| No callback invocation | Omit a dead environment if it cannot escape | Evaluate the factory and preserve cleanup. In my probe `ignore(make(99))` printed `99` before `27` on both backends. |
| At most one invocation | Consider a branch-local direct call | Prove the [target and captures](higher-order-specialization.md) and handle the skipped path. An alias may still invoke the same closure later. |
| Repeated synchronous invocation | Keep captures live across a worker loop | [Borrow inference](borrow-inference.md) must prove read-only access and lender lifetime. A repeated call can consume a fresh value each time. |
| Only selected fields used | Try field arguments or a [join](ghc-optimizations.md) | Preserve evaluation and check whether the caller already shares the box. A returned field can require ownership even if read once. |

Run after type specialization on [Core before ownership](../compiler/src/core.fl#L9-L30). Let [existing contract checks](../src/contracts.zig#L282-L318) remain authoritative. `@noescape` says nothing about multiplicity. A known callback can be specialized even if repeated. A single call doesn't prove exclusivity, last use, purity or absence of suspension. Keep [self-hosted liveness](../compiler/src/live.fl#L137-L189) and [Zig's ownership pass](../src/ir.zig#L597-L615) responsible for actual moves and releases.

Recompute affected summaries after inlining, lifting or worker generation. [GHC reruns demand late](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Core/Opt/DmdAnal.hs#L2761-L2781) because rewriting can duplicate uses. It also [keeps boxity stable](https://github.com/ghc/ghc/blob/ghc-9.12.2-release/compiler/GHC/Core/Opt/DmdAnal.hs#L168-L190) when no worker transformation follows. Cache a chosen worker signature separately from advisory demand facts. A body-only edit that changes a worker's calling convention must rebuild callers and callees together.

## What to test before adopting the analysis

I checked the scratch analyser against a separate Flint program on both native backends. Exclusive branches, a forwarding wrapper, a nested callback and exit-only recursion classified as at most once. Sequential applications, `map` and per-step recursion classified as repeated. A returned closure stayed unresolved and ran twice after return. The unused callback classified as zero. Both binaries printed the same trace.

For a compiler pass, compare observed callback entries **per binding per invocation** against inferred upper bounds. Add mutual recursion, shadowing, two parameters receiving the same closure, a trap after a callback, an escaping alias and a warm edit from one call to two. Test a forced solver bailout. Compare local-only analysis with propagation and nested scaling on compile time, code size, allocations and reference counts. Keep the smallest analysis that changes a measured optimization decision. The static census alone doesn't justify putting the full solver on every build.
