# LLVM choices for Flint 0.16.5

Flint keeps `-O2` and tells LLVM that `fl_tag` only reads memory and `fl_copy` returns its input. Those attributes cut front-end machine code by 2.2% on [the baseline](https://github.com/iainh/flint/commit/4d1a526fc6f4afe927f4d28f3d90bd713efd372f). None of the trials showed a clear parsing speedup.

## LLVM can discard unused reads, but it can’t identify immortal owners

The [release emitter](../src/llvm_backend.zig) marks tag reads, borrowed field and byte reads, and borrowed string equality `readonly nounwind willreturn`. LLVM can combine identical reads when nothing writes to memory between them. It can also discard unused reads because they always return. These helpers dereference integer handles, so `readnone` would be incorrect. Only `fl_bytes_from_string` gets `readnone nounwind willreturn` and a `returned` argument: [the conversion](../src/bytes.c) passes the same word through without reading its contents.

In a Clang 19.1.7 `-O2` probe, summing two identical `bytes.get_or` calls took one read. Discarding both a byte read and a string comparison left only the releases of the three arguments. The read attributes alone produced a byte-for-byte identical front-end object. A comparison followed by `fl_drop` still has a potentially observable write, even when the argument happens to be a literal.

The [ownership pass](../src/ir.zig) can prove more. Both backends store literals and fieldless constructors with an immutable reference count. A join inherits that property only when every input has it. Against the earlier 0.16.5 build, the combined changes reduced calls to `fl_drop` on 257 files from 5,479,170 to 3,280,002 in the serial profile. The x86-64 front-end object’s `.text` shrank from 132,674 to 130,962 bytes. Values of unknown origin still use the [runtime checks](../src/runtime.c#L59-L105).

## Most definitions don’t need an external name

The [release emitter](../src/llvm_backend.zig) sends one module to `clang --target=x86_64-linux-gnu -x ir -O2 -fPIC -c`. Except for specialized countdown bodies, it gives every function external linkage. Marking all definitions except `fl_main` `internal` left 113 text symbols in the front-end object, down from 493. Only one remained global. The linked executable shrank from 381,056 to 280,968 bytes.

| Independent change | Front `.text` (B) | Receipt (B) | Batch (B) | Parse self (ms) | Dense block (ms) |
|---|---:|---:|---:|---:|---:|
| Baseline | 130,754 | 573 | 1,066 | 14.36 | 119.07 |
| `-O3` | 132,930 | 573 | 1,066 | 14.35 | 118.86 |
| `dso_local` on definitions | 130,690 | 573 | 1,066 | 14.35 | 120.88 |
| Runtime attributes below | 127,842 | 557 | 1,050 | 14.31 | 117.38 |
| `internal` except `fl_main` | 104,072 | 371 | 778 | 14.31 | 118.31 |

[Local binding](https://llvm.org/docs/LangRef.html#runtime-preemption-specifiers) rules out interposition but still permits references by name from other objects. [Internal linkage](https://llvm.org/docs/LangRef.html#linkage-types) lets LLVM drop unused and fully inlined bodies. **Keeping only `fl_main` external would break C callers.** The [ARM64 ABI test](../tests/arm64.py#L38-L48) calls `fl_main_mix` from a separate object, and [library adapters](../src/exports.zig) also reference generated symbols. Flint needs to identify all such entry points before it can safely hide the rest. [Task dispatch](../src/task_abi.zig) passes a function address, which still works with internal linkage.

For the attribute trial, I added `readonly nounwind` to `fl_tag` and `returned` to the `fl_copy` argument. [The implementations](../src/runtime.c#L59-L125) and Clang’s optimized C IR agree: the tag reads memory and a successful retain returns its input. Retaining still updates reference counts, and `fl_field` can retain too. Don’t mark either pure. Flint already marks traps `cold noreturn` and the `fl_make` field buffer `nocapture readonly`. Treat [attributes](https://llvm.org/docs/LangRef.html#parameter-attributes) as ABI promises. An `i64` owner can alias other owners and carries no pointer-level `noalias` guarantee.

## Checked arithmetic already matches the other compilers

I compared optimized x86-64 Linux IR for [receipt tax](../examples/receipt/src/pricing.fl), a signed 64-bit product by 13 followed by division by 100 towards zero. All four checked versions used `llvm.smul.with.overflow.i64`, branched on overflow and used `sdiv` on success. All inferred the same return range, including Flint after `-S -emit-llvm`. The failure paths differ: only Flint reports the Flint source location and exits 70.

| Compiler and probe | What changed with the build mode |
|---|---|
| Zig 0.17.1 (bundled Clang 22.1.8), `build-obj -fllvm -mcpu=baseline -fPIC -femit-llvm-ir`, `@divTrunc(x * 13, 100)` | `-Osafe` checks. `-Ofast` emits `mul nsw`, which requires proof in Flint. Both export an alias to an internal `unnamed_addr` body. |
| rustc 1.101.0 (4fe83d837, LLVM 23.1.8), C ABI, `--emit=llvm-ir -C opt-level=3 -C panic=abort` | `-C overflow-checks=yes` checks. With checks off, as in [Cargo release](https://doc.rust-lang.org/cargo/reference/profiles.html#release), `mul` wraps. Rust marks the argument and result `noundef`. |
| [Debian Clang 23.1.9](https://apt.llvm.org/) (23 branch snapshot f0b172f3201d), `-O2 -fPIC -S -emit-llvm` | `__builtin_mul_overflow` with `__builtin_trap` checks. Ordinary signed C multiplication would allow LLVM to assume no overflow. Clang emits `noundef` and `local_unnamed_addr`. |

Flint already uses `nsw` where [range analysis](../src/ranges.zig) proves it safe. Copying unchecked release semantics would lose observable traps. Clang also inferred `local_unnamed_addr` for Flint tax without an emitter change.

## Vectorization needs visible loads, and LTO needs bitcode

`clang -###` confirmed both loop and straight-line (SLP) vectorization at [Clang `-O2`](https://clang.llvm.org/docs/CommandGuide/clang.html#cmdoption-O2) for IR input. Neither `-O2` nor `-O3` reported a successful vectorization in the three baseline modules (`-Rpass='(loop-vectorize|slp-vectorizer)'`). Internal linkage exposed one SLP store group in `front`.

As a control, I summed `n` contiguous unsigned 64-bit words with wrapping addition through a pointer and length. Rust and Clang emitted `<2 x i64>` loads and `llvm.vector.reduce.add`; Zig fast unrolled scalar loads. [Zig 0.17.1 source](https://ziglang.org/download/0.17.1/zig-0.17.1.tar.xz) (`src/zig_llvm.cpp:285–290,374–386`) selects O3 for safe and fast, enables SLP and disables automatic loop vectorization for [LLVM issue 186922](https://github.com/llvm/llvm-project/issues/186922). Flint’s [array get](../src/runtime.c#L170-L178) consumes an owner and boxes a result. This control isolates the vectorizers; it doesn’t measure equivalent Flint array work.

Zig defaults to no LTO (`src/Compilation/Config.zig:482–494`). Cargo release uses 16 codegen units and permits [local ThinLTO](https://doc.rust-lang.org/rustc/codegen-options/index.html#lto), with cross-crate LTO off. Flint already optimizes across Flint files. To inline through [separate native runtime objects](../build.zig), [LTO](https://llvm.org/docs/LinkTimeOptimization.html) would need compatible runtime bitcode and a supporting linker. Adding `-flto` to the IR command alone would change the object format without exposing those bodies. Profile runtime calls before changing [the link path](../src/compiler.zig#L237-L265).

## Reproduction and limits

I built with `zig build -Doptimize=fast` and intercepted `clang` on `PATH` during `flint build --release` in `compiler`, `examples/receipt` and `examples/batch`. I changed only the indicated flag or temporary IR, measured object `.text` with `size -A` and used Flint’s normal link. Each variant printed `tax=26 total=226` for 200, trapped on the maximum `Int` with status 70 and printed `taxes=26,13,-25,0` for batch input `200 100 -199 0` with one worker.

Times are launch-to-exit medians for `front --serial` on `compiler` and [100,000 statements](frontend.py#L46-L48), checking `ok=10` and `ok=1`. I pinned CPU 0 on a two-vCPU Intel Xeon Linux VM, discarded one warm-up and shuffled 20 rounds per input (Python seed 165). Replaying captured front-end IR through Clang alone for eight shuffled rounds after warm-up took 1.034 s at baseline, 1.023 s at O3 and 0.936 s with internal linkage. Ranges overlapped.

Keep [target selection](../src/target.zig) explicit and avoid `-march=native` for distributed builds. Static AArch64 musl receipt linked both ways (`.text` 572 → 388 bytes with internal linkage). I didn’t run ARM64, test libraries or check the Clang 15 minimum. Verify those before changing defaults, especially before adopting newer IR syntax.
