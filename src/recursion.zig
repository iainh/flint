//! Bounded recursive inlining (Heldmann et al., doi:10.1007/978-3-032-07612-0_23).
//! Re-emit the same verified body; only self-call destinations change. LLVM
//! inlines two levels, then encounters the original, unannotated function.
const m = @import("model.zig");
const tail = @import("tail.zig");

pub const levels = [_]struct { suffix: m.Str, next: m.Str }{
    .{ .suffix = "", .next = ".inline1" },
    .{ .suffix = ".inline1", .next = ".inline2" },
    .{ .suffix = ".inline2", .next = "" },
};

// Two calls in one block (not mutually exclusive alternatives) bound the
// expanded tree to seven bodies. Leave musttail and ownership alone.
pub fn eligible(f: m.Function, id: usize) bool {
    if (f.blocks.len > 8 or f.values.len > 24 or m.managed(f.result)) return false;
    for (f.values) |ty| if (m.managed(ty)) return false;
    var branch = false;
    var pair = false;
    for (f.blocks) |b| {
        if (b.term == .branch) branch = true;
        var calls: usize = 0;
        for (b.insts) |inst| switch (inst.op) {
            .constant, .neg, .binary => {},
            .call => |c| {
                if (c.target != .function or c.target.function != id or tail.isSelf(f, id, b, inst)) return false;
                calls += 1;
            },
            else => return false,
        };
        if (calls != 0) {
            if (pair or calls != 2) return false;
            pair = true;
        }
    }
    return branch and pair;
}
