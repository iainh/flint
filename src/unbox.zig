//! Results in registers. Baker-Finch et al., Constructed Product Result
//! Analysis for Haskell (doi:10.1017/S0956796803004751), return the fields of
//! a fresh box to callers that only take it apart. Do so for Result, whose
//! constructors both hold one field: return the tag and that field. Every other
//! use calls the boxed version. As in the paper, that one only wraps the result,
//! unless a path returns an existing box, which wrapping would allocate again.
//! Runs on Owned IR in release builds, after its verification, and leaves every
//! copy and release where it was.
const std = @import("std");
const m = @import("model.zig");
const ir = @import("ir.zig");
const Pass = @import("joins.zig").Pass;

const A = std.mem.Allocator;
const V = m.Value;

// Takes over a box and returns its halves.
pub const open = "fl_pair_open";
// Builds the box again.
pub const close = "fl_pair_close";

pub fn halves(p: m.Program, ty: m.Ty) ?[2]m.Ty {
    const t = p.types[ty];
    if (!std.mem.eql(u8, t.name, "Result") or t.variants.len != 2) return null;
    for (t.variants) |fields| if (fields.len != 1) return null;
    return .{ t.variants[0][0], t.variants[1][0] };
}

pub fn run(a: A, p: m.Program) !m.Program {
    std.debug.assert(p.stage == .owned);
    const count = p.functions.len;
    const pair = try a.alloc(bool, count);
    const kept = try a.alloc(bool, count);
    const calls = try a.alloc([]const u32, count);
    var work = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer work.deinit();
    const w = work.allocator();
    for (p.functions, pair, kept, calls) |f, *x, *k, *called| {
        _ = work.reset(.retain_capacity);
        x.* = false;
        k.* = false;
        called.* = &.{};
        if (halves(p, f.result) == null or std.mem.eql(u8, f.symbol, "fl_main")) continue;
        var walk = try Walk.init(w, f);
        try walk.returns(null);
        x.* = walk.fresh or walk.called.items.len != 0;
        k.* = walk.kept;
        called.* = try a.dupe(u32, walk.called.items);
    }
    // Opening the box after a call would end a chain of tail calls, so drop
    // a function that returns what a boxed one does, until all agree.
    var changed = true;
    while (changed) {
        changed = false;
        for (pair, kept, calls) |*x, *k, called| if (x.*) for (called) |id| {
            if (!pair[id]) {
                x.* = false;
                changed = true;
                break;
            }
            if (kept[id] and !k.*) {
                k.* = true;
                changed = true;
            }
        };
    }
    var functions: std.ArrayList(m.Function) = .empty;
    try functions.appendSlice(a, p.functions);
    var next: u32 = @intCast(count);
    for (pair, functions.items) |x, *f| if (x) {
        f.pair = next;
        next += 1;
    };
    for (0..count) |id| if (pair[id]) {
        _ = work.reset(.retain_capacity);
        var walk = try Walk.init(w, functions.items[id]);
        try walk.returns(functions.items);
        var f = walk.f;
        f.values = walk.values.items;
        f.blocks = walk.blocks.items;
        f = try ir.copy(a, f);
        f.symbol = try std.fmt.allocPrint(a, "{s}.pair", .{f.symbol});
        f.public = false;
        f.paired = true;
        f.pair = null;
        try functions.append(a, f);
        if (!kept[id]) try wrap(a, &functions.items[id]);
    };
    for (functions.items) |*f| {
        const found = for (f.blocks) |b| {
            if (for (b.insts) |i| {
                if (pairOf(functions.items, i) != null) break true;
            } else false) break true;
        } else false;
        if (!found) continue;
        _ = work.reset(.retain_capacity);
        const apart = (try ir.observations(w, functions.items, f.*, try ir.order(w, f.*))).apart;
        const blocks = try a.dupe(m.Block, f.blocks);
        for (blocks) |*b| {
            const insts = try a.dupe(m.Inst, b.insts);
            for (insts) |*i| if (pairOf(functions.items, i.*)) |id| if (apart.isSet(i.out.?)) {
                i.op.call.target = .{ .function = id };
            };
            b.insts = insts;
        }
        f.blocks = blocks;
    }
    return .{ .types = p.types, .functions = functions.items, .stage = p.stage };
}

fn wrap(a: A, f: *m.Function) !void {
    const entry = f.blocks[0];
    const n: u32 = @intCast(entry.params.len);
    const values = try a.alloc(m.Ty, n + 2);
    const params = try a.alloc(V, n);
    for (entry.params, params, values[0..n], 0..) |v, *param, *ty, i| {
        param.* = @intCast(i);
        ty.* = f.values[v];
    }
    values[n] = f.result;
    values[n + 1] = f.result;
    f.values = values;
    f.blocks = try a.dupe(m.Block, &.{.{ .params = params, .loc = entry.loc, .term = .{ .ret = n + 1 }, .insts = try a.dupe(m.Inst, &.{
        .{ .loc = entry.loc, .out = n, .op = .{ .call = .{ .target = .{ .function = f.pair.? }, .args = params } } },
        .{ .loc = entry.loc, .out = n + 1, .op = .{ .call = .{ .target = .{ .foreign = close }, .args = try a.dupe(V, &.{n}) } } },
    }) }});
}

fn pairOf(functions: []const m.Function, i: m.Inst) ?u32 {
    return if (i.op == .call and i.op.call.target == .function) functions[i.op.call.target.function].pair else null;
}

// Follow the returned value back through the joins that only forward it.
const Walk = struct {
    a: A,
    f: m.Function,
    values: std.ArrayList(m.Ty) = .empty,
    blocks: std.ArrayList(m.Block) = .empty,
    uses: []u32,
    // The block and position of each parameter or instruction.
    where: []Where,
    fresh: bool = false,
    kept: bool = false,
    called: std.ArrayList(u32) = .empty,

    const Where = struct { block: u32, index: u32, param: bool };

    fn init(a: A, f: m.Function) !Walk {
        var w = Walk{ .a = a, .f = f, .uses = try a.alloc(u32, f.values.len), .where = try a.alloc(Where, f.values.len) };
        @memset(w.uses, 0);
        try w.values.appendSlice(a, f.values);
        for (f.blocks, 0..) |b, id| {
            for (b.params, 0..) |v, i| w.where[v] = .{ .block = @intCast(id), .index = @intCast(i), .param = true };
            for (b.insts, 0..) |i, n| {
                if (i.out) |v| w.where[v] = .{ .block = @intCast(id), .index = @intCast(n), .param = false };
                var two: [2]V = undefined;
                for (Pass.operands(i, &two)) |v| w.uses[v] += 1;
            }
            switch (b.term) {
                .ret => |v| w.uses[v] += 1,
                .branch => |x| w.uses[x.cond] += 1,
                else => {},
            }
            var copy = b;
            copy.insts = try a.dupe(m.Inst, b.insts);
            switch (copy.term) {
                .jump => |*e| e.args = try a.dupe(V, e.args),
                .branch => |*x| {
                    x.yes.args = try a.dupe(V, x.yes.args);
                    x.no.args = try a.dupe(V, x.no.args);
                },
                else => {},
            }
            for (ir.edges(copy.term)) |maybe| if (maybe) |e| for (e.args) |v| {
                w.uses[v] += 1;
            };
            try w.blocks.append(a, copy);
        }
        return w;
    }

    // Given the functions, turn each returned box into its halves. Without
    // them, only note what the paths return.
    fn returns(w: *Walk, functions: ?[]const m.Function) !void {
        for (0..w.f.blocks.len) |id| {
            const b = &w.blocks.items[id];
            if (b.term != .ret) continue;
            if (try w.value(b.term.ret, functions)) continue;
            w.kept = true;
            if (functions != null) b.term.ret = try w.opened(@intCast(id), b.loc, b.term.ret);
        }
    }

    // Whether the value can be a pair.
    fn value(w: *Walk, v: V, functions: ?[]const m.Function) std.mem.Allocator.Error!bool {
        if (w.uses[v] != 1) return false;
        const at = w.where[v];
        if (at.param) {
            if (at.block == 0) return false;
            for (0..w.f.blocks.len) |id| try w.edges(@intCast(id), at, functions);
            return true;
        }
        const i = &@constCast(w.blocks.items[at.block].insts)[at.index];
        switch (i.op) {
            .make => |x| {
                if (x.args.len != 1) return false;
                w.fresh = true;
                return true;
            },
            .call => |x| {
                if (x.target != .function) return false;
                if (functions) |fs| i.op.call.target = .{ .function = fs[x.target.function].pair.? } else try w.called.append(w.a, x.target.function);
                return true;
            },
            else => return false,
        }
    }

    fn edges(w: *Walk, id: u32, to: Where, functions: ?[]const m.Function) std.mem.Allocator.Error!void {
        for (0..2) |side| {
            const e = ir.edges(w.blocks.items[id].term)[side] orelse continue;
            if (e.block != to.block) continue;
            if (try w.value(e.args[to.index], functions)) continue;
            w.kept = true;
            if (functions == null) continue;
            const loc = w.blocks.items[id].loc;
            if (w.blocks.items[id].term == .jump) {
                @constCast(e.args)[to.index] = try w.opened(id, loc, e.args[to.index]);
                continue;
            }
            // The other side of the branch still needs the box.
            const bridge: u32 = @intCast(w.blocks.items.len);
            try w.blocks.append(w.a, .{ .loc = loc, .insts = &.{}, .term = .{ .jump = e } });
            @constCast(e.args)[to.index] = try w.opened(bridge, loc, e.args[to.index]);
            const x = &w.blocks.items[id].term.branch;
            (if (side == 0) &x.yes else &x.no).* = .{ .block = bridge };
        }
    }

    fn opened(w: *Walk, id: u32, loc: m.Loc, v: V) !V {
        const out: V = @intCast(w.values.items.len);
        try w.values.append(w.a, w.values.items[v]);
        const b = &w.blocks.items[id];
        b.insts = try std.mem.concat(w.a, m.Inst, &.{ b.insts, &.{.{ .loc = loc, .out = out, .op = .{ .call = .{ .target = .{ .foreign = open }, .args = try w.a.dupe(V, &.{v}) } } }} });
        return out;
    }
};
