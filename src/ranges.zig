//! Forward interval analysis on verified Owned IR (DESIGN §§13–15).
//! See Cousot & Cousot, POPL 1977, https://doi.org/10.1145/512950.512973.
//! Each range contains every value on paths reaching that point. The CFG is
//! acyclic, so all incoming facts are final on the first topological visit.
const std = @import("std");
const m = @import("model.zig");
const ir = @import("ir.zig");
const Allocator = std.mem.Allocator;
const V = m.Value;
const min = std.math.minInt(i64);
const max = std.math.maxInt(i64);

pub const Proof = struct {
    safe: bool = false,
    unsigned: bool = false,
};

const Range = struct {
    lo: i64 = min,
    hi: i64 = max,
    // A single hole represents x != 0 without assuming a sign.
    nonzero: bool = false,

    fn excludesZero(r: Range) bool {
        return r.nonzero or r.lo > 0 or r.hi < 0;
    }

    fn hull(x: Range, y: Range) Range {
        return .{ .lo = @min(x.lo, y.lo), .hi = @max(x.hi, y.hi), .nonzero = x.excludesZero() and y.excludesZero() };
    }

    fn narrow(r: Range, low: i128, high: i128, nonzero: bool) Range {
        var lo = @max(low, r.lo);
        var hi = @min(high, r.hi);
        const nz = r.nonzero or nonzero;
        if (nz and lo == 0) lo = 1;
        if (nz and hi == 0) hi = -1;
        // A contradiction means an impossible edge. Keeping the old range
        // can only weaken subsequent proofs and avoids a separate bottom.
        if (lo > hi) return r;
        return .{ .lo = @intCast(lo), .hi = @intCast(hi), .nonzero = nz };
    }
};

// An i64 product fits i128. Check the mathematical bounds *before* clipping:
// only successful results reach later instructions (see interpreter.zig).
fn checked(p: *Proof, lo: i128, hi: i128) Range {
    p.safe = lo >= min and hi <= max;
    return Range.narrow(.{}, lo, hi, false);
}

fn arithmetic(p: *Proof, op: m.Binary, x: Range, y: Range) Range {
    const l: i128 = x.lo;
    const h: i128 = x.hi;
    const a: i128 = y.lo;
    const b: i128 = y.hi;
    switch (op) {
        .add => return checked(p, l + a, h + b),
        .sub => return checked(p, l - b, h - a),
        .mul => return checked(p, @min(l * a, l * b, h * a, h * b), @max(l * a, l * b, h * a, h * b)),
        .div, .rem => {
            // https://llvm.org/docs/LangRef.html#srem-instruction and sdiv
            // both exclude MIN/-1, even though Flint defines MIN % -1 as 0.
            p.safe = y.excludesZero() and !(l == min and a <= -1 and b >= -1);
            p.unsigned = l >= 0 and a > 0;
            if (a == 0 and b == 0) return .{ .lo = 0, .hi = 0 };
            if (op == .rem) {
                // Truncating remainder has the dividend's sign or is zero,
                // and its magnitude is bounded by |x| and strictly by |y|.
                const limit = @max(-a, b) - 1;
                return Range.narrow(.{}, @max(-limit, @min(l, 0)), @min(limit, @max(h, 0)), false);
            }
            // Division is monotone in each operand for a fixed sign of the
            // other. Include the inner endpoints on either side of zero.
            var lo: i128 = if (y.excludesZero()) max else 0;
            var hi: i128 = if (y.excludesZero()) min else 0;
            for ([_]i128{ a, -1, 1, b }) |d| {
                if (d == 0 or d < a or d > b) continue;
                lo = @min(lo, @divTrunc(l, d), @divTrunc(h, d));
                hi = @max(hi, @divTrunc(l, d), @divTrunc(h, d));
            }
            return Range.narrow(.{}, lo, hi, false);
        },
        else => return .{},
    }
}

// SSA definitions have one base range. Only branch refinements need to
// travel with an edge; absence means the original definition still applies.
const Facts = std.array_hash_map.Auto(V, Range);
const State = struct {
    base: []Range,
    facts: Facts,

    fn get(s: State, v: V) Range {
        return s.facts.get(v) orelse s.base[v];
    }

    fn refine(s: *State, a: Allocator, cmp: m.Inst, yes: bool) !void {
        if (cmp.op != .binary) return;
        const c = cmp.op.binary;
        var u = c.lhs;
        var v = c.rhs;
        const x = s.get(u);
        const y = s.get(v);
        switch (c.op) {
            .eq, .ne => {
                if (yes == (c.op == .eq)) {
                    try s.facts.put(a, u, x.narrow(y.lo, y.hi, y.nonzero));
                    try s.facts.put(a, v, y.narrow(x.lo, x.hi, x.nonzero));
                } else {
                    if (y.lo == 0 and y.hi == 0) try s.facts.put(a, u, x.narrow(min, max, true));
                    if (x.lo == 0 and x.hi == 0) try s.facts.put(a, v, y.narrow(min, max, true));
                }
            },
            .lt, .le, .gt, .ge => {
                // Normalize to u < v or u <= v, including the false edge.
                if (yes == (c.op == .gt or c.op == .ge)) std.mem.swap(V, &u, &v);
                const strict: i128 = @intFromBool(yes == (c.op == .lt or c.op == .gt));
                const left = s.get(u);
                const right = s.get(v);
                try s.facts.put(a, u, left.narrow(min, right.hi - strict, false));
                try s.facts.put(a, v, right.narrow(left.lo + strict, max, false));
            },
            else => {},
        }
    }
};

/// The caller supplies a build arena and, optionally, an entry parameter
/// known to be nonnegative on every invocation of this version.
pub fn analyze(a: Allocator, f: m.Function, nonnegative: ?m.Value) ![]const Proof {
    const proofs = try a.alloc(Proof, f.values.len);
    @memset(proofs, .{});
    const base = try a.alloc(Range, f.values.len);
    @memset(base, .{});
    if (nonnegative) |v| base[v].lo = 0;
    const defs = try a.alloc(?*const m.Inst, f.values.len);
    @memset(defs, null);
    const incoming = try a.alloc(?Facts, f.blocks.len);
    @memset(incoming, null);
    incoming[0] = .empty;
    for (try ir.order(a, f)) |id| {
        const block = f.blocks[id];
        const s = State{ .base = base, .facts = incoming[id].? };
        for (block.insts) |*i| {
            const v = i.out orelse continue;
            defs[v] = i;
            if (f.values[v] != m.int) continue;
            base[v] = switch (i.op) {
                .constant => |k| .{ .lo = k, .hi = k },
                .neg => |arg| arithmetic(&proofs[v], .sub, .{ .lo = 0, .hi = 0 }, s.get(arg)),
                .binary => |c| arithmetic(&proofs[v], c.op, s.get(c.lhs), s.get(c.rhs)),
                else => .{},
            };
        }
        const edges: [2]?m.Edge = switch (block.term) {
            .jump => |e| .{ e, null },
            .branch => |br| .{ br.yes, br.no },
            else => continue,
        };
        for (edges, 0..) |maybe, side| {
            const e = maybe orelse continue;
            var next = State{ .base = base, .facts = try s.facts.clone(a) };
            if (block.term == .branch) {
                // sema.Body matches True and False by comparing the result
                // of the source comparison against a Boolean literal. Peel
                // those tests so the edge narrows the original Int operands.
                var cond = block.term.branch.cond;
                var yes = side == 0;
                while (defs[cond]) |cmp| {
                    if (cmp.op != .binary) break;
                    const c = cmp.op.binary;
                    if (f.values[c.lhs] == m.int) {
                        try next.refine(a, cmp.*, yes);
                        break;
                    }
                    if (c.op != .eq or f.values[c.lhs] != m.boolean) break;
                    const rhs = defs[c.rhs] orelse break;
                    if (rhs.op != .constant) break;
                    yes = yes == (rhs.op.constant == 1);
                    cond = c.lhs;
                }
            }
            const old = &incoming[e.block];
            // Target parameters are fresh SSA IDs, disjoint from all edge
            // operands. Writes therefore implement a simultaneous assignment.
            for (f.blocks[e.block].params, e.args) |v, arg| {
                const r = next.get(arg);
                base[v] = if (old.* == null) r else base[v].hull(r);
            }
            if (old.*) |*facts| {
                // Refinements must hold on every path, including two edges
                // from the same predecessor. A missing fact restores base.
                var n = facts.count();
                while (n > 0) {
                    n -= 1;
                    if (next.facts.get(facts.keys()[n])) |r| {
                        facts.values()[n] = facts.values()[n].hull(r);
                    } else facts.swapRemoveAt(n);
                }
            } else old.* = next.facts;
        }
    }
    return proofs;
}

const loc = m.Loc{ .path = "test.fl", .line = 1, .column = 1 };

fn constant(out: V, n: i64) m.Inst {
    return .{ .loc = loc, .out = out, .op = .{ .constant = n } };
}

fn binary(out: V, op: m.Binary, lhs: V, rhs: V) m.Inst {
    return .{ .loc = loc, .out = out, .op = .{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs } } };
}

test "bounds include both signed endpoints and exclude raw MIN/-1 remainder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = try analyze(arena.allocator(), .{
        .symbol = "bounds",
        .result = m.int,
        .values = &@as([16]m.Ty, @splat(m.int)),
        .blocks = &.{.{ .loc = loc, .insts = &.{
            constant(0, min),                                constant(1, max),       constant(2, -1),        constant(3, 0),         constant(4, 1),
            binary(5, .rem, 0, 2),                           binary(6, .add, 1, 5),  binary(7, .rem, 1, 0),  binary(8, .mul, 0, 4),  binary(9, .div, 0, 4),
            binary(10, .add, 1, 4),                          binary(11, .sub, 0, 4), binary(12, .mul, 0, 0), binary(13, .div, 0, 2), binary(14, .div, 4, 3),
            .{ .loc = loc, .out = 15, .op = .{ .neg = 0 } },
        }, .term = .{ .ret = 15 } }},
    }, null);
    try std.testing.expect(!p[5].safe);
    for (p[6..10]) |proof| try std.testing.expect(proof.safe);
    for (p[10..]) |proof| try std.testing.expect(!proof.safe and !proof.unsigned);
}

test "nonzero counter only implies positive with the entry precondition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const f = m.Function{
        .symbol = "counter",
        .result = m.int,
        .values = &.{ m.int, m.int, m.int, m.boolean, m.int, m.int, m.int, m.int, m.int, m.int, m.int },
        .blocks = &.{
            .{ .loc = loc, .params = &.{ 0, 1 }, .insts = &.{ constant(2, 0), binary(3, .eq, 0, 2) }, .term = .{ .branch = .{ .cond = 3, .yes = .{ .block = 1 }, .no = .{ .block = 2 } } } },
            .{ .loc = loc, .insts = &.{}, .term = .{ .ret = 1 } },
            .{ .loc = loc, .insts = &.{
                constant(4, 10000),    constant(5, 13),       binary(6, .div, 5, 0),  binary(7, .rem, 0, 4),
                binary(8, .mul, 7, 5), binary(9, .add, 1, 8), binary(10, .sub, 0, 5),
            }, .term = .{ .ret = 9 } },
        },
    };
    for ([_]?V{ null, 0 }) |seed| {
        const p = try analyze(arena.allocator(), f, seed);
        try std.testing.expect(p[6].safe and p[7].safe and p[8].safe and !p[9].safe);
        try std.testing.expectEqual(seed != null, p[6].unsigned);
        try std.testing.expectEqual(seed != null, p[7].unsigned);
        try std.testing.expectEqual(seed != null, p[10].safe);
    }
}

test "reversed comparison, forwarded arguments and dominating values join independently" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = try analyze(arena.allocator(), .{
        .symbol = "join",
        .result = m.int,
        .values = &.{ m.int, m.int, m.int, m.boolean, m.int, m.int, m.int, m.int, m.int, m.int, m.int },
        .blocks = &.{
            .{ .loc = loc, .params = &.{0}, .insts = &.{ constant(1, 0), constant(2, 1), binary(3, .lt, 1, 0) }, .term = .{ .branch = .{
                .cond = 3,
                .yes = .{ .block = 2, .args = &.{0} },
                .no = .{ .block = 1, .args = &.{ 2, 1 } },
            } } },
            .{ .loc = loc, .params = &.{ 4, 5 }, .insts = &.{ binary(6, .div, 2, 4), binary(7, .div, 2, 5), binary(8, .sub, 0, 2) }, .term = .{ .ret = 8 } },
            .{ .loc = loc, .params = &.{9}, .insts = &.{binary(10, .div, 2, 9)}, .term = .{ .jump = .{ .block = 1, .args = &.{ 9, 2 } } } },
        },
    }, null);
    try std.testing.expect(p[10].unsigned and p[6].unsigned);
    try std.testing.expect(!p[7].safe and !p[8].safe);
}
