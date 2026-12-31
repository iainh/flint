//! Recognize a unit-stride recurrence in verified IR (DESIGN §§13–14).
//! As in LLVM's ScalarEvolution.cpp, the step alone doesn't prove a trip
//! count. The caller must guard the initial value against negative inputs.
const std = @import("std");
const m = @import("model.zig");
const tail = @import("tail.zig");

// Charge each call site, including repeated visits to the same helper. This
// bounds both the search and helper cycles without a whole-program call graph.
// Arithmetic can still trap: eligibility never licenses unchecked arithmetic.
const limit = 64;
fn scalar(p: m.Program, id: usize, root: bool, left: *usize) bool {
    const f = p.functions[id];
    if (f.blocks.len > left.*) return false;
    left.* -= f.blocks.len;
    if (f.values.len > left.* or m.managed(f.result)) return false;
    left.* -= f.values.len;
    for (f.values) |ty| if (m.managed(ty)) return false;
    for (f.blocks) |b| for (b.insts) |inst| switch (inst.op) {
        .constant, .neg, .binary => {},
        .call => |call| {
            if (call.target != .function) return false;
            const callee = call.target.function;
            if (root and callee == id) {
                if (!tail.isSelf(f, id, b, inst)) return false;
            } else if (!scalar(p, callee, false, left)) return false;
        },
        else => return false,
    };
    return true;
}

fn definition(f: m.Function, v: m.Value) ?m.Inst {
    for (f.blocks) |b| for (b.insts) |inst| {
        if (inst.out == v) return inst;
    };
    return null;
}

fn constant(f: m.Function, v: m.Value, n: i64) bool {
    const inst = definition(f, v) orelse return false;
    return inst.op == .constant and inst.op.constant == n;
}

pub fn counter(p: m.Program, id: usize) ?m.Value {
    const f = p.functions[id];
    const entry = f.blocks[0];
    if (entry.term != .branch) return null;
    var left: usize = limit;
    if (!scalar(p, id, true, &left)) return null;
    const br = entry.term.branch;
    const test_inst = definition(f, br.cond) orelse return null;
    if (test_inst.op != .binary or test_inst.op.binary.op != .eq) return null;
    const eq = test_inst.op.binary;
    const v = if (constant(f, eq.rhs, 0)) eq.lhs else if (constant(f, eq.lhs, 0)) eq.rhs else return null;
    if (f.values[v] != m.int) return null;
    const slot = std.mem.findScalar(m.Value, entry.params, v) orelse return null;

    // sema.zig Body.match joins both arms before returning. Stop at the
    // proven tail call, before its result joins the base case. Visit shared
    // blocks separately for each arm (ir.zig order proves the CFG acyclic).
    var seen: [limit]bool = @splat(false);
    if (!paths(f, id, br.yes.block, null, &seen)) return null;
    seen = @splat(false);
    if (!paths(f, id, br.no.block, slot, &seen)) return null;
    return v;
}

// A null slot requires a return. Otherwise every path must recur with the
// same entry parameter minus one in its original argument position.
fn paths(f: m.Function, id: usize, block: u32, slot: ?usize, seen: *[limit]bool) bool {
    if (seen[block]) return true;
    seen[block] = true;
    const b = f.blocks[block];
    for (b.insts) |inst| {
        if (inst.op != .call or inst.op.call.target.function != id) continue;
        const i = slot orelse return false;
        const step = definition(f, inst.op.call.args[i]) orelse return false;
        if (step.op != .binary) return false;
        const sub = step.op.binary;
        return sub.op == .sub and sub.lhs == f.blocks[0].params[i] and constant(f, sub.rhs, 1);
    }
    return switch (b.term) {
        .ret => slot == null,
        .jump => |e| paths(f, id, e.block, slot, seen),
        .branch => |br| paths(f, id, br.yes.block, slot, seen) and paths(f, id, br.no.block, slot, seen),
        .unreachable_case => false,
    };
}

// A monotone chain on [0, modulus) lets us check every intermediate at
// the upper endpoint. Flatten only whole, straight-line unary helpers: a
// backwards slice from the return could silently drop a dead trapping op.
pub const Periodic = struct {
    seed: m.Value,
    modulus: i64,
    upper: i64,
    steps: [limit]struct { op: m.Binary, literal: i64 } = undefined,
    len: usize = 0,

    fn chain(plan: *Periodic, p: m.Program, insts: []const m.Inst, input: m.Value) ?m.Value {
        var rest = insts;
        var value = input;
        while (rest.len != 0) {
            const first = rest[0];
            rest = rest[1..];
            if (first.op == .call) {
                const call = first.op.call;
                if (call.args.len != 1 or call.args[0] != value) return null;
                const helper = p.functions[call.target.function];
                if (helper.blocks.len != 1 or helper.result != m.int) return null;
                const body = helper.blocks[0];
                if (body.term != .ret or helper.values[body.params[0]] != m.int) return null;
                const result = plan.chain(p, body.insts, body.params[0]) orelse return null;
                if (body.term.ret != result) return null;
                value = first.out.?;
                continue;
            }
            if (first.op != .constant or rest.len == 0 or rest[0].op != .binary) return null;
            const k = first.op.constant;
            const b = rest[0].op.binary;
            if (k < 0 or b.lhs != value or b.rhs != first.out) return null;
            plan.upper = switch (b.op) {
                .add => std.math.add(i64, plan.upper, k) catch return null,
                .mul => std.math.mul(i64, plan.upper, k) catch return null,
                .div => if (k > 0) @divTrunc(plan.upper, k) else return null,
                else => return null,
            };
            plan.steps[plan.len] = .{ .op = b.op, .literal = k };
            plan.len += 1;
            value = rest[0].out.?;
            rest = rest[1..];
        }
        return value;
    }
};

/// Requires counter()'s proof for this function, including scalar's budget
/// across every helper call and the exact unit decrement in the same slot.
pub fn periodic(p: m.Program, id: usize, n: m.Value) ?Periodic {
    const f = p.functions[id];
    const entry = f.blocks[0];
    if (entry.params.len != 2 or f.result != m.int or f.blocks.len != 4 or entry.insts.len != 2) return null;
    const slot: usize = @intFromBool(entry.params[1] == n);
    const seed = entry.params[1 - slot];
    if (f.values[seed] != m.int) return null;
    const br = entry.term.branch;
    const base = f.blocks[br.yes.block];
    const recur = f.blocks[br.no.block];
    if (base.insts.len != 0 or base.term != .jump or recur.term != .jump) return null;
    const exit = base.term.jump;
    if (exit.block != recur.term.jump.block or exit.args.len != 1 or exit.args[0] != seed) return null;
    const join = f.blocks[exit.block];
    if (join.insts.len != 0 or join.term != .ret or join.term.ret != join.params[0]) return null;

    // Call arguments are evaluated in order. Account for the two step
    // instructions on either side of the sum, then consume the entire sum.
    const body = recur.insts;
    if (body.len < 6) return null;
    const last = body[body.len - 1];
    if (last.op != .call or last.op.call.target.function != id) return null;
    const args = last.op.call.args;
    const step = if (slot == 0) body[0..2] else body[body.len - 3 ..][0..2];
    if (step[1].out != args[slot] or step[1].op != .binary or step[1].op.binary.rhs != step[0].out) return null;
    const sum = if (slot == 0) body[2 .. body.len - 1] else body[0 .. body.len - 3];
    if (sum[0].op != .constant or sum[1].op != .binary) return null;
    const modulus = sum[0].op.constant;
    const rem = sum[1].op.binary;
    if (modulus <= 0 or rem.op != .rem or rem.lhs != n or rem.rhs != sum[0].out) return null;
    const add = sum[sum.len - 1];
    if (add.out != args[1 - slot] or add.op != .binary or add.op.binary.op != .add) return null;
    var plan = Periodic{ .seed = seed, .modulus = modulus, .upper = modulus - 1 };
    const term = plan.chain(p, sum[2 .. sum.len - 1], sum[1].out.?) orelse return null;
    const b = add.op.binary;
    if (!(b.lhs == seed and b.rhs == term) and !(b.rhs == seed and b.lhs == term)) return null;
    return plan;
}

test "batch pricing helpers and both recursive arms preserve the counter slot" {
    try expectCounter(0, 1299,
        \\fn sum(i: Int, total: Int) -> Int {
        \\  case i { 0 -> total _ -> sum(i - 1, total + calculate_tax(i % 10000)) }
        \\}
        \\fn calculate_tax(n: Int) -> Int { tax(n) }
        \\fn tax(n: Int) -> Int { n * 13 / 100 }
    );
    try expectCounter(1, null,
        \\fn sum(t: Int, i: Int) -> Int {
        \\  case i { 0 -> t _ -> case t { 1 -> sum(2, i - 1) _ -> sum(t + i, i - 1) } }
        \\}
    );
}

test "periodic sums require the whole body and safe intermediates" {
    try expectCounter(1, 14, "fn f(t: Int, i: Int) -> Int { case i { 0 -> t _ -> f(t + (i % 12 + 3), i - 1) } }");
    try expectCounter(0, 0, "fn f(i: Int, t: Int) -> Int { case i { 0 -> t _ -> f(i - 1, t + i % 1) } }");
    for ([_]m.Str{
        "fn f(i: Int, t: Int) -> Int { case i { 0 -> i _ -> f(i - 1, t + i % 3) } }",
        "fn f(i: Int, t: Int) -> Int { case i { 0 -> t _ -> f(i - 1, t + i % 0) } }",
        "fn f(i: Int, t: Int) -> Int { case i { 0 -> t _ -> f(i - 1, t + (i % 3) * 9223372036854775807 / 2) } }",
        "fn f(i: Int, t: Int) -> Int { case i { 0 -> t _ -> f(i - 1, t + g(i % 3)) } } fn g(x: Int) -> Int { x + 9223372036854775807 x }",
        "fn f(i: Int, t: Int) -> Int { case i { 0 -> { t + 1 t } _ -> f(i - 1, t + i % 3) } }",
        "fn f(i: Int, t: Int) -> Int { case i { 0 -> t _ -> { t + 1 f(i - 1, t + i % 3) } } }",
    }) |src| try expectCounter(0, null, src);
}

test "reject uncertain exits, steps, non-tail calls and hidden effects" {
    for ([_]m.Str{
        "fn f(i: Int) -> Int { case i { 1 -> i _ -> f(i - 1) } }",
        "fn f(i: Int) -> Int { case i { 0 -> f(i - 1) _ -> i } }",
        "fn f(i: Int) -> Int { case i { 0 -> i 1 -> i _ -> f(i - 1) } }",
        "fn f(i: Int) -> Int { case i { 0 -> i 1 -> f(i - 1) _ -> f(i - 2) } }",
        "fn f(i: Int, t: Int) -> Int { case i { 0 -> t _ -> f(t, i - 1) } }",
        "fn f(i: Int) -> Int { case i { 0 -> i _ -> f(i - 1) + 1 } }",
        "fn f(i: Int, s: String) -> Int { case i { 0 -> i _ -> f(i - 1, s) } }",
        "fn f(i: Int) -> Int { case i { 0 -> g(i) _ -> f(i - 1) } } fn g(i: Int) -> Int { f(i) }",
        "fn f(i: Int) -> Int { case i { 0 -> g(i) _ -> f(i - 1) } } fn g(i: Int) -> Int { io.println_int(i) i }",
    }) |src| try expectCounter(null, null, src);
}

fn expectCounter(expected: ?m.Value, upper: ?i64, src: m.Str) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const source = try std.mem.concat(a, u8, &.{ "import flint/io\n", src, "\npub fn main() -> Int { 0 }" });
    const mod = try @import("parser.zig").parse(a, &d, "main", "main.fl", source);
    const core = try @import("sema.zig").lower(a, &d, &.{mod});
    const ir = @import("ir.zig");
    const owned = try ir.own(a, core);
    try ir.verify(a, owned);
    try std.testing.expectEqual(expected, counter(owned, 0));
    if (expected) |n| try std.testing.expectEqual(upper, if (periodic(owned, 0, n)) |plan| plan.upper else null);
}
