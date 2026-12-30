//! A64 integer instructions (Arm ARM, Base Instructions). AAPCS64 §6:
//! x0–x7 pass arguments, x9 stages addresses, x10/x11 hold short-lived
//! values and x12 handles offsets outside an instruction's immediate range.
const std = @import("std");
const m = @import("model.zig");
const Fragment = @import("fragment.zig");
const Arm = @This();
pub const Reg = enum(u32) { x0, x1, x2, x3, x4, x5, x6, x7, x9 = 9, x10, x11, x12, fp = 29, sp = 31 };

obj: *Fragment,

pub fn word(a: Arm, bits: u32) !void {
    try a.obj.text().writeInt(u32, bits, .little);
}

pub fn imm(a: Arm, dest: Reg, value: u64) !void {
    if (~value <= 0xffff) return a.word(0x92800000 | (@as(u32, @intCast(~value)) << 5) | @backingInt(dest)); // movn
    // MOVZ clears the other halfwords; MOVK only replaces the selected one.
    inline for (0..4) |i| {
        const part: u32 = @as(u16, @truncate(value >> (16 * i)));
        if (i == 0 or part != 0) {
            const op: u32 = if (i == 0) 0xd2800000 else 0xf2800000;
            try a.word(op | (@as(u32, i) << 21) | (part << 5) | @backingInt(dest));
        }
    }
}

pub fn move(a: Arm, dst: Reg, src: Reg) !void {
    try a.word(0xaa0003e0 | (@backingInt(src) << 16) | @backingInt(dst));
}

pub fn memory(a: Arm, load: bool, reg: Reg, base: Reg, offset: i32) !void {
    const bits = (@as(u32, @intFromBool(load)) << 22) | (@backingInt(base) << 5) | @backingInt(reg);
    const d: u32 = @bitCast(offset);
    if (d < 4096 * 8) {
        try a.word(0xf9000000 | ((d / 8) << 10) | bits);
    } else if (offset >= -256 and offset < 0) {
        try a.word(0xf8000000 | ((d & 511) << 12) | bits);
    } else {
        try a.imm(.x12, @bitCast(@as(i64, offset)));
        try a.word(0xf82c6800 | bits);
    }
}

pub fn prologue(a: Arm, frame: usize) !void {
    // Keep in sync with the CFA rules in object.zig.
    try a.word(0xa9bf7bfd); // stp fp,lr,[sp,#-16]!
    try a.word(0x910003fd); // mov fp,sp
    if (frame < 4096) {
        if (frame != 0) try a.word(0xd10003ff | (@as(u32, @intCast(frame)) << 10));
    } else {
        try a.imm(.x12, frame);
        try a.word(0xcb2c63ff); // sub sp,sp,x12
    }
}

pub fn epilogue(a: Arm) !void {
    try a.word(0x910003bf); // mov sp,fp
    try a.word(0xa8c17bfd); // ldp fp,lr,[sp],#16
    try a.word(0xd65f03c0); // ret
}

pub fn patch(a: Arm, at: usize, target: usize) !void {
    const delta = @as(i64, @intCast(target)) - @as(i64, @intCast(at));
    const words = std.math.cast(i26, @divExact(delta, 4)) orelse return error.BranchOutOfRange;
    const displacement: u32 = @as(u26, @bitCast(words));
    std.mem.writeInt(u32, a.obj.text().buffered()[at..][0..4], 0x14000000 | displacement, .little);
}

pub fn address(a: Arm, dest: Reg, kind: Fragment.Kind, data: m.Str) !void {
    try a.obj.mark(kind, data);
    try a.move(dest, .x9);
}

pub fn trap(a: Arm, reason: m.Str) !void {
    try a.address(.x0, .path, "");
    try a.obj.mark(.line, "");
    try a.obj.mark(.column, "");
    try a.address(.x3, .constant, reason);
    try a.obj.call("fl_trap");
    try a.word(0xd4200000); // brk #0
}

const Cond = enum(u32) { eq = 0, ne = 1, vc = 7, ge = 10, lt = 11, gt = 12, le = 13 };

fn guard(a: Arm, ok: Cond, reason: m.Str) !void {
    const at = a.obj.text().end;
    try a.word(0);
    try a.trap(reason);
    const words: u32 = @intCast((a.obj.text().end - at) / 4);
    std.mem.writeInt(u32, a.obj.text().buffered()[at..][0..4], 0x54000000 | (words << 5) | @backingInt(ok), .little);
}

pub fn negate(a: Arm) !void {
    try a.word(0xeb0003e0); // negs x0,x0
    try a.guard(.vc, "integer overflow");
}

pub fn binary(a: Arm, op: m.Binary) !void {
    switch (op) {
        .add, .sub => {
            try a.word(if (op == .add) 0xab010000 else 0xeb010000); // adds/subs x0,x0,x1
            try a.guard(.vc, "integer overflow");
        },
        .mul => {
            try a.word(0x9b417c02); // smulh x2,x0,x1
            try a.word(0x9b017c00); // mul x0,x0,x1
            try a.word(0xeb80fc5f); // cmp x2,x0,asr #63
            try a.guard(.eq, "integer overflow");
        },
        .div, .rem => {
            // SDIV returns zero for a zero divisor. MSUB would instead
            // preserve the dividend, so clear it on that path.
            if (op == .div) {
                // Only MIN - 1 overflows. Test it only when the divisor is -1.
                try a.word(0xb100043f); // cmn x1,#1
                try a.word(0xfa410800); // ccmp x0,#1,#0,eq
                try a.guard(.vc, "integer overflow");
                try a.word(0x9ac10c00); // sdiv x0,x0,x1
            } else {
                // SDIV wraps MIN/-1, so MSUB still gives remainder zero.
                try a.word(0xf100003f); // cmp x1,#0
                try a.word(0x9a8003e0); // csel x0,xzr,x0,eq
                try a.word(0x9ac10c02); // sdiv x2,x0,x1
                try a.word(0x9b018040); // msub x0,x2,x1,x0
            }
        },
        else => {
            const cc: Cond = switch (op) {
                .eq => .eq,
                .ne => .ne,
                .lt => .lt,
                .le => .le,
                .gt => .gt,
                .ge => .ge,
                else => unreachable,
            };
            try a.word(0xeb01001f); // cmp x0,x1
            try a.word(0x9a9f07e0 | ((@backingInt(cc) ^ 1) << 12)); // cset x0,cc
        },
    }
}
