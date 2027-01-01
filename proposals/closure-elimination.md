# Eliminate known closure allocations

**Proposal, steps 1 and 2 implemented in 0.24.** Start with standalone `result.try` calls whose callback is a visible lambda, including ordinary `use` blocks. Compile the success arm as a direct call with the captured values as arguments. Keep the error arm independent of the callback. This needs no new syntax, C helper or runtime representation.

On the self-hosted compiler's serial parsing workload, this removed 185,308 of 200,610 heap closure allocations. It also removed every retain/release pair saved by the earlier [capture transfer prototype](closure-ownership.md). Eliminate the environment before optimizing how to unpack it. Measure transfer again on closures that remain.

## A standalone `use` misses the existing optimization

Consider this code from [the expression parser](../compiler/src/expr.fl#L370-L378):

```flint
use nodes <- result.try(types.items(start, depth, False, fn(t, d) { expression(t, d, tasks) }, []))
```

There are two callbacks here. `types.items` can invoke its item parser repeatedly. The continuation introduced by `use` runs exactly once on `Ok` and never on `Error`, as [the body of `result.try`](../src/result.fl#L139-L144) shows. Only the second callback qualifies for this rule. `@noescape` alone doesn't establish how many times a callback runs or on which branch.

Both compilers already [specialize some pipelines](../bench/bootstrap.md). Zig's [chain pass](../src/specialize.zig#L2622-L2661) requires a preceding map. The self-hosted [fold pass](../compiler/src/fold.fl#L485-L513) looks for a nested call and a matching map. A standalone `result.try` therefore builds a closure even when the caller and callee together determine exactly where its body will run.

| Step | Existing standalone call | Proposed direct call |
| --- | --- | --- |
| Evaluate input | Evaluate the producer once | Same, including effects and traps |
| Prepare callback | Allocate a box containing the captures | Keep the original bindings in scope |
| `Ok(x)` | Dispatch through the closure and unpack it | Call the lifted body with `x` and its free variables |
| `Error(e)` | Drop the unused closure and propagate the error | Propagate the error and release unused owners on that path |

This changes neither the type nor the lifetime of the returned `Result`. A callback can still return a closure that owns its captures. Only the temporary environment between this call and its known continuation disappears.

## Both prototypes removed one allocation per call

I passed `int.parse(text)` to a helper that captures a loop counter and a runtime string:

```flint
fn step(x: Result(Int, Nil), k: Int, text: String) -> Result(Int, Nil) {
  use n <- result.try(x)
  case text == "bad" {
    True -> panic as "unexpected callback"
    False -> Ok(n + k)
  }
}
```

The driver counts down from 4,096 to 1, summing the returned integers or −7 on error. On both compilers, `17` produced 8,460,288 and `bad` produced −28,672 without running the panic. After subtracting nine startup calls, both paths went from 12,288 to 8,192 `malloc` calls. The input and output result boxes remained. The disappearing box cost 40 bytes in Zig and 48 in `front`, which stores a code pointer as well as the captures.

I checked both versions of both compilers at 0, 1 and 4,096 iterations with `17`, `bad`, `-19`, `0` and `9223372036854775808`. All 60 outputs and allocation counts matched the expected sums and counts. In generated `front` LLVM, the original `fl_make3` and indirect continuation path gave way to a match and direct call.

## Compiler parsing allocated 185,308 fewer boxes in each backend

I built the same unchanged compiler sources with each original and experimental compiler. Each measurement runs the resulting `front serial` over the same 61 modules. Compare rows within a backend. The runtime, code generator and library versions can change these counts.

| Serial parsing | Zig release | Zig trial | Self-hosted | Self-hosted trial |
| --- | ---: | ---: | ---: | ---: |
| All `malloc` calls | 2,234,379 | 2,049,071 | 2,573,375 | 2,388,067 |
| Requested bytes | 106,314,384 | 96,146,360 | 119,064,576 | 107,414,088 |
| Retain/release pairs | 4,782,671 | 4,602,225 | 4,759,285 | 4,453,468 |
| Median wall time (ms) | 176.75 | 167.81 | 167.40 | 161.22 |
| p95 wall time (ms) | 213.98 | 187.76 | 186.19 | 184.88 |
| Executable text (bytes) | 2,272,064 | 2,178,144 | 1,849,635 | 1,763,075 |

For timing I used uninstrumented binaries on Linux x86-64 pinned to one logical CPU in the orb. After four warm-up pairs, I alternated order for 30 pairs per backend. The median within-pair time reduction was 5.06% for Zig-generated `front` and 4.07% for self-hosted `front`. The trials won 29 and 26 pairs respectively. These are process times for serial parsing, not compiler build times. Token and tree dumps matched for both trials. The two self-hosted binaries also emitted byte-identical LLVM when compiling the unchanged sources again.

### The closure savings overlap with capture transfer

For `front --llvm` compiled with Clang `-O2`, I wrapped `fl_make`, `fl_make2`, `fl_make3` and `fl_make4` at link time. I counted tag-zero boxes whose first field matched a `lambda` code address from `nm` in the non-PIE executable. This uses [the self-hosted layout](../compiler/src/llvm.fl#L617-L641), not Zig's variant layout. Immortal capture-free functions don't allocate. The separate glibc interposer counted requested `malloc` bytes, not peak memory. All four parser builds made 14,242 `realloc` calls, excluded above.

| Self-hosted lowering | Heap closure boxes | Bytes in closure boxes | All retain/release pairs |
| --- | ---: | ---: | ---: |
| Original | 200,610 | 12,262,568 | 4,759,285 |
| Standalone `result.try` | 15,302 | 612,080 | 4,453,468 |
| Plus managed `list.fold` reducers | 4,783 | 191,320 | 4,453,468 |

I also combined standalone `result.try` elimination with the earlier capture transfer experiment. It had the same 2,388,067 `malloc` calls and 4,453,468 pairs as elimination alone. The transfer helper saw **zero exclusive capturing calls** on this workload, down from 185,308. This explains the overlap. It doesn't rule out a benefit for dynamic closures elsewhere.

## One allocation per fold differs from one retain per item

After `result.try` elimination, [the fold in `expr.arms`](../compiler/src/expr.fl#L306-L310) accounted for 10,343 remaining closures and [the parser passed to `types.items`](../compiler/src/expr.fl#L370-L373) for 4,590. These are useful examples of a library reducer and a project helper, respectively.

The second self-hosted trial let [the existing fold worker](../compiler/src/fold.fl#L106-L132) pass managed reducer captures as explicit loop parameters. It removed 10,519 more allocations. The tree dump and regenerated LLVM still matched. It didn't reduce total reference counting. In a separate fold over 4,096 byte indices, adding `bytes.get_or` reads from two captured buffers, lifting saved one 48-byte box but left 8,192 per-item retain/release pairs. The generated loop copied both buffers for each direct call. Pair this work with [borrowed reader inference](borrow-inference.md) before relaxing the scalar restriction generally.

## Implementation order and acceptance checks

1. **Allow zero preceding maps for a resolved `flint/result.try` and an inline lambda.** In Zig use the terminal's input type when there is no map stage. In `front` reuse [the existing `chain`, `split` and `apply_once` functions](../compiler/src/fold.fl#L326-L400). Preserve longer chains. Keep normal specialization, capture checks and ownership insertion for the lifted body. Check a same-named project function and a callback factory with observable effects as negative controls.
2. **Check the semantic boundaries.** Test an effectful producer, an error that skips a trapping body, shadowing, a capture also used after the call, a returned closure and a callback that changes payload type. Include an error with a managed payload. Compare both interpreters and native backends, first-trap locations, bounded stack use, warm builds and bootstrap stages. The scratch trials don't establish all these properties.
3. **Measure the remaining closures.** Try `try_recover` and `option.then` against their actual bodies. For folds, compare empty, short and long lists with shared buffers. For project helpers such as `types.items`, specialize only a known target with a bounded number of worker versions. Preserve callback order and invocation count. Measure build time, code size, peak memory and per-element reference counts. Keep the closure for unknown or escaping callees, tasks and foreign callbacks unless separately proved safe.

The design follows [Wang and Nadathur](https://arxiv.org/abs/1509.03705) for explicit free variables and [Chen and Parreaux](https://arxiv.org/abs/2410.02232) for removing intermediate structures in a call-by-value language. [GHC's selective lambda lifting](https://ghc.gitlab.haskell.org/ghc/doc/users_guide/using-optimisation.html#ghc-flag-fstg-lift-lams) offers a practical caution: extra arguments and lost direct calls can outweigh saved allocations. Measure Flint's own calling conventions rather than copying GHC's argument limits.
