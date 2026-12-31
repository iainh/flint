//! Countdown producers consumed by a specialized list.fold. The original
//! worker remains available for negative counts (including checked underflow).
const std = @import("std");
const m = @import("model.zig");
const Str = m.Str;
const Expr = *const m.Expr;
const fmt = std.fmt.allocPrint;

const Shape = struct { slot: usize, counter: Str, recur: Expr, head: Expr, element: Str, stream: bool };

fn named(e: Expr, name: Str) bool {
    return e.data == .name and std.mem.eql(u8, e.data.name, name);
}

fn single(e: Expr) Expr {
    if (e.data == .block and e.data.block.len == 1 and e.data.block[0].binding == null) return e.data.block[0].value;
    return e;
}

// No dependency on the accumulating list, even through an argument to
// another function. Don't chase binders, aliases or captured environments.
fn closed(e: Expr, counter: Str) bool {
    switch (e.data) {
        .int, .float, .string => return true,
        .name => return named(e, counter) or named(e, "True") or named(e, "False"),
        .binary => |x| return closed(x.lhs, counter) and closed(x.rhs, counter),
        .neg => |x| return closed(x, counter),
        .call => |x| {
            for (x.args) |arg| if (!closed(arg, counter)) return false;
            return true;
        },
        .block => |xs| {
            for (xs) |s| if (s.binding != null or !closed(s.value, counter)) return false;
            return true;
        },
        else => return false,
    }
}

pub fn recognize(f: m.FnDecl, items: Expr, element: Str) ?Shape {
    const body = single(f.body);
    if (body.data != .match) return null;
    const x = body.data.match;
    const slot: usize = if (named(x.value, f.params[0].name)) 0 else if (named(x.value, f.params[1].name)) 1 else return null;
    const counter = f.params[slot].name;
    const acc = f.params[1 - slot].name;
    const empty = items.data.call.args[1 - slot];
    if (empty.data != .call or !std.mem.eql(u8, empty.data.call.name, "List$Nil")) return null;
    if (x.arms.len != 2 or x.arms[0].pattern.data != .int or x.arms[0].pattern.data.int != 0 or !named(single(x.arms[0].body), acc)) return null;
    const other = x.arms[1].pattern.data;
    if (other != .name or !std.mem.eql(u8, other.name, "_")) return null;
    const recur = single(x.arms[1].body);
    if (recur.data != .call or recur.data.call.args.len != 2) return null;
    const dec = recur.data.call.args[slot];
    if (dec.data != .binary or dec.data.binary.op != .sub or !named(dec.data.binary.lhs, counter) or dec.data.binary.rhs.data != .int or dec.data.binary.rhs.data.int != 1) return null;
    const cons = recur.data.call.args[1 - slot];
    if (cons.data != .call or !std.mem.eql(u8, cons.data.call.name, "List$Cons") or !named(cons.data.call.args[1], acc)) return null;
    const head = cons.data.call.args[0];
    if (!closed(head, counter)) return null;
    const stream = bounds(head, counter) != null;
    if (!stream and !std.mem.eql(u8, element, "Int")) return null;
    return .{ .slot = slot, .counter = counter, .recur = recur, .head = head, .element = element, .stream = stream };
}

// Lumberhack (Chen & Parreaux), https://arxiv.org/abs/2410.02232 §2.3:
// moving evaluation across a strict consumer requires termination. In
// Flint it also requires no effects or traps. Bound every intermediate
// on 1..maxInt, not just the result of a final remainder.
const Range = struct { lo: i128, hi: i128 };
fn bounds(e: Expr, counter: Str) ?Range {
    if (named(e, counter)) return .{ .lo = 1, .hi = std.math.maxInt(i64) };
    if (named(e, "True") or named(e, "False")) return .{ .lo = 0, .hi = 1 };
    if (e.data == .int) return .{ .lo = e.data.int, .hi = e.data.int };
    if (single(e) != e) return bounds(single(e), counter);
    if (e.data == .neg) {
        const a = bounds(e.data.neg, counter) orelse return null;
        if (a.lo == std.math.minInt(i64)) return null;
        return .{ .lo = -a.hi, .hi = -a.lo };
    }
    if (e.data != .binary) return null;
    const x = e.data.binary;
    const a = bounds(x.lhs, counter) orelse return null;
    const b = bounds(x.rhs, counter) orelse return null;
    const r: Range = switch (x.op) {
        .lt, .le, .ge, .gt, .eq, .ne => .{ .lo = 0, .hi = 1 },
        .add => .{ .lo = a.lo + b.lo, .hi = a.hi + b.hi },
        .sub => .{ .lo = a.lo - b.hi, .hi = a.hi - b.lo },
        .mul => .{ .lo = @min(a.lo * b.lo, a.lo * b.hi, a.hi * b.lo, a.hi * b.hi), .hi = @max(a.lo * b.lo, a.lo * b.hi, a.hi * b.lo, a.hi * b.hi) },
        .rem => if (b.lo > 0) .{ .lo = if (a.lo < 0) 1 - b.hi else 0, .hi = b.hi - 1 } else return null,
        .div => if (b.lo > 0) .{ .lo = @min(a.lo, 0), .hi = @max(a.hi, 0) } else return null,
        else => return null,
    };
    return if (r.lo >= std.math.minInt(i64) and r.hi <= std.math.maxInt(i64)) r else null;
}

const Builder = struct {
    a: std.mem.Allocator,
    loc: m.Loc,
    output: *std.ArrayList(m.FnDecl),
    gen: Str,
    worker: Str,
    params: []m.Param,
    step: Expr,

    fn node(b: Builder, data: @FieldType(m.Expr, "data")) !Expr {
        const e = try b.a.create(m.Expr);
        e.* = .{ .loc = b.loc, .data = data };
        return e;
    }
    fn int(b: Builder, n: i64) !Expr {
        return b.node(.{ .int = n });
    }
    fn ref(b: Builder, name: Str) !Expr {
        return b.node(.{ .name = name });
    }
    fn binary(b: Builder, op: m.Operator, lhs: Expr, rhs: Expr) !Expr {
        return b.node(.{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs } });
    }
    fn call(b: Builder, name: Str, args: []const Expr) !Expr {
        return b.node(.{ .call = .{ .name = name, .args = try b.a.dupe(Expr, args) } });
    }
    fn pat(b: Builder, name: Str) m.Pattern {
        return .{ .loc = b.loc, .data = .{ .name = name } };
    }
    fn choose(b: Builder, cond: Expr, yes: Expr, no: Expr) !Expr {
        return b.node(.{ .match = .{ .value = cond, .arms = try b.a.dupe(m.Arm, &.{
            .{ .pattern = b.pat("True"), .body = yes }, .{ .pattern = b.pat("False"), .body = no },
        }) } });
    }
    fn define(b: Builder, name: Str, params: []const m.Param, result: m.TypeRef, body: Expr) !void {
        try b.output.append(b.a, .{ .loc = b.loc, .public = false, .name = name, .params = try b.a.dupe(m.Param, params), .result = result, .body = body });
    }
    fn reduce(b: Builder, acc: Expr, item: Expr) !Expr {
        const step = b.step.data.call;
        const args = try b.a.dupe(Expr, step.args);
        args[args.len - 2] = acc;
        args[args.len - 1] = item;
        return b.node(.{ .call = .{ .name = step.name, .args = args } });
    }
    fn recur(b: Builder, input: Expr, acc: Expr) !Expr {
        const args = try b.a.alloc(Expr, b.params.len);
        args[0] = input;
        args[1] = acc;
        for (b.params[2..], args[2..]) |p, *arg| arg.* = try b.ref(p.name);
        return b.node(.{ .call = .{ .name = b.worker, .args = args } });
    }

    // Shao, Reppy & Appel, Unrolling Lists,
    // https://www.cs.princeton.edu/~appel/papers/unrolling-lists.pdf
    // Build full blocks in argument evaluation order; reduce their fields
    // backwards. Only the final short prefix uses single-element nodes.
    fn pack(b: Builder, types: *std.ArrayList(m.TypeDecl), count: Expr) !Expr {
        const width = 16;
        const integer = m.TypeRef{ .loc = b.loc, .name = "Int" };
        const cells = m.TypeRef{ .loc = b.loc, .name = try fmt(b.a, "Cells${s}", .{b.worker}) };
        const build = try fmt(b.a, "0build_{s}", .{b.worker});
        const stop = try fmt(b.a, "End${s}", .{b.worker});
        const variants = try b.a.alloc(m.Variant, 3);
        variants[0] = .{ .loc = b.loc, .name = stop, .fields = &.{} };
        const arms = try b.a.alloc(m.Arm, 3);
        const acc = try b.ref("0acc");
        arms[0] = .{ .pattern = b.pat(stop), .body = acc };
        const n = try b.ref("0n");
        const xs = try b.ref("0items");
        var branches: [2]Expr = undefined;
        for ([_]usize{ 1, width }, 0..) |size, k| {
            const tag = try fmt(b.a, "Block{d}${s}", .{ size, b.worker });
            const fields = try b.a.alloc(m.TypeRef, size + 1);
            const values = try b.a.alloc(Expr, size + 1);
            const pats = try b.a.alloc(m.Pattern, size + 1);
            var next = acc;
            for (0..size) |j| {
                const i = size - 1 - j;
                const field = try fmt(b.a, "0x{d}", .{i});
                fields[i] = integer;
                values[i] = try b.call(b.gen, &.{if (i == 0) n else try b.binary(.sub, n, try b.int(@intCast(i)))});
                pats[i] = b.pat(field);
                next = try b.reduce(next, try b.ref(field));
            }
            fields[size] = cells;
            values[size] = xs;
            pats[size] = b.pat("0tail");
            variants[k + 1] = .{ .loc = b.loc, .name = tag, .fields = fields };
            arms[k + 1] = .{ .pattern = .{ .loc = b.loc, .data = .{ .constructor = .{ .name = tag, .args = pats } } }, .body = try b.recur(try b.ref("0tail"), next) };
            branches[k] = try b.call(build, &.{ try b.binary(.sub, n, try b.int(@intCast(size))), try b.call(tag, values) });
        }
        try types.append(b.a, .{ .loc = b.loc, .name = cells.name, .public = false, .variants = variants });
        b.params[0].ty = cells;
        const more = try b.choose(try b.binary(.lt, n, try b.int(width)), branches[0], branches[1]);
        try b.define(build, &.{ .{ .loc = b.loc, .name = "0n", .ty = integer }, b.params[0] }, cells, try b.choose(try b.binary(.eq, n, try b.int(0)), xs, more));
        try b.define(b.worker, b.params, b.params[1].ty.?, try b.node(.{ .match = .{ .value = xs, .arms = arms } }));
        return b.call(build, &.{ count, try b.ref(stop) });
    }
};

pub fn emit(a: std.mem.Allocator, output: *std.ArrayList(m.FnDecl), types: *std.ArrayList(m.TypeDecl), shape: Shape, head: Expr, gen: Str, fallback: Str, params: []const m.Param, initial: []const Expr, step: Expr) !Expr {
    const loc = initial[0].loc;
    const integer = m.TypeRef{ .loc = loc, .name = "Int" };
    const len = params.len + @as(usize, @intFromBool(shape.stream));
    const b = Builder{ .a = a, .loc = loc, .output = output, .gen = gen, .worker = try fmt(a, "0consume_{s}", .{fallback}), .params = try a.alloc(m.Param, len), .step = step };
    @memcpy(b.params[0..params.len], params);
    try b.define(gen, &.{.{ .loc = loc, .name = shape.counter, .ty = integer }}, .{ .loc = loc, .name = shape.element }, head);
    const count = try b.ref("0count");
    const args = try a.alloc(Expr, len);
    @memcpy(args[1..initial.len], initial[1..]);
    if (shape.stream) {
        // Guard before increment, including at maxInt. After i steps the
        // accumulator covers exactly generator inputs 1 through i.
        b.params[0].ty = integer;
        b.params[len - 1] = .{ .loc = loc, .name = "0count", .ty = integer };
        args[0] = try b.int(0);
        args[len - 1] = count;
        const i = try b.ref("0items");
        const acc = try b.ref("0acc");
        const next = try b.binary(.add, i, try b.int(1));
        const more = try b.recur(next, try b.reduce(acc, try b.call(gen, &.{next})));
        try b.define(b.worker, b.params, params[1].ty.?, try b.choose(try b.binary(.eq, i, count), acc, more));
    } else args[0] = try b.pack(types, count);

    // Bind the original count once, before either branch or the fold seed.
    const original = initial[0].data.call;
    const inputs = try a.dupe(Expr, original.args);
    const value = inputs[shape.slot];
    inputs[shape.slot] = count;
    const slow = try a.dupe(Expr, initial);
    slow[0] = try b.call(original.name, inputs);
    const result = try b.choose(try b.binary(.lt, count, try b.int(0)), try b.call(fallback, slow), try b.call(b.worker, args));
    return b.node(.{ .block = try a.dupe(m.Statement, &.{
        .{ .loc = loc, .binding = "0count", .value = value }, .{ .loc = loc, .binding = null, .value = result },
    }) });
}
