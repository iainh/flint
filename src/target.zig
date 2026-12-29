//! Flint's only output target. The embedded runtime and system linker must
//! match it. A different triple alone cannot retarget the AMD64 encoder,
//! relocations or unwind records (ROADMAP §0.6).
const arch = "x86_64";
const platform = "linux-gnu";

// Clang Cross Compilation and LLVM LangRef §Target Triple: Clang accepts
// the omitted vendor; spell it out in the IR module.
pub const name = arch ++ "-" ++ platform;
pub const clang_target_arg = "--target=" ++ name;
pub const llvm_triple = arch ++ "-unknown-" ++ platform;

// AMD64 psABI §§3.2.2–3.2.3, 4.1 and rt.h. Every Flint argument is one
// INTEGER eightbyte. Version the ownership convention even if widths and
// C prototypes stay unchanged.
pub const abi_id = name ++ ":sysv-lp64-word-v1";
pub const word_bytes = @sizeOf(i64);
pub const stack_alignment = 16;
pub const elf_machine = .X86_64;
