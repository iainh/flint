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
const joins = @import("joins.zig");

// A second copy must cost less than the count updates it saves. A String or
// Bytes needs none: it has no fields to hand over, so the owning version can
// call the reader and release the buffer afterwards.
const limit = 60;

// A String and its Bytes share one box (rt.h), so the conversion only gives
// it another type. Use one type for both and one name for the box, and the
// reads of either need a single owner. GHC keeps such a cast out of the way
// of its optimizer too: Breitner et al., Safe Zero-cost Coercions,
// doi:10.1145/2628136.2628141.
fn share(a: std.mem.Allocator, p: m.Program, f: *m.Function) !void {
    const values = try a.dupe(m.Ty, f.values);
    for (values) |*ty| ty.* = merged(p, ty.*);
    f.values = values;
    f.result = merged(p, f.result);
    const names = try a.alloc(m.Value, values.len);
    for (names, 0..) |*v, i| v.* = @intCast(i);
    var pass = joins.Pass{ .a = a, .tmp = a, .types = p.types };
    try pass.values.appendSlice(a, values);
    try pass.blocks.appendSlice(a, f.blocks);
    var found = false;
    for (try ir.order(a, f.*)) |id| {
        const b = &pass.blocks.items[id];
        var kept: std.ArrayList(m.Inst) = .empty;
        for (b.insts) |i| {
            if (i.op == .call and cast(p, i.op.call.target)) {
                names[i.out.?] = names[i.op.call.args[0]];
                found = true;
            } else try kept.append(a, .{ .loc = i.loc, .out = i.out, .op = try joins.rename(a, names, i.op) });
        }
        b.insts = kept.items;
        try joins.renameTerm(a, names, &b.term);
    }
    if (found) try pass.compact(f);
}

fn merged(p: m.Program, ty: m.Ty) m.Ty {
    return if (std.mem.eql(u8, p.types[ty].name, "flint/bytes.Bytes")) m.string else ty;
}

fn cast(p: m.Program, target: m.Target) bool {
    return ir.isForeign(p, target, "fl_bytes_from_string") or ir.isForeign(p, target, "fl_bytes_text");
}

pub fn run(a: std.mem.Allocator, p: m.Program) !m.Program {
    const types = try ir.copyTypes(a, p.types);
    for (types) |t| for (t.variants) |fields| for (@constCast(fields)) |*ty| {
        ty.* = merged(p, ty.*);
    };
    var functions: std.ArrayList(m.Function) = .empty;
    try functions.appendSlice(a, p.functions);
    var work = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer work.deinit();
    for (functions.items) |*f| {
        _ = work.reset(.retain_capacity);
        try share(work.allocator(), p, f);
        try ir.simplify(work.allocator(), types, f);
        f.* = try ir.copy(a, f.*);
    }
    const q = m.Program{ .types = types, .functions = functions.items, .stage = p.stage };
    const modes = try a.alloc([]bool, functions.items.len);
    const copied = try a.alloc(bool, functions.items.len);
    for (q.functions, modes, copied) |f, *mode, *small| {
        var size: usize = 0;
        // Constants become operands.
        for (f.blocks) |b| for (b.insts) |i| {
            size += @intFromBool(i.op != .constant);
        };
        // A closure's caller often calls it again.
        small.* = size <= limit or std.mem.startsWith(u8, f.symbol, ir.dispatcher);
        mode.* = try a.alloc(bool, f.blocks[0].params.len);
        for (f.blocks[0].params, mode.*) |v, *x| x.* = m.managed(f.values[v]) and (small.* or f.values[v] == m.string);
    }
    // Start from every parameter and remove the ones that some use consumes,
    // until the recursive calls agree.
    const from = try a.alloc([]?usize, functions.items.len);
    for (q.functions, from) |f, *x| x.* = try ir.lenders(a, f, try ir.order(a, f));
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
                        // The caller also keeps what it reads out of a loan.
                        const last = @import("tail.zig").isSelf(f, x.target.function, b, i);
                        const split = last and for (x.args, callee) |v, lent| {
                            if (lent and !(if (from[id][v]) |k| modes[id][k] else false)) break true;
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
        const reader: u32 = @intCast(functions.items.len);
        functions.items[id].reader = reader;
        if (!copied[id]) try wrap(a, &functions.items[id], reader);
        copy.symbol = try std.fmt.allocPrint(a, "{s}.borrow", .{copy.symbol});
        copy.public = false;
        copy.borrowed = modes[id];
        try functions.append(a, copy);
    }
    return .{ .types = types, .functions = functions.items, .stage = p.stage };
}

fn wrap(a: std.mem.Allocator, f: *m.Function, reader: u32) !void {
    const entry = f.blocks[0];
    const n: u32 = @intCast(entry.params.len);
    const values = try a.alloc(m.Ty, n + 1);
    const params = try a.alloc(m.Value, n);
    for (entry.params, params, values[0..n], 0..) |v, *param, *ty, i| {
        param.* = @intCast(i);
        ty.* = f.values[v];
    }
    values[n] = f.result;
    f.values = values;
    f.blocks = try a.dupe(m.Block, &.{.{ .params = params, .loc = entry.loc, .term = .{ .ret = n }, .insts = try a.dupe(m.Inst, &.{
        .{ .loc = entry.loc, .out = n, .op = .{ .call = .{ .target = .{ .function = reader }, .args = params } } },
    }) }});
}

fn reads(f: m.Function, mode: []const bool, v: m.Value) bool {
    return if (std.mem.findScalar(m.Value, f.blocks[0].params, v)) |i| mode[i] else false;
}

fn drop(f: m.Function, mode: []bool, v: m.Value) bool {
    if (!reads(f, mode, v)) return false;
    mode[std.mem.findScalar(m.Value, f.blocks[0].params, v).?] = false;
    return true;
}
