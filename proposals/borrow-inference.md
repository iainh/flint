# Automatic borrowing across Flint functions

**Proposal, implemented in 0.24 for release builds.** Each small reader gets a second version that borrows, and a call uses it only when the caller still needs the value. So a release never moves, and a reader can return an owned child as well as a scalar.

Infer which arguments a private function only reads. Start with direct calls that return scalars. Keep the existing owning convention when the compiler can't prove a borrow safe. Developers should be able to extract a helper without adding annotations or paying for a reference count update on every call.

Start with [field reads in the lexer](field-projection-borrowing.md) and [transfers from discarded records](field-transfer.md). Neither requires changing a function signature. Then extend the same reasoning across private byte readers. Defer borrowed return values, references stored in the heap and specialization by ownership mode until a profile shows what the simpler approach missed.

## A one-line helper costs one retain and release per byte

Both Flint compilers already borrow the input to a direct `bytes.get_or` when the loop needs the buffer again. Extracting the call into this function loses that optimization:

```flint
fn read(data: bytes.Bytes, i: Int) -> Int {
  bytes.get_or(data, i, -1)
}
```

I compared four versions of a byte sum in one tail-recursive loop. The loop selects a read by mode, adds its result to the accumulator and passes the same `data` into the next iteration. The checked versions match `bytes.get` and return the byte or −1. All four produced the same answer.

| Read over 4,096 bytes | Extra RC increments | Extra atomic decrements | Extra `malloc` calls |
| --- | ---: | ---: | ---: |
| Direct `bytes.get_or` | 0 | 0 | 0 |
| `read` helper above | 4,096 | 4,096 | 0 |
| Direct `case bytes.get` | 4,096 | 4,096 | 4,096 |
| Same `case` inside a helper | 4,096 | 4,096 | 4,096 |
| `read` with a hand-edited borrowed call in `front` LLVM | 0 | 0 | 0 |

**Borrowing and unboxing solve different problems.** `fl_copy` increments a reference count (RC). It doesn't copy the buffer. The checked read also constructs a `Result` that the caller immediately takes apart. Borrowing the input alone won't eliminate that allocation. Conversely, removing the box won't by itself make a helper borrow its input. Track both costs in the [runtime reduction proposal](reducing-c-runtime.md).

### How to repeat the comparison

Use a dynamically supplied string so the input isn't an immortal literal. Read `mode` and `text` with `args.all()`, parse the mode with `int.parse`, convert the text with `bytes.from_string` and print `total(data, bytes.length(data), 0, mode)`. Define `checked` as the expression in arm 2 with `i` in place of `i - 1`.

```flint
fn total(data: bytes.Bytes, i: Int, acc: Int, mode: Int) -> Int {
  case i {
    0 -> acc
    _ -> {
      let b = case mode {
        0 -> bytes.get_or(data, i - 1, -1)
        1 -> read(data, i - 1)
        2 -> case bytes.get(data, i - 1) { Ok(byte) -> byte Error(_) -> -1 }
        _ -> checked(data, i - 1)
      }
      total(data, i - 1, acc + b, mode)
    }
  }
}
```

On Linux x86-64, I linked the Zig-based compiler's release `program.o` and the self-hosted compiler's `front --llvm` output compiled with Clang `-O2` separately against the same instrumented runtime. In a private copy of [runtime.c](../src/runtime.c), count successful increments after the compare-and-exchange in `fl_copy` and actual fetch-sub operations in `release`. Skip immortal owners and the final exclusive free. Run serially. Count `malloc` independently with a glibc interposer. Subtract the empty-input run for the same mode: three increments, three decrements and nine `malloc` calls. Both compilers agreed on all four unmodified rows.

The 4,096-byte input was `abé` repeated 1,024 times. I also checked empty input, `a`, four repetitions of `abé` and 9,000 repetitions of `💾À!` against the sum of their UTF-8 bytes. The experimental LLVM variant passed the original input instead of an `fl_copy` result at the only call to `read` and removed the callee's matching `fl_drop`. The inline byte read stayed unchanged. The other three modes retained their counts. This tests one ownership transfer by hand. It doesn't implement inference or measure elapsed time.

## The same boundary appears in the self-hosted compiler

I relinked the release `compiler/build/program.o` with a serial runtime that counted the return address of each successful, non-inlined `fl_copy`. `front serial` in `compiler/` produced the same `ok=61` as the ordinary binary. The profile counted 4,782,671 increments and as many atomic decrements. The table groups selected sites by the symbol containing the return address. It doesn't attribute calls inside runtime helpers back to their Flint callers.

| Site | Increments | What to investigate |
| --- | ---: | --- |
| `fl_field` | 1,797,156 | How many projected children escape their parent? |
| `fl_take_field` | 463,475 | How often is the parent shared when transferring a child? |
| `lexer.word` | 410,883 | Three sites, each executed 136,961 times |
| `lexer.start` | 388,854 | 387,435 at the call to `bytes.skip_spaces` alone |

The [word scanner](../compiler/src/lexer.fl) provides three progressively harder cases:

```flint
let end = word_end(s, begin + 1)
let raw = spelling(s, begin, end)
Cursor(Token(word_kind(raw), raw, l, col, newline), s, end, l, col + (end - begin))
```

1. `word_end` calls `bytes.skip_ascii_word` and returns an integer. Disassembly shows a retain and release around the inlined scan. Unlike `read`, `word_end` is public. The private-function pilot won't change it. To reach this site later, inline before ownership analysis or give known direct callers a borrowed entry while keeping the public entry owning.
2. `spelling` returns an owned string derived from the input. It needs a read-only range operation that doesn't consume `s`. A managed result can be independent of its argument.
3. `word_kind` matches `raw` and returns a literal. Its result is managed but doesn't borrow from `raw`. The token still needs to own `raw`.

The last line transfers `s` into a cursor. Marking **all** of `word` as a reader would be wrong. Likewise, `skip_spaces` currently consumes its argument in [bytes.c](../src/bytes.c). It needs a genuinely borrowing operation or a Flint body built from borrowing operations. None of the profile totals is a forecast of removable increments.

## Borrow the token text but own the source buffer

A projection reads a field from a record, tuple or matched constructor. The important question is whether the field needs a lifetime of its own. Two projections in [lexer.next](../compiler/src/lexer.fl#L112-L120) account for 543,514 of the 1,797,156 increments in `fl_field`. They need different treatment:

```flint
Cursor(Token(_, ".", _, _, _), s, i, l, c) -> start(s, i, l, c, False, False, True)
Cursor(_, s, i, l, c) -> read(s, i, l, c)
```

| Field | Increments before | After | Why |
| --- | ---: | ---: | --- |
| Token text | 184,020 | 0 | The cursor still owns the token during the comparison, whether it matches or fails. |
| Source bytes `s` | 359,494 | 359,494 | The code releases the cursor before handing the bytes to the scanner. The scanner needs an owner. |

The Zig compiler's [Owned IR](../src/ir.zig#L675-L804) already distinguishes two kinds of borrow. `borrowFields` recognizes short local reads. Its verifier checks the immediate lender and disallows chains of local loans. `observations` runs later, just before LLVM emission. It follows a projection back to its outer owner through single-predecessor blocks. It can omit a retain and the matching drops together if the owner survives every path. A join, copy, return or consuming use blocks that optimization.

In `flint owned`, `lexer.next` projects the token, projects its text, drops the intermediate token, calls `fl_str_eq_borrow` and drops the text. The cursor survives both branches. The local pass stops at the intermediate drop. The later pass already borrows the token but treats **every call** as consuming the text. Disassembly confirmed a call to `fl_field`, then `fl_str_eq_borrow`, then `fl_drop`.

### One reader explains most of the measured saving

In a scratch copy of `observations`, I let arguments to the exact foreign target `fl_str_eq_borrow` pass through the call without cancelling their loans or marking them dead. I left the drop checks, field loads and runtime unchanged. I rebuilt the self-hosted compiler with that Zig compiler and compared it with the original Zig build on the same sources.

| `front serial` | Original | Equality experiment | Fewer |
| --- | ---: | ---: | ---: |
| All successful increments | 4,782,671 | 4,574,691 | 207,980 |
| Atomic decrements | 4,782,671 | 4,574,691 | 207,980 |
| Increments in `fl_field` | 1,797,156 | 1,589,176 | 207,980 |
| Increments in `fl_take_field` | 463,475 | 463,475 | 0 |

The token comparison accounts for 88.5% of the reduction. Both runs printed `ok=61`. With ordinary runtimes, `front tokens` and `front tree` produced byte-identical dumps across builds. This measures reference counting on one workload. It doesn't establish a speedup or prove safety for other programs.

To attribute the counts, link each release `program.o` against the counter runtime above with `-no-pie -Wl,--wrap=fl_field,--wrap=fl_take_field`. Before delegating to the real function, group calls by return address. Count only managed slots with non-immortal children. For `fl_take_field`, also exclude exclusive parents. Resolve the addresses with `nm -n` and inspect the calls with `objdump -d`. Use these unsynchronized counters only in serial mode. The original totals matched the independent `fl_copy` profile.

### Field syntax and matching should cost the same

I changed the byte-sum probe to pass `Packet(data: bytes.Bytes, meta: Int)` through the loop with `meta` set to 1. The next iteration needs `p`, so its lifetime already covers the read. Each cell counts extra retain/release pairs over 4,096 input bytes.

| Loop expression | Zig release | `front --llvm` | Hand-edited `front` LLVM |
| --- | ---: | ---: | ---: |
| `bytes.get_or(p.data, i - 1, -1)` | 0 | 4,096 | 0 |
| `case p { Packet(data, _) -> bytes.get_or(data, i - 1, -1) }` | 0 | 4,096 | 0 |
| `p.meta` | 0 | 0 | 0 |
| `p.meta + bytes.get_or(p.data, i - 1, -1)` | 0 | 4,096 | 0 |

The [self-hosted emitter](../compiler/src/llvm.fl#L464-L578) borrows fields during pattern tests. On success, `prepare` normally retains managed bindings unless `transfer` can take one direct field. For `p.data`, the retained value passes through a match result before the inline byte read. For the explicit pattern, the binding goes straight to the read. I used the original projected handle in both forms and removed its matching drop. All 60 combinations of five inputs, four modes and three binaries matched independent byte sums or lengths and the expected counts. This second experiment changes generated LLVM only.

### What to take from Morphic and Swift

[Morphic's tuple rule](https://github.com/morphic-lang/morphic/blob/da679c49a33655f2562c58d7d8314659b81dea0c/crates/morphic_backend/src/annot_modes.rs#L1230-L1246) propagates the result's requirements into just the selected range of resource slots. For a Flint heap record, the closer analogy is [Morphic's `box_get`](https://github.com/morphic-lang/morphic/blob/da679c49a33655f2562c58d7d8314659b81dea0c/crates/morphic_common/src/data/borrow_model.rs#L665-L678). The output uses the field's access mode. [RC insertion](https://github.com/morphic-lang/morphic/blob/da679c49a33655f2562c58d7d8314659b81dea0c/crates/morphic_backend/src/annot_rcs.rs#L822-L841) retains the owned parts of the result. The box continues to own its contents.

[Swift SIL's guaranteed values](https://github.com/swiftlang/swift/blob/main/docs/SIL/Ownership.md#guaranteed) suggest a simpler verifier rule. Treat every use of a borrowed field as a use of its base, recursively. For `cursor.token.text`, the cursor must remain live through the comparison even if the intermediate token has no further uses. When [syntax.text](../compiler/src/syntax.fl#L20-L27) returns that same field, the caller can keep it after the cursor dies. Borrow the token and give the returned string its own owner.

### Implement the narrow case first

1. In Zig, distinguish proven readers from consumers in `observations`. Share the classification with ownership insertion and verification. Check the lowered target, not a source name or an `@borrow` annotation. Keep the separate `raw_lines` representation checks conservative. Start with equality and test other built-ins individually.
2. In `front`, carry the root local and field path from the match to the read. Use [liveness after the entire expression](../compiler/src/live.fl#L176-L215), including later arguments. Skip both the binding copy and its cleanup only when the root is already live. Cover the single-success match produced by field syntax as well as explicit bindings. Check guard failure and success separately.
3. Keep [the existing runtime operations](../src/runtime.c#L243-L272). Borrow while the root lives. Retain an escaping child before releasing the root. If a dead parent gives up a single managed field, prefer `fl_take_field`: an exclusive parent transfers the slot, a shared parent retains the child. A child's reference count of one doesn't prove its parent is exclusive.

Reject an optimization if a branch drops the root early, two paths merge different lenders, a callback captures the child or a later argument consumes the root. Test two slots pointing to the same child, a failed guard followed by another arm and a successful arm returning the child. Never clear a sibling's ownership bit. Keep a large unused sibling and an update through an alias in the benchmark suite: extending the parent's lifetime can pin memory or defeat in-place updates. Neither experiment needed to delay a parent release.

## What Morphic infers

[Brandon et al., *Fully-Automatic Type Inference for Borrows with Lifetimes*](https://doi.org/10.1145/3798221) (OOPSLA 2026, §§2–6) compile a call-by-value functional language into a language with explicit ownership. A program that needs sharing gets reference counts automatically. The source programmer doesn't have to find a lifetime annotation that makes it compile.

| What a use needs | What happens at runtime |
| --- | --- |
| Read while a lender remains alive | Borrow the handle. No RC update. |
| Own the handle after its previous owner is finished | Move it. Responsibility for release moves too. |
| Own the handle while a previous owner is still needed | Duplicate ownership with an increment. Each owner must eventually move or release it. |

The important unit is a **resource occurrence**, not the whole source variable. A tuple can contain two differently used handles. A call can read one and consume the other. A lifetime records how far access must remain valid on each control-flow path. It can depend on how long the caller uses a returned value.

Consider a function that selects a string from a list. A caller comparing the string immediately can keep the list alive and read its child. A caller saving the string after discarding the list needs an independent owner. A single Boolean saying “this function reads its list” cannot describe both uses. Morphic relates argument and result lifetimes and can compile different ownership versions at different calls.

### Why there are two lifetime analyses

1. Give each reference-counted position fresh resource variables. Propagate potential uses backwards through expressions, branches and calls before choosing modes. Solve recursive function groups together until the summaries stabilize.
2. Solve constraints for borrowed and owned uses. A use that needs ownership requires an owning binding. A use escaping a locally owned lender can't simply borrow it. Prefer borrowing where constraints permit it.
3. Recompute precise lifetime obligations **after** choosing modes. The first approximation is useful for choosing modes but cannot safely place releases. A borrowed child can extend the lifetime of an otherwise dead parent.
4. Insert duplicates where a consuming use precedes the end of the owner's obligation. Move at a final consuming use. Release unused owners on the appropriate paths. Check the resulting ownership program independently.

The paper proves safety for well-typed programs in its target calculus. It doesn't prove that inference always succeeds or finds every possible duplicate-free solution. The proof doesn't cover Flint's foreign calls, tasks or runtime representation.

### Storage ownership differs from access ownership

A list cell may own its `String` field even when a reader borrows that field. Morphic assigns separate storage and access modes to nested resources. Changing how a read accesses the string must not change whether destroying the cell releases it. For Flint, leave [the runtime's ownership masks](../src/runtime.c) unchanged. Initially, keep all managed heap fields owning. Track the parent of a borrowed projection in compiler IR only.

Morphic also makes recursive structure explicit behind reference-counted boundaries and specializes higher-order calls using [lambda sets](https://doi.org/10.1145/3591260). That gives its analysis more precise callees than an arbitrary Flint closure. Unknown callback targets should retain Flint's current calling convention. A `@noescape` promise about the callback doesn't say how the callback uses its arguments.

### Where to read the implementation

The following links pin the public Morphic compiler source I inspected. The [published benchmark artifact](https://doi.org/10.5281/zenodo.16605090) is separate. I didn't reproduce its benchmark suite or establish that the two revisions match.

| Source | What to look for |
| --- | --- |
| [Backend pipeline](https://github.com/morphic-lang/morphic/blob/da679c49a33655f2562c58d7d8314659b81dea0c/crates/morphic_backend/src/lib.rs#L33-L105) | Flatten, guard recursive types, annotate modes and obligations, insert RC operations, check borrows, specialize RC operations and eliminate tail calls. |
| [Built-in signatures](https://github.com/morphic-lang/morphic/blob/da679c49a33655f2562c58d7d8314659b81dea0c/crates/morphic_common/src/data/borrow_model.rs#L664-L735) | `array_get` relates the result to element access. `array_push` needs an owner. `array_len` reads a stack-resident length. Flint's [array length](../src/runtime.c) reads heap memory, so Flint must keep its owner alive. |
| [Mode constraints](https://github.com/morphic-lang/morphic/blob/da679c49a33655f2562c58d7d8314659b81dea0c/crates/morphic_backend/src/annot_modes.rs#L1860-L1934) | `solve_scc` extracts signature constraints for a group of mutually recursive functions. |
| [Call specialization](https://github.com/morphic-lang/morphic/blob/da679c49a33655f2562c58d7d8314659b81dea0c/crates/morphic_backend/src/annot_obligations.rs#L111-L162) | Both the argument and the demanded result constrain the callee instance. |
| [Moves and duplicates](https://github.com/morphic-lang/morphic/blob/da679c49a33655f2562c58d7d8314659b81dea0c/crates/morphic_backend/src/annot_rcs.rs#L58-L111) | Compare each owned slot's obligation with the current path. Borrowed uses need neither operation. |
| [Borrow checker](https://github.com/morphic-lang/morphic/blob/da679c49a33655f2562c58d7d8314659b81dea0c/crates/morphic_backend/src/type_check_borrows.rs#L139-L378) | Inspect the annotated program separately from the code that inferred the modes. |

## Which results transfer to Flint?

In §§7–7.1 the authors report a 1.48× geometric mean speedup. Eleven of 13 benchmarks eliminated 75–100% of increments; two matched the baseline. Their comparison used a Perceus-style implementation without destructor-to-constructor reuse. Both RC configurations could update exclusive arrays in place. Morphic also stack-allocates many records, variants and closure environments that Flint may box. Flint already borrows some reads and reuses some allocations. **Do not apply the published speedup to Flint.**

The most useful counterexample is `unify`. About 6.4% of array mutations that could run in place under the baseline fell back to copying with borrow inference. Peak memory grew 2.5%. Keeping an owner alive can cost more than retaining a small child and dropping its parent. Measure bytes copied and peak memory alongside increments, especially for `array.set_or_keep`, writer appends and retained `BitArray` slices.

## A smaller first implementation for Flint

**Start with one internal calling convention per eligible function.** After type specialization and before inserting copies and drops, infer a read-only parameter mask for private, direct, non-recursive functions returning scalars. Start with `Bytes` and the existing borrowed byte reads. A parameter qualifies only if every path merely observes it or forwards it to another proven reader. Do not infer from a scalar return alone: a callee can consume an input and still return `Int`.

| Boundary | Required change |
| --- | --- |
| [Zig Owned IR](../src/ir.zig) | Extend `readTarget`'s all-arguments rule to individual parameter modes. The callee cannot drop, store or transfer a borrowed parameter. Verify calls against the inferred signature, including lender liveness. |
| [Self-hosted liveness](../compiler/src/live.fl) and [LLVM emission](../compiler/src/llvm.fl) | Share the mode decision between caller, callee and `front owned`. Check uses after the whole argument list. Add an ownership check after liveness; [Core type verification](../compiler/src/verify.fl) alone doesn't validate inserted releases. |
| [Native fragments](../src/native.zig) and [self-hosted builds](../compiler/src/build_cache.fl) | A borrowed word has the same bits but a different release obligation. Include the mode signature in dependency checks or invalidate affected callers and callees together. Rebuild after a body-only edit changes a mode. |

When the caller still needs the owner after the call, pass the existing handle. At last use, release it **after** the call. If this would break a tail call, keep the owning path or skip that function in the first pass. Never combine a borrowed caller with a consuming callee. Exclude functions also used as values unless every entry route agrees. Keep exported functions, C imports, task handoffs and indirect calls unchanged. Inference must not relax `@borrow`, `@scoped`, `@noescape` or placement checks.

Compare the result with simply inlining tiny readers. Inlining may be enough for `read`, but the lexer already shows a retain and release around an inlined scan. Test a larger multi-branch helper and a second wrapper as well. If ordinary simplification before ownership insertion closes the gap without code growth, prefer it.

### Tests that could disprove the design

| Case | Required outcome |
| --- | --- |
| Direct read, helper, nested helper | Identical checksums. No per-byte increments on the `get_or` path. Measure `Result` allocations separately. |
| `read(data, bytes.length(data) - 1)` at last use | The second argument cannot destroy the first argument's lender. Retain or reschedule the release safely. Evaluate arguments once, in order. |
| A branch stores the input, a second only reads it | Use the owning convention until both paths are proved safe. Check both branches. |
| Two arguments alias, one reads and one consumes | Secure the owner through the last read, including any in-place update by the consumer. Otherwise keep the copy. |
| A returned closure captures a field, or a worker receives it | Give the escaping value an owner. Keep scoped-handle rejection intact. |
| A long tail-recursive traversal or mutually recursive pair | Preserve bounded stack use. Don't strand a release after the tail call. |
| A small child outlives a large parent; an array updates after a read | Compare peak memory, copied bytes and successful in-place updates with the original compiler. |
| An edit changes a reader into a consumer without changing its Flint type | Warm and clean builds agree. Neither a stale drop nor a missing drop is acceptable. |

Run both compilers with the same positive and negative cases, including deliberately invalid ownership IR. Compare compiler self-parsing, a read-heavy lookup and an update-heavy snapshot workload. Collect timing without counters. Report compile time and code size as well as runtime, peak memory and RC traffic.

**Only expand if the profile warrants it.** After local projections and private readers, consider owned results independent of inputs. Add recursive-group summaries before attempting borrowed returns across functions. Specialize by mode only if different callers demonstrably need different ownership behaviour. No new source syntax is required for any of the first experiments.
