//! The host ABI selects the runtime and linker. Development instruction
//! selection depends on the CPU; object packing depends on the file format.
const builtin = @import("builtin");
pub const arm64 = builtin.cpu.arch == .aarch64;
pub const Target = enum {
    x86_64_linux_gnu,
    aarch64_linux_gnu,
    aarch64_linux_musl,

    pub const host: Target = if (builtin.os.tag != .linux) @compileError("Flint requires Linux") else switch (builtin.cpu.arch) {
        .x86_64 => .x86_64_linux_gnu,
        .aarch64 => .aarch64_linux_gnu,
        else => @compileError("Flint requires x86-64 or ARM64 Linux"),
    };

    pub fn name(self: Target) []const u8 {
        return switch (self) {
            .x86_64_linux_gnu => "x86_64-linux-gnu",
            .aarch64_linux_gnu => "aarch64-linux-gnu",
            .aarch64_linux_musl => "aarch64-linux-musl",
        };
    }

    // Clang Cross Compilation and LLVM LangRef §Target Triple: Clang accepts
    // the omitted vendor; spell it out in the IR module.
    pub fn clangArg(self: Target) []const u8 {
        return switch (self) {
            inline else => |t| comptime "--target=" ++ t.name(),
        };
    }

    pub fn triple(self: Target) []const u8 {
        return switch (self) {
            .x86_64_linux_gnu => "x86_64-unknown-linux-gnu",
            .aarch64_linux_gnu => "aarch64-unknown-linux-gnu",
            .aarch64_linux_musl => "aarch64-unknown-linux-musl",
        };
    }

    // AMD64 psABI §3.2.3, AAPCS64 §6.8 and rt.h: one 64-bit word per
    // argument. Version ownership even when the C prototypes stay unchanged.
    pub fn abiId(self: Target) []const u8 {
        return switch (self) {
            .x86_64_linux_gnu => comptime Target.x86_64_linux_gnu.name() ++ ":sysv-lp64-word-v3",
            inline .aarch64_linux_gnu, .aarch64_linux_musl => |t| comptime t.name() ++ ":aapcs64-lp64-word-v3",
        };
    }
};

// Clang Command Guide §Environment: CPATH and C_INCLUDE_PATH can shadow
// musl. Use identical search paths and predefined macros when reading a
// prototype and when compiling the adapter that calls it (DESIGN §13).
pub const musl_cc = [_][]const u8{
    "/usr/bin/env", "-u", "CPATH",   "-u",                             "C_INCLUDE_PATH",
    "zig",          "cc", "-target", Target.aarch64_linux_musl.name(), "-O2",
    "-I.",
};
pub const abi_id = Target.host.abiId();
pub const word_bytes = @sizeOf(i64);
pub const stack_alignment = 16;
