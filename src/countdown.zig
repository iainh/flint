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

test "batch pricing helpers and both recursive arms preserve the counter slot" {
    try expectCounter(0,
        \\fn sum(i: Int, total: Int) -> Int {
        \\  case i { 0 -> total _ -> sum(i - 1, total + calculate_tax(i % 10000)) }
        \\}
        \\fn calculate_tax(n: Int) -> Int { tax(n) }
        \\fn tax(n: Int) -> Int { n * 13 / 100 }
    );
    try expectCounter(1,
        \\fn sum(t: Int, i: Int) -> Int {
        \\  case i { 0 -> t _ -> case t { 1 -> sum(2, i - 1) _ -> sum(t + i, i - 1) } }
        \\}
    );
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
    }) |src| try expectCounter(null, src);
}

fn expectCounter(expected: ?m.Value, src: m.Str) !void {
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
}
