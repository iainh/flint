//! Borrowed parameters for private calls. A function that only reads a
//! parameter gets a second entry that leaves the reference with its caller.
//! ir.zig calls it where the caller still needs the value afterwards, so no
//! release moves and a last use can still hand over its fields. Ullrich and
//! de Moura (doi:10.1145/3412932.3412935 §4) infer one mode per parameter;
//! Brandon et al. (doi:10.1145/3798221) show why calls need different ones.
//! Runs on verified Core in release builds. Cached machine code keeps the
//! owning convention, because an edit to a callee could change its modes.
const std = @import("std");
const m = @import("model.zig");
const ir = @import("ir.zig");

// A second copy must cost less than the count updates it saves.
const limit = 60;

pub fn run(a: std.mem.Allocator, p: m.Program) !m.Program {
    var functions: std.ArrayList(m.Function) = .empty;
    try functions.appendSlice(a, p.functions);
    for (functions.items) |*f| try ir.simplify(a, p.types, f);
    const q = m.Program{ .types = p.types, .functions = functions.items, .stage = p.stage };
    const modes = try a.alloc([]bool, functions.items.len);
    for (q.functions, modes) |f, *mode| {
        var size: usize = 0;
        // Constants become operands.
        for (f.blocks) |b| for (b.insts) |i| {
            size += @intFromBool(i.op != .constant);
        };
        // A closure's caller often calls it again.
        const small = size <= limit or std.mem.startsWith(u8, f.symbol, ir.dispatcher);
        mode.* = try a.alloc(bool, f.blocks[0].params.len);
        for (f.blocks[0].params, mode.*) |v, *x| x.* = small and m.managed(f.values[v]);
    }
    // Start from every parameter and remove the ones that some use consumes,
    // until the recursive calls agree.
    var changed = true;
    while (changed) {
        changed = false;
        for (q.functions, 0..) |f, id| {
            if (std.mem.findScalar(bool, modes[id], true) == null) continue;
            for (f.blocks) |b| {
                for (b.insts) |i| switch (i.op) {
                    .call => |x| {
                        if (ir.readTarget(q, x.target) != null) continue;
                        if (x.target != .function) {
                            for (x.args) |v| changed = drop(f, modes[id], v) or changed;
                            continue;
                        }
                        const callee = modes[x.target.function];
                        // Nothing may run after a tail call. Lend all that it
                        // borrows, or the release of the rest would follow it.
                        const last = @import("tail.zig").isSelf(f, x.target.function, b, i);
                        const split = last and for (x.args, callee) |v, lent| {
                            if (lent and !reads(f, modes[id], v)) break true;
                        } else false;
                        for (x.args, callee) |v, lent| {
                            if (!lent or split) changed = drop(f, modes[id], v) or changed;
                        }
                    },
                    .make => |x| for (x.args) |v| {
                        changed = drop(f, modes[id], v) or changed;
                    },
                    else => {},
                };
                if (b.term == .ret) changed = drop(f, modes[id], b.term.ret) or changed;
                for (ir.edges(b.term)) |maybe| if (maybe) |e| for (e.args) |v| {
                    changed = drop(f, modes[id], v) or changed;
                };
            }
        }
    }
    const count = functions.items.len;
    for (0..count) |id| {
        if (std.mem.findScalar(bool, modes[id], true) == null) continue;
        var copy = functions.items[id];
        functions.items[id].reader = @intCast(functions.items.len);
        copy.symbol = try std.fmt.allocPrint(a, "{s}.borrow", .{copy.symbol});
        copy.public = false;
        copy.borrowed = modes[id];
        try functions.append(a, copy);
    }
    return .{ .types = p.types, .functions = functions.items, .stage = p.stage };
}

fn reads(f: m.Function, mode: []const bool, v: m.Value) bool {
    return if (std.mem.findScalar(m.Value, f.blocks[0].params, v)) |i| mode[i] else false;
}

fn drop(f: m.Function, mode: []bool, v: m.Value) bool {
    if (!reads(f, mode, v)) return false;
    mode[std.mem.findScalar(m.Value, f.blocks[0].params, v).?] = false;
    return true;
}
