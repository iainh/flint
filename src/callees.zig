//! Copy a helper for the code that it is given to call. The copy calls that
//! code directly and takes the captures as arguments, so the closure needs no
//! box. Brandon et al. (doi:10.1145/3591260) specialize whole programs by the
//! functions that reach each parameter. Follow only a closure that the caller
//! itself builds. Each call passes its own captures: two closures from one
//! lambda can hold different values (Bergstrom et al.,
//! doi:10.1145/2692915.2628153).
//! Runs on verified Core in release builds. specialize.zig has already made
//! each closure a tagged box and each indirect call a dispatcher, so a tag
//! names the code. That also bounds the copies: a recursive helper can only
//! ask for as many as there are tags.
const std = @import("std");
const m = @import("model.zig");
const ir = @import("ir.zig");
const Pass = @import("joins.zig").Pass;

const A = std.mem.Allocator;
const V = m.Value;
const List = std.ArrayList;

// Instructions in a helper that is worth copying, and in all copies.
const limit = 60;
const growth = 400_000;

// What a dispatcher calls for one tag. Its arguments are captures and the
// dispatcher's own parameters.
const Arg = union(enum) { capture: u32, param: u32 };
const Arm = struct { target: u32, args: []const Arg, block: u32 };
// A closure whose code is visible. passed marks one that a copy received.
const Known = struct { ty: m.Ty, tag: u32, captures: []const V, passed: bool = false };
const Env = std.AutoHashMapUnmanaged(V, Known);

pub fn run(a: A, p: m.Program) !m.Program {
    var c = Callees{ .a = a, .p = p, .arms = try a.alloc([]const ?Arm, p.functions.len), .open = try a.alloc([]bool, p.functions.len) };
    defer c.work.deinit();
    c.code = try a.alloc([]const ?Arm, p.types.len);
    @memset(c.code, &.{});
    for (p.functions, c.arms) |f, *arms| {
        arms.* = &.{};
        if (!std.mem.startsWith(u8, f.symbol, ir.dispatcher)) continue;
        const ty = f.values[f.blocks[0].params[0]];
        const found = try a.alloc(?Arm, p.types[ty].variants.len);
        for (found, 0..) |*arm, tag| arm.* = try decode(a, f, @intCast(tag));
        arms.* = found;
        c.code[ty] = found;
    }
    for (p.functions, c.arms, c.open) |f, arms, *open| {
        open.* = try a.alloc(bool, f.blocks[0].params.len);
        for (f.blocks[0].params, open.*) |v, *x| x.* = arms.len == 0 and c.code[f.values[v]].len != 0;
    }
    c.settle();
    try c.functions.appendSlice(a, p.functions);
    try c.envs.appendNTimes(a, .empty, p.functions.len);
    // A copy joins the end of the list, where this loop reaches it.
    var id: usize = 0;
    while (id < c.functions.items.len) : (id += 1) {
        if (id >= c.arms.len or c.arms[id].len == 0) try c.rewrite(id);
    }
    try c.trim();
    return .{ .types = p.types, .functions = c.functions.items, .stage = p.stage };
}

// Run a dispatcher for one tag. Anything but tests, projections and one call
// whose result it returns gives no arm.
fn decode(a: A, f: m.Function, tag: u32) !?Arm {
    const Fact = union(enum) { int: i64, env, arg: Arg, result };
    const facts = try a.alloc(Fact, f.values.len);
    for (f.blocks[0].params, 0..) |v, i| facts[v] = if (i == 0) .env else .{ .arg = .{ .param = @intCast(i) } };
    var arm: ?Arm = null;
    var at: u32 = 0;
    while (true) {
        const b = f.blocks[at];
        for (b.insts) |i| facts[i.out.?] = switch (i.op) {
            .constant => |n| .{ .int = n },
            .tag => |v| if (facts[v] == .env) .{ .int = tag } else return null,
            .field => |x| if (facts[x.base] == .env and x.tag == tag) .{ .arg = .{ .capture = x.index } } else return null,
            .binary => |x| blk: {
                const l = facts[x.lhs];
                const r = facts[x.rhs];
                if (l != .int or r != .int or (x.op != .eq and x.op != .ne)) return null;
                break :blk .{ .int = @intFromBool((l.int == r.int) == (x.op == .eq)) };
            },
            .call => |x| blk: {
                if (arm != null or x.target != .function) return null;
                const args = try a.alloc(Arg, x.args.len);
                for (x.args, args) |v, *arg| arg.* = if (facts[v] == .arg) facts[v].arg else return null;
                arm = .{ .target = x.target.function, .args = args, .block = at };
                break :blk .result;
            },
            else => return null,
        };
        const next = switch (b.term) {
            .ret => |v| return if (facts[v] == .result) arm else null,
            .jump => |e| e,
            .branch => |x| if (facts[x.cond] != .int) return null else if (facts[x.cond].int != 0) x.yes else x.no,
            .unreachable_case => return null,
        };
        const moved = try a.alloc(Fact, next.args.len);
        for (next.args, moved) |v, *x| x.* = facts[v];
        for (f.blocks[next.block].params, moved) |v, x| facts[v] = x;
        at = next.block;
    }
}

const Callees = struct {
    a: A,
    p: m.Program,
    // By function for dispatchers, and by type for what they dispatch on.
    arms: [][]const ?Arm,
    code: [][]const ?Arm = &.{},
    // Parameters that a function only calls, or passes to another open one.
    open: [][]bool,
    functions: List(m.Function) = .empty,
    envs: List(Env) = .empty,
    copies: std.StringHashMapUnmanaged(u32) = .empty,
    left: usize = growth,
    // One function's rewriting.
    work: std.heap.ArenaAllocator = .init(std.heap.page_allocator),

    // Start from every closure parameter and remove the ones that some use
    // holds, until helpers that pass callbacks to each other agree.
    fn settle(c: *Callees) void {
        var changed = true;
        while (changed) {
            changed = false;
            for (c.p.functions, c.open) |f, open| {
                if (std.mem.findScalar(bool, open, true) == null) continue;
                const params = f.blocks[0].params;
                for (f.blocks) |*b| {
                    for (b.insts) |i| {
                        var two: [2]V = undefined;
                        for (Pass.operands(i, &two), 0..) |v, n| {
                            if (i.op == .call and i.op.call.target == .function) {
                                const target = i.op.call.target.function;
                                if (c.open[target][n] or (n == 0 and c.arms[target].len != 0)) continue;
                            }
                            changed = close(params, open, v) or changed;
                        }
                    }
                    if (b.term == .ret) changed = close(params, open, b.term.ret) or changed;
                    for (ir.edges(b.term)) |maybe| if (maybe) |e| for (e.args) |v| {
                        changed = close(params, open, v) or changed;
                    };
                }
            }
        }
    }

    fn close(params: []const V, open: []bool, v: V) bool {
        const at = std.mem.findScalar(V, params, v) orelse return false;
        defer open[at] = false;
        return open[at];
    }

    fn rewrite(c: *Callees, id: usize) !void {
        const a = c.a;
        const f = c.functions.items[id];
        var env = c.envs.items[id];
        for (f.blocks) |b| for (b.insts) |i| {
            if (i.op != .make) continue;
            const ty = f.values[i.out.?];
            const tag = i.op.make.tag;
            // A dispatcher that can suspend boxes the result of an arm that
            // can't. Keep the closure for a call that needs such a step.
            if (c.code[ty].len == 0 or c.code[ty][tag] == null) continue;
            try env.put(a, i.out.?, .{ .ty = ty, .tag = tag, .captures = i.op.make.args });
        };
        if (env.count() == 0) return;
        var changed = id >= c.p.functions.len;
        _ = c.work.reset(.retain_capacity);
        const w = c.work.allocator();
        var pass = Pass{ .a = w, .tmp = w, .types = c.p.types };
        try pass.values.appendSlice(w, f.values);
        try pass.blocks.appendSlice(w, f.blocks);
        for (pass.blocks.items) |*b| {
            const insts = try w.dupe(m.Inst, b.insts);
            for (insts) |*i| if (i.op == .call and i.op.call.target == .function) {
                changed = try c.direct(&env, i) or changed;
            };
            b.insts = insts;
        }
        if (!changed) return;
        // A closure that nothing else uses disappears here.
        const out = &c.functions.items[id];
        try pass.compact(out);
        out.* = try ir.copy(a, out.*);
    }

    fn direct(c: *Callees, env: *const Env, i: *m.Inst) !bool {
        const a = c.a;
        var target = i.op.call.target.function;
        var args = i.op.call.args;
        var changed = false;
        // The code that a dispatcher runs can be a dispatcher's wrapper.
        while (c.arms[target].len != 0) {
            const k = env.get(args[0]) orelse break;
            const arm = c.arms[target][k.tag].?;
            const out = try a.alloc(V, arm.args.len);
            for (arm.args, out) |x, *v| v.* = switch (x) {
                .capture => |n| k.captures[n],
                .param => |n| args[n],
            };
            target = arm.target;
            args = out;
            changed = true;
        }
        var found = false;
        var passed = false;
        for (args, c.open[target]) |v, open| if (open) if (env.get(v)) |k| {
            found = true;
            passed = passed or k.passed;
        };
        if (found) if (try c.copy(target, args, env, passed)) |id| {
            var out: List(V) = .empty;
            for (args, c.open[target]) |v, open| {
                const k = if (open) env.get(v) else null;
                if (k) |x| try out.appendSlice(a, x.captures) else try out.append(a, v);
            }
            target = id;
            args = out.items;
            changed = true;
        };
        if (changed) i.op.call = .{ .target = .{ .function = target }, .args = args };
        return changed;
    }

    // A dispatcher never sees a closure that no function builds any more. Its
    // arm would still keep the code, and all that the code calls.
    fn trim(c: *Callees) !void {
        const a = c.a;
        const made = try a.alloc([]bool, c.p.types.len);
        for (c.p.types, made) |t, *tags| {
            tags.* = try a.alloc(bool, t.variants.len);
            @memset(tags.*, false);
        }
        for (c.functions.items) |f| for (f.blocks) |b| for (b.insts) |i| {
            if (i.op == .make) made[f.values[i.out.?]][i.op.make.tag] = true;
        };
        for (c.arms, c.functions.items[0..c.arms.len]) |arms, *f| {
            if (arms.len == 0) continue;
            const tags = made[f.values[f.blocks[0].params[0]]];
            var pass = Pass{ .a = a, .tmp = a, .types = c.p.types };
            try pass.values.appendSlice(a, f.values);
            try pass.blocks.appendSlice(a, f.blocks);
            var changed = false;
            for (arms, tags) |maybe, used| if (maybe) |arm| {
                if (used) continue;
                const b = &pass.blocks.items[arm.block];
                b.insts = &.{};
                b.term = .unreachable_case;
                changed = true;
            };
            if (changed) try pass.compact(f);
        }
    }

    fn copy(c: *Callees, target: u32, args: []const V, env: *const Env, passed: bool) !?u32 {
        const a = c.a;
        var f = c.p.functions[target];
        var key: std.Io.Writer.Allocating = .init(a);
        try key.writer.print("{d}", .{target});
        for (args, c.open[target]) |v, open| {
            const k = if (open) env.get(v) else null;
            if (k) |x| try key.writer.print(" {d}", .{x.tag}) else try key.writer.writeAll(" -");
        }
        if (c.copies.get(key.written())) |id| return id;
        var size: usize = 0;
        for (f.blocks) |b| size += b.insts.len;
        // A copy can't forward a closure that it no longer has.
        if (!passed and (size > limit or size > c.left)) return null;
        c.left -|= size;
        const id: u32 = @intCast(c.functions.items.len);
        var values: List(m.Ty) = .empty;
        try values.appendSlice(a, f.values);
        var params: List(V) = .empty;
        var inner: Env = .empty;
        for (args, c.open[target], f.blocks[0].params) |v, open, param| {
            const k = (if (open) env.get(v) else null) orelse {
                try params.append(a, param);
                continue;
            };
            const captures = try a.alloc(V, k.captures.len);
            for (captures, c.p.types[k.ty].variants[k.tag]) |*x, ty| {
                x.* = @intCast(values.items.len);
                try values.append(a, ty);
            }
            try params.appendSlice(a, captures);
            try inner.put(a, param, .{ .ty = k.ty, .tag = k.tag, .captures = captures, .passed = true });
        }
        const blocks = try a.dupe(m.Block, f.blocks);
        blocks[0].params = params.items;
        f.symbol = try std.fmt.allocPrint(a, "{s}.with{d}", .{ f.symbol, id });
        f.public = false;
        f.values = values.items;
        f.blocks = blocks;
        try c.copies.put(a, key.written(), id);
        try c.functions.append(a, f);
        try c.envs.append(a, inner);
        return id;
    }
};
