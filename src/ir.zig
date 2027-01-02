//! Flint v0.1 (DESIGN §14). All storage belongs to the build arena.
const std = @import("std");
const m = @import("model.zig");
const Allocator = std.mem.Allocator;
const Set = std.DynamicBitSetUnmanaged;
const Facts = std.array_hash_map.Auto(V, u32);
const V = m.Value;
const Ty = m.Ty;
const invalid = error.InvalidIR;

// Only these runtime entry points observe all their arguments. A source
// @borrow promise alone doesn't change a compiled function's calling ABI.
const eq_read = "fl_str_eq_borrow";
const prefix_read = "fl_prefix_borrow";
const byte_read = "fl_bytes_get_or_borrow";
const utf8_read = "fl_bytes_valid_borrow";
const text_read = "fl_string_cut";
const hash_read = "fl_structure_hash_borrow";
const length_read = "fl_length";
const item_read = "fl_array_get_item";
const item_view = item_read ++ "_view";
const array_length_read = "fl_array_length_borrow";
const array_reads = .{ "fl_array_get_tag", "fl_array_get_scalar", item_read };

fn observes(target: m.Target) bool {
    if (target != .foreign) return false;
    for ([_]m.Str{ eq_read, prefix_read, byte_read, utf8_read, hash_read, length_read, array_length_read, item_view }) |name| {
        if (std.mem.eql(u8, target.foreign, name)) return true;
    }
    if (std.mem.eql(u8, target.foreign, text_read ++ "_borrow")) return true;
    return false;
}

pub fn forwardingTarget(f: m.Function) ?m.Target {
    const b = f.blocks[0];
    if (b.insts.len != 1 or b.term != .ret or b.term.ret != b.insts[0].out or b.insts[0].op != .call) return null;
    const call = b.insts[0].op.call;
    return if (std.mem.eql(V, call.args, b.params)) call.target else null;
}

pub fn readTarget(p: m.Program, target: m.Target) ?m.Str {
    if (target == .builtin and target.builtin == .str_eq) return eq_read;
    if (target == .foreign and std.mem.eql(u8, target.foreign, "fl_string_starts_with")) return prefix_read;
    if (target == .foreign and std.mem.eql(u8, target.foreign, "fl_hash")) return hash_read;
    if (target == .foreign) inline for (array_reads ++ .{text_read}) |name| {
        if (std.mem.eql(u8, target.foreign, name)) return name ++ "_borrow";
    };
    if (target != .function) return null;
    // Array.length has one extra wrapper around its runtime adapter.
    // Prove that each layer forwards its parameters and result unchanged.
    var callee = forwardingTarget(p.functions[target.function]) orelse return null;
    if (callee == .function) callee = forwardingTarget(p.functions[callee.function]) orelse return null;
    if (callee != .foreign) return null;
    const name = callee.foreign;
    if (std.mem.eql(u8, name, "fl_string_starts_with")) return prefix_read;
    if (std.mem.eql(u8, name, "fl_string_byte_length") or std.mem.eql(u8, name, "fl_bytes_length")) return length_read;
    if (std.mem.eql(u8, name, "fl_array_length")) return array_length_read;
    if (std.mem.eql(u8, name, "fl_bytes_get_or")) return byte_read;
    if (std.mem.eql(u8, name, "fl_bytes_valid")) return utf8_read;
    if (std.mem.eql(u8, name, text_read)) return text_read ++ "_borrow";
    return null;
}

// The value that lends v: a box its field or an array its element. A caller
// keeps its loans until the call returns, and with them all that they reach
// through either, so a function can read those values without a reference.
// This is the projection rule of Ullrich and de Moura,
// doi:10.1145/3412932.3412935 §4, applied to borrowed parameters.
fn projected(i: m.Inst) ?V {
    return switch (i.op) {
        .field => |x| x.base,
        .call => |x| if (x.target == .foreign and (std.mem.eql(u8, x.target.foreign, item_read) or std.mem.eql(u8, x.target.foreign, item_view))) x.args[0] else null,
        else => null,
    };
}

// For each value, the parameter that it is or was read out of.
pub fn lenders(a: Allocator, f: m.Function, ids: []const usize) ![]?usize {
    const from = try a.alloc(?usize, f.values.len);
    @memset(from, null);
    for (f.blocks[0].params, 0..) |v, i| from[v] = i;
    for (ids) |id| for (f.blocks[id].insts) |i| if (i.out) |v| {
        if (v >= f.values.len) return invalid;
        if (projected(i)) |base| if (base < f.values.len and m.managed(f.values[v])) {
            from[v] = from[base];
        };
    };
    return from;
}

// The values that no reference in this function backs. Owned IR marks each
// read of one, so a read that retains its result doesn't count.
fn views(a: Allocator, f: m.Function, ids: []const usize, stage: anytype) !Set {
    var set = try Set.initEmpty(a, f.values.len);
    if (f.borrowed.len == 0) return set;
    for (f.blocks[0].params) |v| if (f.lent(v)) set.set(v);
    for (ids) |id| for (f.blocks[id].insts) |i| {
        const v = i.out orelse continue;
        const base = projected(i) orelse continue;
        if (v >= f.values.len or base >= f.values.len) return invalid;
        const marked = stage == .core or if (i.op == .field) i.op.field.borrowed else std.mem.eql(u8, i.op.call.target.foreign, item_view);
        if (marked and m.managed(f.values[v]) and set.isSet(base)) set.set(v);
    };
    return set;
}

pub fn edges(t: m.Term) [2]?m.Edge {
    return switch (t) {
        .jump => |e| .{ e, null },
        .branch => |b| .{ b.yes, b.no },
        else => .{ null, null },
    };
}

// Kahn's algorithm, seeded only with the entry: reject disconnected blocks
// as well as cycles. Block numbers need not follow execution order.
pub fn order(a: Allocator, f: m.Function) ![]usize {
    const n = f.blocks.len;
    if (n == 0) return invalid;
    const pending = try a.alloc(usize, n);
    @memset(pending, 0);
    for (f.blocks) |b| for (edges(b.term)) |maybe| if (maybe) |e| {
        if (e.block == 0 or e.block >= n) return invalid;
        pending[e.block] += 1;
    };
    const ids = try a.alloc(usize, n);
    ids[0] = 0;
    var end: usize = 1;
    for (0..n) |i| {
        if (i == end) return invalid;
        for (edges(f.blocks[ids[i]].term)) |maybe| if (maybe) |e| {
            pending[e.block] -= 1;
            if (pending[e.block] == 0) {
                ids[end] = e.block;
                end += 1;
            }
        };
    }
    return ids;
}

// Like PEP 683's immortal objects, literals and fieldless constructors have
// a permanent reference count (rt.h). Track the opposite fact: a value needs
// ownership accounting if *any* path can supply a heap reference. Core has
// no back edges, so all inputs to a join are known before visiting its body.
// Recompute this proof in the verifier rather than trusting an IR flag.
fn countedValues(a: Allocator, f: m.Function, ids: []const usize, lent: Set) !Set {
    var counted = try Set.initEmpty(a, f.values.len);
    for (f.blocks[0].params) |v| if (m.managed(f.values[v]) and !lent.isSet(v)) {
        counted.set(v);
    };
    for (ids) |id| {
        const b = f.blocks[id];
        for (b.insts) |inst| if (inst.out) |v| {
            if (v >= f.values.len) return invalid;
            if (inst.op == .literal or (inst.op == .make and inst.op.make.args.len == 0)) continue;
            if (m.managed(f.values[v]) and !lent.isSet(v)) counted.set(v);
        };
        for (edges(b.term)) |maybe| if (maybe) |e| {
            const params = f.blocks[e.block].params;
            if (params.len != e.args.len) return invalid;
            for (params, e.args) |v, arg| {
                if (v >= f.values.len or arg >= f.values.len) return invalid;
                // A loan needs a reference of its own to cross an edge.
                if (counted.isSet(arg) or lent.isSet(arg)) counted.set(v);
            }
        };
    }
    return counted;
}

pub fn verify(allocator: Allocator, p: m.Program) !void {
    if (p.types.len <= m.float) return invalid;
    for (p.types, 0..) |t, i| {
        if ((i <= m.float) != (t.variants.len == 0)) return invalid;
        for (t.variants) |fields| {
            if (fields.len > 64) return invalid;
            for (fields) |ty| if (ty >= p.types.len) return invalid;
        }
    }
    // Check all signatures before following even a forward or recursive call.
    for (p.functions) |f| {
        if (f.result >= p.types.len or f.blocks.len == 0) return invalid;
        for (f.values) |ty| if (ty >= p.types.len) return invalid;
        for (f.blocks[0].params) |v| if (v >= f.values.len) return invalid;
    }
    // No data-flow facts cross a function boundary.
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    for (p.functions) |f| {
        _ = scratch.reset(.retain_capacity);
        const incoming = try a.alloc(?Set, f.blocks.len);
        @memset(incoming, null);
        incoming[0] = try Set.initEmpty(a, f.values.len);
        const defs = try a.alloc(?*const m.Inst, f.values.len);
        @memset(defs, null);
        const facts = try a.alloc(Facts, f.blocks.len);
        facts[0] = .empty;
        // A test may dominate the branch that uses it. Forwarding the box
        // through a fresh parameter must not invalidate that test.
        const origin = try a.alloc(V, f.values.len);
        for (origin, 0..) |*v, i| v.* = @intCast(i);
        const ids = try order(a, f);
        const lent = if (p.stage == .owned) try views(a, f, ids, p.stage) else try Set.initEmpty(a, f.values.len);
        var c = Check{
            .lent = lent,
            .p = p,
            .f = f,
            .defined = try Set.initEmpty(a, f.values.len),
            .available = undefined,
            .tags = undefined,
            .origin = origin,
            .defs = defs,
            .counted = if (p.stage == .owned) try countedValues(a, f, ids, lent) else .{},
        };
        for (ids) |id| {
            const b = f.blocks[id];
            c.tags = facts[id];
            c.available = incoming[id].?;
            for (b.params) |v| try c.define(v);
            for (b.insts) |*inst| {
                try c.instruction(a, inst.*);
                if (inst.out) |v| {
                    try c.define(v);
                    defs[v] = inst;
                }
            }
            // A loan cannot be returned or forwarded as a block argument.
            for (b.insts) |inst| if (inst.op == .field and inst.op.field.borrowed and !lent.isSet(inst.out.?)) c.available.unset(inst.out.?);
            switch (b.term) {
                .ret => |v| try c.expect(v, f.result, true),
                .branch => |br| try c.expect(br.cond, m.boolean, false),
                else => {},
            }
            const outgoing = c.available;
            for (edges(b.term), 0..) |maybe, side| if (maybe) |e| {
                c.available = try outgoing.clone(a);
                const params = f.blocks[e.block].params;
                if (params.len != e.args.len) return invalid;
                const guard = switch (b.term) {
                    .branch => |br| c.refine(defs, br.cond, side == 0),
                    else => null,
                };
                // Counted boxes cross edges through fresh parameters below.
                // Immortal boxes keep their SSA name, so a nested pattern
                // still needs the outer tag proof after an inner guard.
                var next: Facts = if (p.stage == .core) try c.tags.clone(a) else .empty;
                if (p.stage == .owned) for (c.tags.keys(), c.tags.values()) |v, tag| {
                    if (!c.counted.isSet(v)) try next.put(a, v, tag);
                };
                if (guard) |g| try next.put(a, g.base, g.tag);
                for (params, e.args) |v, arg| {
                    if (v >= f.values.len) return invalid;
                    try c.expect(arg, f.values[v], true);
                    if (incoming[e.block] == null) origin[v] = origin[arg] else if (origin[v] != origin[arg]) {
                        origin[v] = v;
                    }
                    const tag = if (guard != null and origin[guard.?.base] == origin[arg]) guard.?.tag else c.tags.get(arg);
                    if (tag) |k| try next.put(a, v, k);
                }
                try c.finish();
                // A dominating definition or tag proof must hold on every path.
                if (incoming[e.block]) |*set| {
                    set.setIntersection(c.available);
                    var old = &facts[e.block];
                    var i = old.count();
                    while (i > 0) {
                        i -= 1;
                        if (next.get(old.keys()[i]) != old.values()[i]) old.swapRemoveAt(i);
                    }
                } else {
                    incoming[e.block] = c.available;
                    facts[e.block] = next;
                }
            };
            if (b.term == .ret or b.term == .unreachable_case) try c.finish();
        }
        if (c.defined.count() != f.values.len) return invalid;
    }
}

// Swift ownership SSA distinguishes observation from consumption. An Owned
// block must discharge all references, even on edges with the same target.
const Check = struct {
    p: m.Program,
    f: m.Function,
    defined: Set,
    available: Set,
    tags: Facts,
    origin: []V,
    defs: []const ?*const m.Inst,
    counted: Set,
    lent: Set,

    fn lender(c: Check, v: V) ?V {
        if (c.lent.isSet(v)) return null;
        const def = c.defs[v] orelse return null;
        return if (def.op == .field and def.op.field.borrowed) def.op.field.base else null;
    }

    fn define(c: *Check, v: V) !void {
        if (v >= c.f.values.len or c.defined.isSet(v)) return invalid;
        c.defined.set(v);
        c.available.set(v);
    }
    fn use(c: *Check, v: V, consume: bool) !Ty {
        if (v >= c.f.values.len or !c.available.isSet(v)) return invalid;
        if (c.lender(v)) |base| if (consume or !c.available.isSet(base)) return invalid;
        // The caller still owns a borrowed parameter and what it holds.
        if (consume and c.lent.isSet(v)) return invalid;
        const t = c.f.values[v];
        if (consume and c.p.stage == .owned and c.counted.isSet(v)) c.available.unset(v);
        return t;
    }
    fn expect(c: *Check, v: V, t: Ty, consume: bool) !void {
        if (try c.use(v, consume) != t) return invalid;
    }
    fn finish(c: Check) !void {
        if (c.p.stage == .owned) {
            var it = c.available.iterator(.{});
            while (it.next()) |v| if (c.counted.isSet(v)) return invalid;
        }
    }
    fn args(c: *Check, vs: []const V, ts: []const Ty) !void {
        if (vs.len != ts.len) return invalid;
        for (vs, ts) |v, t| try c.expect(v, t, true);
    }
    fn fields(c: Check, t: Ty, tag: u32) ![]const Ty {
        const variants = c.p.types[t].variants;
        if (tag >= variants.len) return invalid;
        return variants[tag];
    }
    const Guard = struct { base: V, tag: u32 };
    fn refine(c: Check, defs: []const ?*const m.Inst, cond: V, yes: bool) ?Guard {
        const cmp = defs[cond] orelse return null;
        if (cmp.op != .binary) return null;
        const x = cmp.op.binary;
        if (x.op != .eq and x.op != .ne) return null;
        const l = defs[x.lhs] orelse return null;
        const r = defs[x.rhs] orelse return null;
        const t = if (l.op == .tag) l else r;
        const k = if (l.op == .tag) r else l;
        if (t.op != .tag or k.op != .constant) return null;
        const n = c.p.types[c.f.values[t.op.tag]].variants.len;
        const tag = std.math.cast(u32, k.op.constant) orelse return null;
        if (tag >= n) return null;
        const equal = yes == (x.op == .eq);
        if (!equal and n != 2) return null;
        return .{ .base = t.op.tag, .tag = if (equal) tag else 1 - tag };
    }
    fn instruction(c: *Check, a: Allocator, i: m.Inst) !void {
        if (i.op == .drop) {
            if (i.out != null or c.p.stage != .owned or !m.managed(try c.use(i.op.drop, true))) return invalid;
            return;
        }
        const out = i.out orelse return invalid;
        if (out >= c.f.values.len) return invalid;
        const ty = c.f.values[out];
        switch (i.op) {
            .constant => |k| switch (ty) {
                m.int, m.float => {},
                m.boolean => if (k != 0 and k != 1) return invalid,
                m.nil => if (k != 0) return invalid,
                else => return invalid,
            },
            .literal => |s| if (ty != m.string or !std.unicode.utf8ValidateSlice(s)) return invalid,
            .neg => |v| {
                if (ty != m.int) return invalid;
                try c.expect(v, m.int, false);
            },
            .binary => |x| {
                const t = try c.use(x.lhs, false);
                try c.expect(x.rhs, t, false);
                if (t != m.int and !(t <= m.nil and (x.op == .eq or x.op == .ne))) return invalid;
                const want = switch (x.op) {
                    .add, .sub, .mul, .div, .rem => m.int,
                    else => m.boolean,
                };
                if (ty != want) return invalid;
            },
            .call => |x| switch (x.target) {
                // Only a typed import thunk can cross the C boundary. Its
                // entry signature describes both sides of the word adapter.
                .foreign => |name| {
                    if (std.mem.eql(u8, name, "fl_inspect_word")) {
                        if (ty != m.int or x.args.len != 1) return invalid;
                        _ = try c.use(x.args[0], true);
                        return;
                    }
                    if (std.mem.eql(u8, name, "fl_hash") or std.mem.eql(u8, name, hash_read)) {
                        const owned = c.p.stage == .owned;
                        if (ty != m.int or x.args.len != 2 or owned != std.mem.eql(u8, name, hash_read)) return invalid;
                        _ = try c.use(x.args[0], !owned);
                        try c.expect(x.args[1], m.string, !owned);
                        return;
                    }
                    // Operators are emitted inline. Ordinary float library
                    // functions use the checked adapter signature below.
                    if (std.mem.startsWith(u8, name, "fl_float_") and
                        (std.mem.eql(u8, name, "fl_float_neg") or
                            std.meta.stringToEnum(m.Binary, name["fl_float_".len..]) != null))
                    {
                        const op = name["fl_float_".len..];
                        if (std.mem.eql(u8, op, "neg")) {
                            if (ty != m.float) return invalid;
                            try c.args(x.args, &.{m.float});
                        } else {
                            const result = switch (std.meta.stringToEnum(m.Binary, op) orelse return invalid) {
                                .add, .sub, .mul, .div => m.float,
                                .rem => return invalid,
                                else => m.boolean,
                            };
                            if (ty != result) return invalid;
                            try c.args(x.args, &.{ m.float, m.float });
                        }
                        return;
                    }
                    if (std.mem.eql(u8, name, "fl_assert_fail") or std.mem.eql(u8, name, "fl_panic")) {
                        return c.args(x.args, &.{ m.string, m.string, m.string });
                    }
                    if (std.mem.eql(u8, name, eq_read) or std.mem.eql(u8, name, prefix_read)) {
                        if (c.p.stage != .owned or x.args.len != 2 or ty != m.boolean) return invalid;
                        for (x.args) |v| try c.expect(v, m.string, false);
                        return;
                    }
                    if (std.mem.eql(u8, name, utf8_read)) {
                        if (c.p.stage != .owned or x.args.len != 1 or ty != m.boolean) return invalid;
                        const bytes = try c.use(x.args[0], false);
                        if (bytes != m.string and !std.mem.eql(u8, c.p.types[bytes].name, "flint/bytes.Bytes")) return invalid;
                        return;
                    }
                    if (std.mem.eql(u8, name, item_view)) {
                        if (x.args.len != 2 or !c.lent.isSet(out) or !std.mem.startsWith(u8, c.p.types[try c.use(x.args[0], false)].name, "0closures.Array")) return invalid;
                        return c.expect(x.args[1], m.int, false);
                    }
                    const array_length = std.mem.eql(u8, name, array_length_read);
                    if (array_length or std.mem.eql(u8, name, length_read)) {
                        if (c.p.stage != .owned or x.args.len != 1 or ty != m.int) return invalid;
                        const input = try c.use(x.args[0], false);
                        const type_name = c.p.types[input].name;
                        if (array_length) {
                            if (!std.mem.startsWith(u8, type_name, "0closures.Array")) return invalid;
                        } else if (input != m.string and !std.mem.eql(u8, type_name, "flint/bytes.Bytes")) return invalid;
                        return;
                    }
                    inline for (array_reads, 0..) |read, kind| {
                        const borrowed = std.mem.eql(u8, name, read ++ "_borrow");
                        if (borrowed or std.mem.eql(u8, name, read)) {
                            if (borrowed != (c.p.stage == .owned) or x.args.len != 2 or m.managed(ty) != (kind == 2) or (kind == 0 and ty != m.int)) return invalid;
                            const array = try c.use(x.args[0], !borrowed);
                            if (!std.mem.startsWith(u8, c.p.types[array].name, "0closures.Array")) return invalid;
                            try c.expect(x.args[1], m.int, false);
                            return;
                        }
                    }
                    const suffix = std.mem.eql(u8, name, "fl_suffix");
                    if (suffix or std.mem.eql(u8, name, "fl_string_starts_with")) {
                        if (x.args.len != 2 or ty != (if (suffix) m.string else m.boolean)) return invalid;
                        try c.expect(x.args[0], m.string, true);
                        try c.expect(x.args[1], if (suffix) m.int else m.string, true);
                        return;
                    }
                    const borrowed = std.mem.eql(u8, name, text_read ++ "_borrow");
                    if (borrowed or std.mem.eql(u8, name, text_read)) {
                        if ((borrowed and c.p.stage != .owned) or x.args.len != 3) return invalid;
                        // flint/bytes cuts Bytes, which have the layout of a String.
                        if (ty != m.string and !std.mem.eql(u8, c.p.types[ty].name, "flint/bytes.Bytes")) return invalid;
                        try c.expect(x.args[0], ty, !borrowed);
                        for (x.args[1..]) |v| try c.expect(v, m.int, false);
                        return;
                    }
                    if (std.mem.eql(u8, name, byte_read)) {
                        if (c.p.stage != .owned) return invalid;
                        if (x.args.len != 3 or ty != m.int) return invalid;
                        // flint/structure reads a String, which has the layout of Bytes.
                        const bytes = try c.use(x.args[0], false);
                        if (bytes != m.string and !std.mem.eql(u8, c.p.types[bytes].name, "flint/bytes.Bytes")) return invalid;
                        for (x.args[1..]) |v| try c.expect(v, m.int, false);
                        return;
                    }
                    const params = c.f.blocks[0].params;
                    if (ty != c.f.result or x.args.len != params.len) return invalid;
                    for (x.args, params) |arg, v| try c.expect(arg, c.f.values[v], true);
                },
                .function => |id| {
                    if (id >= c.p.functions.len) return invalid;
                    const f = c.p.functions[id];
                    const params = f.blocks[0].params;
                    if (ty != f.result or x.args.len != params.len) return invalid;
                    // Read the loans last. An owner that the same call
                    // consumes can't also lend.
                    for (x.args, params) |arg, v| if (!f.lent(v)) try c.expect(arg, f.values[v], true);
                    for (x.args, params) |arg, v| if (f.lent(v)) try c.expect(arg, f.values[v], false);
                },
                .builtin => |b| {
                    try c.args(x.args, switch (b) {
                        .read_line => &.{},
                        .print, .println, .print_error, .println_error => &.{m.string},
                        .concat => {
                            if (ty != m.string or x.args.len < 2) return invalid;
                            for (x.args) |v| try c.expect(v, m.string, true);
                            return;
                        },
                        .str_eq => &.{ m.string, m.string },
                    });
                    switch (b) {
                        .read_line => {
                            const t = c.p.types[ty];
                            if (!std.mem.eql(u8, t.name, "Result") or t.variants.len != 2 or !std.mem.eql(Ty, t.variants[0], &.{m.string}) or !std.mem.eql(Ty, t.variants[1], &.{m.string})) return invalid;
                        },
                        .print, .println, .print_error, .println_error => if (ty != m.nil) return invalid,
                        .concat => unreachable,
                        .str_eq => if (ty != m.boolean) return invalid,
                    }
                },
            },
            .make => |x| {
                try c.args(x.args, try c.fields(ty, x.tag));
                try c.tags.put(a, out, x.tag);
            },
            .tag => |v| if (try c.use(v, false) <= m.float or ty != m.int) return invalid,
            .field => |x| {
                const t = try c.use(x.base, false);
                if (x.borrowed and (c.p.stage != .owned or !m.managed(ty) or c.lender(x.base) != null)) return invalid;
                const ts = try c.fields(t, x.tag);
                if (x.index >= ts.len or ts[x.index] != ty) return invalid;
                // A common record field needs no tag proof: every possible
                // layout must contain the same type at this exact index.
                if (c.tags.get(x.base) != x.tag) for (c.p.types[t].variants) |layout| {
                    if (x.index >= layout.len or layout[x.index] != ty) return invalid;
                };
            },
            .copy => |v| {
                if (c.p.stage != .owned or !m.managed(ty)) return invalid;
                try c.expect(v, ty, false);
                c.origin[out] = c.origin[v];
                if (c.tags.get(v)) |tag| try c.tags.put(a, out, tag);
            },
            .drop => unreachable,
        }
    }
};

fn renamed(a: Allocator, names: []const V, args: []const V) ![]const V {
    const result = try a.alloc(V, args.len);
    for (args, result) |arg, *v| v.* = names[arg];
    return result;
}

// Paraskevopoulou, Verified Optimizations for Functional Languages, §4.3.1:
// fold a projection to its already evaluated argument. Core is strict SSA,
// so even unused fields keep their effects and traps. Do this before liveness
// so repeated projections get exactly the copies their consumers require.
fn foldProducts(a: Allocator, types: []const m.Type, f: *m.Function, ids: []const usize) !void {
    var boxes: std.AutoHashMapUnmanaged(V, []const V) = .empty;
    for (ids) |id| {
        const b = f.blocks[id];
        for (b.insts) |i| switch (i.op) {
            .make => |x| {
                for (x.args) |v| _ = boxes.remove(v);
                const out = i.out.?;
                if (x.args.len != 0 and types[f.values[out]].variants.len == 1) try boxes.put(a, out, x.args);
            },
            .call => |x| for (x.args) |v| {
                _ = boxes.remove(v);
            },
            // Verified arithmetic and branch conditions are scalar. Only
            // tag and field can otherwise observe a box within a block.
            .constant, .literal, .neg, .binary, .tag, .field => {},
            .copy, .drop => unreachable,
        };
        if (b.term == .ret) _ = boxes.remove(b.term.ret);
        for (edges(b.term)) |edge| if (edge) |e| {
            for (e.args) |v| _ = boxes.remove(v);
        };
    }
    if (boxes.count() == 0) return;

    // Leave cached Core untouched. Number surviving definitions densely in
    // dominance order; an eliminated projection takes its source's number.
    const names = try a.alloc(V, f.values.len);
    const values = try a.alloc(Ty, f.values.len);
    const blocks = try a.dupe(m.Block, f.blocks);
    var n: V = 0;
    for (ids) |id| {
        const b = &blocks[id];
        for (b.params) |v| {
            names[v] = n;
            values[n] = f.values[v];
            n += 1;
        }
        b.params = try renamed(a, names, b.params);
        const insts = try a.alloc(m.Inst, b.insts.len);
        var kept: usize = 0;
        for (b.insts) |original| {
            var i = original;
            const out = i.out.?;
            switch (i.op) {
                .make => |*x| {
                    if (boxes.contains(out)) continue;
                    x.args = try renamed(a, names, x.args);
                },
                .field => |*x| {
                    if (boxes.get(x.base)) |fields| {
                        names[out] = names[fields[x.index]];
                        continue;
                    }
                    x.base = names[x.base];
                },
                .tag => |v| i.op = if (boxes.contains(v)) .{ .constant = 0 } else .{ .tag = names[v] },
                .call => |*x| x.args = try renamed(a, names, x.args),
                .binary => |*x| {
                    x.lhs = names[x.lhs];
                    x.rhs = names[x.rhs];
                },
                .neg => |v| i.op.neg = names[v],
                .constant, .literal => {},
                .copy, .drop => unreachable,
            }
            names[out] = n;
            values[n] = f.values[out];
            i.out = n;
            n += 1;
            insts[kept] = i;
            kept += 1;
        }
        b.insts = insts[0..kept];
        switch (b.term) {
            .ret => |v| b.term.ret = names[v],
            .jump => |*e| e.args = try renamed(a, names, e.args),
            .branch => |*br| {
                br.cond = names[br.cond];
                br.yes.args = try renamed(a, names, br.yes.args);
                br.no.args = try renamed(a, names, br.no.args);
            },
            .unreachable_case => {},
        }
    }
    f.values = values[0..n];
    f.blocks = blocks;
}

// specialize.zig names every closure dispatcher with this prefix.
pub const dispatcher = std.fmt.comptimePrint("fl_0{x}_apply", .{"0closures"});

// Rewriting a function leaves several versions of its blocks behind, and the
// build arena frees nothing until the end. Passes rewrite in an arena of their
// own, then copy the result out.
pub fn copy(a: Allocator, f: m.Function) !m.Function {
    var out = f;
    out.symbol = try a.dupe(u8, f.symbol);
    out.borrowed = try a.dupe(bool, f.borrowed);
    out.values = try a.dupe(Ty, f.values);
    const blocks = try a.dupe(m.Block, f.blocks);
    for (blocks) |*b| {
        b.params = try a.dupe(V, b.params);
        const insts = try a.dupe(m.Inst, b.insts);
        for (insts) |*i| switch (i.op) {
            inline .call, .make => |*x| x.args = try a.dupe(V, x.args),
            else => {},
        };
        b.insts = insts;
        switch (b.term) {
            .jump => |*e| e.args = try a.dupe(V, e.args),
            .branch => |*x| {
                x.yes.args = try a.dupe(V, x.yes.args);
                x.no.args = try a.dupe(V, x.no.args);
            },
            else => {},
        }
    }
    out.blocks = blocks;
    return out;
}

pub fn copyTypes(a: Allocator, types: []const m.Type) ![]m.Type {
    const out = try a.dupe(m.Type, types);
    for (out) |*t| {
        const variants = try a.dupe([]const Ty, t.variants);
        for (variants) |*fields| fields.* = try a.dupe(Ty, fields.*);
        t.variants = variants;
    }
    return out;
}

// Remove the boxes that one function builds and takes apart.
pub fn simplify(a: Allocator, types: []const m.Type, f: *m.Function) !void {
    try @import("joins.zig").run(a, types, f);
    try foldProducts(a, types, f, try order(a, f.*));
}

pub fn own(a: Allocator, p: m.Program) !m.Program {
    if (p.stage != .core) return invalid;
    try verify(a, p);
    const functions = try a.dupe(m.Function, p.functions);
    var work = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer work.deinit();
    for (functions) |*f| {
        _ = work.reset(.retain_capacity);
        const w = work.allocator();
        try simplify(w, p.types, f);
        const ids = try order(w, f.*);
        const lent = try views(w, f.*, ids, p.stage);
        const owner = try w.alloc(?V, f.values.len);
        @memset(owner, null);
        for (f.blocks) |b| for (b.insts) |i| if (i.out) |v| {
            owner[v] = projected(i);
        };
        var pass = Pass{ .owner = owner, .a = w, .f = f.*, .types = .empty, .blocks = .empty, .live = try Set.initEmpty(w, f.values.len), .lent = lent, .counted = try countedValues(w, f.*, ids, lent) };
        try pass.types.appendSlice(w, f.values);
        try pass.blocks.appendSlice(w, f.blocks);
        std.mem.reverse(usize, ids);
        const extra = try w.alloc([]const V, ids.len);
        for (ids) |id| {
            var b = f.blocks[id];
            // Koka's Parc pass (DESIGN §14) walks backwards. With no loop
            // edges, all successor live-ins are final when we reach a block.
            pass.live.unsetAll();
            var rev: std.ArrayList(m.Inst) = .empty;
            switch (b.term) {
                .ret => |*v| v.* = (try pass.move(&rev, b.loc, &.{v.*}))[0],
                .jump => |*e| e.args = try pass.move(&rev, b.loc, try std.mem.concat(w, V, &.{ e.args, extra[e.block] })),
                .branch => |*br| {
                    for ([_]*m.Edge{ &br.yes, &br.no }) |e| {
                        e.args = try std.mem.concat(w, V, &.{ e.args, extra[e.block] });
                        for (e.args) |arg| pass.observe(arg);
                    }
                    try pass.balance(&br.yes, b.loc);
                    try pass.balance(&br.no, b.loc);
                },
                .unreachable_case => {},
            }
            var it = std.mem.reverseIterator(b.insts);
            while (it.next()) |inst| {
                try pass.define(&rev, inst.loc, inst.out.?);
                const index = rev.items.len;
                try rev.append(w, inst);
                switch (inst.op) {
                    .call => |x| if (readTarget(p, x.target)) |symbol| {
                        // Like tag and field below, read first and discharge
                        // each dead input once, even for equal(s, s).
                        rev.items[index].op.call = .{ .target = .{ .foreign = if (pass.lends(inst.out.?)) item_view else symbol }, .args = try w.dupe(V, x.args) };
                        for (x.args) |v| if (pass.counted.isSet(v) and !pass.live.isSet(v)) {
                            try rev.insert(w, index, drop(inst.loc, v));
                            pass.observe(v);
                        };
                    } else if (pass.reader(p, x)) |target| {
                        const args = try w.dupe(V, x.args);
                        rev.items[index].op.call = .{ .target = .{ .function = target }, .args = args };
                        // The callee leaves a last use here, so release it afterwards.
                        for (args, p.functions[target].borrowed) |v, loan| if (loan and pass.counted.isSet(v) and !pass.live.isSet(v)) {
                            try rev.insert(w, index, drop(inst.loc, v));
                            pass.observe(v);
                        };
                        for (args, p.functions[target].borrowed) |*v, loan| if (!loan) {
                            v.* = (try pass.move(&rev, inst.loc, &.{v.*}))[0];
                        };
                    } else {
                        const args = try pass.move(&rev, inst.loc, x.args);
                        rev.items[index].op.call.args = args;
                    },
                    .make => |x| {
                        const args = try pass.move(&rev, inst.loc, x.args);
                        rev.items[index].op.make.args = args;
                    },
                    // The last observation releases the box *after* the read.
                    .tag, .field => {
                        const v = if (inst.op == .tag) inst.op.tag else inst.op.field.base;
                        if (inst.op == .field and pass.lends(inst.out.?)) rev.items[index].op.field.borrowed = true;
                        if (pass.counted.isSet(v) and !pass.live.isSet(v)) try rev.insert(w, index, drop(inst.loc, v));
                        pass.observe(v);
                    },
                    else => {},
                }
            }
            for (b.params) |v| try pass.define(&rev, b.loc, v);
            std.mem.reverse(m.Inst, rev.items);
            b.insts = borrowFields(rev.items);
            // Only counted values need explicit ownership transfers. Scalars
            // and immortal constants remain visible through SSA dominance.
            extra[id] = try pass.forward(&b);
            pass.blocks.items[id] = b;
        }
        f.blocks = pass.blocks.items;
        f.values = pass.types.items;
        f.* = try copy(a, f.*);
    }
    const result = m.Program{ .types = try copyTypes(a, p.types), .functions = functions, .stage = .owned };
    try verify(a, result);
    for (functions) |f| for (@constCast(f.blocks)) |*b| {
        b.insts = try writeCuts(a, p, @constCast(b.insts));
    };
    return result;
}

// Write a piece of a string without allocating the piece: a small case of
// deforestation (Wadler, doi:10.1016/0304-3975(90)90147-A). Only releases
// come between the two calls, so the write can move up to the cut.
fn writeCuts(a: Allocator, p: m.Program, insts: []m.Inst) ![]m.Inst {
    var n: usize = 0;
    var cut: ?usize = null;
    for (insts) |inst| {
        if (inst.op == .call) {
            const call = inst.op.call;
            if (cut) |i| if (isForeign(p, call.target, "fl_writer_write") and call.args[1] == insts[i].out.?) {
                const args = try std.mem.concat(a, V, &.{ call.args[0..1], insts[i].op.call.args });
                insts[i] = .{ .loc = inst.loc, .out = inst.out, .op = .{ .call = .{ .target = .{ .foreign = "fl_writer_cut" }, .args = args } } };
                cut = null;
                continue;
            };
            cut = if (isForeign(p, call.target, "fl_string_cut_borrow")) n else null;
        } else if (inst.op != .drop) cut = null;
        insts[n] = inst;
        n += 1;
    }
    return insts[0..n];
}

pub fn isForeign(p: m.Program, target: m.Target, name: m.Str) bool {
    const t = if (target == .function) forwardingTarget(p.functions[target.function]) orelse return false else target;
    return t == .foreign and std.mem.eql(u8, t.foreign, name);
}

// LLVM can omit a projection's retain and all matching releases together.
// See Ullrich and de Moura (doi:10.1145/3412932.3412935) and Lorenzen and
// Leijen (doi:10.1145/3547634). Unlike local Owned loans, these can follow
// a match across guards. Never change the verified graph or move a load.
// Don't extend a loan across a tail loop: holding the list until the loop
// returns keeps dead cells alive, which Perceus avoids
// (doi:10.1145/3453483.3454032). bench/llvm-pipeline.md has the cost.
pub fn observations(a: Allocator, functions: []const m.Function, f: m.Function, ids: []const usize) !struct { loans: Set, apart: Set } {
    const incoming = try a.alloc(usize, f.blocks.len);
    @memset(incoming, 0);
    for (f.blocks) |b| for (edges(b.term)) |maybe| if (maybe) |e| {
        incoming[e.block] += 1;
    };

    // Only a single incoming edge preserves identity. A join, copy or
    // consuming use on *either* arm vetoes the original loan everywhere.
    const source = try a.alloc(V, f.values.len);
    for (source, 0..) |*v, i| v.* = @intCast(i);
    const root = try a.dupe(V, source);
    const live = try a.alloc(usize, f.values.len);
    @memset(live, f.blocks.len);
    var loans = try Set.initEmpty(a, f.values.len);
    var apart = try Set.initEmpty(a, f.values.len);
    for (ids) |id| {
        const b = f.blocks[id];
        for (b.params) |v| live[source[v]] = id;
        for (b.insts, 0..) |inst, i| {
            if (inst.out) |v| live[v] = id;
            // Registers can replace the box that a call returns only when its
            // uses are all tags, fields and drops, and for a line, when its
            // match is immediate. The same escape checks as projection loans
            // apply to the entire tree.
            if (inst.op == .call and inst.op.call.target == .function and functions[inst.op.call.target.function].pair != null) apart.set(inst.out.?);
            if (inst.op == .call and inst.op.call.target == .builtin and inst.op.call.target.builtin == .read_line and i + 1 < b.insts.len) {
                const next = b.insts[i + 1].op;
                if (next == .tag and next.tag == inst.out.?) apart.set(inst.out.?);
            }
            switch (inst.op) {
                .field => |x| {
                    const v = inst.out.?;
                    if (x.borrowed) {
                        // A local loan cannot itself guarantee a lifetime,
                        // but the box that it came from can.
                        root[v] = root[source[x.base]];
                        live[v] = f.blocks.len;
                    } else if (m.managed(f.values[v])) {
                        root[v] = root[source[x.base]];
                        loans.set(v);
                    }
                },
                .drop => |v| {
                    // Owned discharges every counted reference on every
                    // path. Require its outermost box to be present through
                    // this discharge, including failure-edge cleanup blocks.
                    const s = source[v];
                    if (live[root[s]] != id and !f.lent(root[s])) loans.unset(s);
                    live[s] = f.blocks.len;
                },
                .copy => |v| {
                    loans.unset(source[v]);
                    apart.unset(source[v]);
                },
                .call => |x| for (x.args, 0..) |v, k| {
                    apart.unset(source[v]);
                    // A read takes nothing. The drop above still requires a
                    // live root after it.
                    if (observes(x.target) or (x.target == .function and lends(functions[x.target.function], k))) continue;
                    loans.unset(source[v]);
                    live[source[v]] = f.blocks.len;
                },
                .make => |x| for (x.args) |v| {
                    loans.unset(source[v]);
                    apart.unset(source[v]);
                    live[source[v]] = f.blocks.len;
                },
                else => {},
            }
        }
        if (b.term == .ret) {
            loans.unset(source[b.term.ret]);
            apart.unset(source[b.term.ret]);
        }
        for (edges(b.term)) |maybe| if (maybe) |e| {
            for (e.args, f.blocks[e.block].params) |arg, param| {
                if (incoming[e.block] == 1) {
                    source[param] = source[arg];
                } else {
                    loans.unset(source[arg]);
                    apart.unset(source[arg]);
                }
            }
        };
    }
    for (source, 0..) |s, v| if (loans.isSet(s)) {
        loans.set(v);
    };
    return .{ .loans = loans, .apart = apart };
}

fn lends(f: m.Function, i: usize) bool {
    return f.borrowed.len != 0 and f.borrowed[i];
}

// A field followed by a local drop has no consuming use. Look only through
// observations, never through a transfer or a call that could release its
// parent. Keep loan chains out of the verifier by stopping at the next field.
fn borrowFields(insts: []m.Inst) []m.Inst {
    var n: usize = 0;
    var candidate: ?usize = null;
    var pos: usize = 0;
    while (pos < insts.len) : (pos += 1) {
        const inst = insts[pos];
        switch (inst.op) {
            .field => candidate = n,
            .drop => |v| if (candidate) |i| {
                if (insts[i].out == v) {
                    insts[i].op.field.borrowed = true;
                    candidate = null;
                    continue;
                }
                if (insts[i].op.field.base == v) {
                    candidate = null;
                    // Nested pattern: keep the parent instead of the child
                    // through a contiguous run of projections. No intervening
                    // call can observe the delayed release. The grandchildren
                    // are still owned and can escape independently.
                    const child = insts[i].out.?;
                    var end = pos + 1;
                    while (end < insts.len and insts[end].op == .field and insts[end].op.field.base == child) end += 1;
                    if (end < insts.len and insts[end].op == .drop and insts[end].op.drop == child) {
                        insts[i].op.field.borrowed = true;
                        for (insts[pos + 1 .. end]) |projection| {
                            insts[n] = projection;
                            n += 1;
                        }
                        pos = end;
                    }
                }
            },
            .call => |call| if (!observes(call.target)) {
                candidate = null;
            },
            .make => candidate = null,
            else => {},
        }
        insts[n] = inst;
        n += 1;
    }
    return insts[0..n];
}

fn drop(loc: m.Loc, v: V) m.Inst {
    return .{ .loc = loc, .out = null, .op = .{ .drop = v } };
}

const Pass = struct {
    a: Allocator,
    f: m.Function,
    types: std.ArrayList(Ty),
    blocks: std.ArrayList(m.Block),
    live: Set,
    counted: Set,
    lent: Set,
    // The box or array that each value was read out of.
    owner: []const ?V,

    // The box still holds a reference to what was read out of it.
    fn held(s: *Pass, v: V) bool {
        var at = s.owner[v];
        while (at) |base| : (at = s.owner[base]) if (s.live.isSet(base)) return true;
        return false;
    }

    fn lends(s: *Pass, v: V) bool {
        return v < s.lent.capacity() and s.lent.isSet(v);
    }

    // Borrow when the caller keeps the values, or has only a loan. A last
    // use must give up its owner: the callee can take fields out of the box
    // and update them in place, where a loan would make it copy them. It can't
    // when a live box shares the value, so lend that and release it afterwards.
    fn reader(s: *Pass, p: m.Program, call: anytype) ?u32 {
        if (call.target != .function) return null;
        if (p.functions[call.target.function].borrowed.len != 0) return call.target.function;
        const id = p.functions[call.target.function].reader orelse return null;
        var kept = false;
        for (call.args, p.functions[id].borrowed) |v, loan| if (loan) {
            if (s.counted.isSet(v) and !s.live.isSet(v) and !s.held(v)) return null;
            kept = kept or s.counted.isSet(v) or s.lends(v);
        };
        return if (kept) id else null;
    }
    fn fresh(s: *Pass, v: V) !V {
        const id: V = @intCast(s.types.items.len);
        try s.types.append(s.a, s.types.items[v]);
        return id;
    }
    fn observe(s: *Pass, v: V) void {
        if (s.counted.isSet(v)) s.live.set(v);
    }
    fn define(s: *Pass, rev: *std.ArrayList(m.Inst), loc: m.Loc, v: V) !void {
        if (s.counted.isSet(v) and !s.live.isSet(v)) try rev.append(s.a, drop(loc, v));
        s.live.unset(v);
    }
    fn move(s: *Pass, rev: *std.ArrayList(m.Inst), loc: m.Loc, args: []const V) ![]V {
        const result = try s.a.dupe(V, args);
        for (result) |*v| {
            if (s.live.isSet(v.*) or s.lends(v.*)) {
                const out = try s.fresh(v.*);
                try rev.append(s.a, .{ .loc = loc, .out = out, .op = .{ .copy = v.* } });
                v.* = out;
            } else s.observe(v.*);
        }
        return result;
    }
    // Both edges start with the same owners. Only split an edge when it
    // needs its own retains or releases, never for a mere permutation.
    fn balance(s: *Pass, e: *m.Edge, loc: m.Loc) !void {
        const union_live = s.live;
        s.live = try Set.initEmpty(s.a, union_live.capacity());
        defer s.live = union_live;
        var rev: std.ArrayList(m.Inst) = .empty;
        const args = try s.move(&rev, loc, e.args);
        var it = union_live.iterator(.{});
        while (it.next()) |v| if (!s.live.isSet(v)) {
            try rev.append(s.a, drop(loc, @intCast(v)));
        };
        if (rev.items.len == 0) return;
        std.mem.reverse(m.Inst, rev.items);
        var bridge = m.Block{ .loc = loc, .insts = rev.items, .term = .{ .jump = .{ .block = e.block, .args = args } } };
        s.live = union_live;
        e.* = .{ .block = @intCast(s.blocks.items.len), .args = try s.forward(&bridge) };
        try s.blocks.append(s.a, bridge);
    }
    fn forward(s: *Pass, b: *m.Block) ![]const V {
        const count = s.live.count();
        if (count == 0) return &.{};
        const original = try s.a.alloc(V, count);
        const params = try s.a.alloc(V, b.params.len + count);
        @memcpy(params[0..b.params.len], b.params);
        var map = std.AutoHashMap(V, V).init(s.a);
        var it = s.live.iterator(.{});
        for (original, params[b.params.len..]) |*v, *param| {
            v.* = @intCast(it.next().?);
            param.* = try s.fresh(v.*);
            try map.put(v.*, param.*);
        }
        b.params = params;
        // All instructions and operand arrays here are private copies made
        // by move, balance or the reverse scan. Never mutate the Core graph.
        for (@constCast(b.insts)) |*i| switch (i.op) {
            inline .call, .make => |x| rename(map, x.args),
            .tag, .copy, .drop => |*v| v.* = map.get(v.*) orelse v.*,
            .field => |*x| x.base = map.get(x.base) orelse x.base,
            else => {},
        };
        if (b.term == .ret) b.term.ret = map.get(b.term.ret) orelse b.term.ret;
        for (edges(b.term)) |maybe| if (maybe) |e| rename(map, e.args);
        return original;
    }
    fn rename(map: std.AutoHashMap(V, V), args: []const V) void {
        for (@constCast(args)) |*v| v.* = map.get(v.*) orelse v.*;
    }
};

// Keep source paths, line numbers and addresses out of the dump. Numeric
// type IDs distinguish Result instantiations with the same display name.
pub fn print(p: m.Program, w: *std.Io.Writer) !void {
    try w.print("{s}\n", .{@tagName(p.stage)});
    for (p.types, 0..) |t, id| {
        try w.print("type t{d} {s}", .{ id, t.name });
        for (t.variants, 0..) |fields, tag| {
            try w.print(" {d}(", .{tag});
            for (fields, 0..) |ty, j| {
                if (j != 0) try w.writeAll(", ");
                try w.print("t{d}", .{ty});
            }
            try w.writeAll(")");
        }
        try w.writeAll("\n");
    }
    for (p.functions) |f| {
        try w.print("fn @{s} -> t{d}\n", .{ f.symbol, f.result });
        for (f.blocks, 0..) |b, id| {
            try w.print("  b{d}", .{id});
            try operands(w, b.params, f.values);
            try w.writeAll(":\n");
            for (b.insts) |i| {
                try w.writeAll("    ");
                if (i.out) |v| try w.print("%{d}:t{d} = ", .{ v, f.values[v] });
                try w.writeAll(@tagName(i.op));
                switch (i.op) {
                    .constant => |k| try w.print(" {d}", .{k}),
                    .literal => |s| try w.print(" \"{f}\"", .{std.zig.fmtString(s)}),
                    .neg, .tag, .copy, .drop => |v| try w.print(" %{d}", .{v}),
                    .binary => |x| try w.print(" {s} %{d}, %{d}", .{ @tagName(x.op), x.lhs, x.rhs }),
                    .field => |x| try w.print("{s} %{d} {d}.{d}", .{ if (x.borrowed) " borrow" else "", x.base, x.tag, x.index }),
                    .call => |x| {
                        switch (x.target) {
                            .builtin => |builtin| try w.print(" {s}", .{@tagName(builtin)}),
                            .foreign => |symbol| try w.print(" extern {s}", .{symbol}),
                            .function => |idx| try w.print(" @{s}", .{p.functions[idx].symbol}),
                        }
                        try operands(w, x.args, null);
                    },
                    .make => |x| {
                        try w.print(" {d}", .{x.tag});
                        try operands(w, x.args, null);
                    },
                }
                try w.writeAll("\n");
            }
            try w.print("    {s}", .{@tagName(b.term)});
            switch (b.term) {
                .ret => |v| try w.print(" %{d}", .{v}),
                .branch => |br| try w.print(" %{d}", .{br.cond}),
                else => {},
            }
            for (edges(b.term)) |maybe| if (maybe) |e| {
                try w.print(" b{d}", .{e.block});
                try operands(w, e.args, null);
            };
            try w.writeAll("\n");
        }
    }
}

fn operands(w: *std.Io.Writer, args: []const V, types: ?[]const Ty) !void {
    try w.writeAll("(");
    for (args, 0..) |v, j| {
        if (j != 0) try w.writeAll(", ");
        try w.print("%{d}", .{v});
        if (types) |ts| try w.print(":t{d}", .{ts[v]});
    }
    try w.writeAll(")");
}

const loc0 = m.Loc{ .path = "test", .line = 1, .column = 1 };
const types0 = [_]m.Type{ .{ .name = "Int" }, .{ .name = "Bool" }, .{ .name = "Nil" }, .{ .name = "String" }, .{ .name = "Float" }, .{ .name = "Result", .variants = &.{ &.{m.int}, &.{m.string} } } };

test "projection loans require a live owner on both edges and retain escaping leaves" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const types = types0 ++ [_]m.Type{.{ .name = "Node", .variants = &.{&.{6}} }};
    var miss = [_]m.Inst{ drop(loc0, 7), drop(loc0, 6) };
    var blocks = [_]m.Block{
        .{ .loc = loc0, .params = &.{ 0, 1 }, .insts = &.{
            .{ .loc = loc0, .out = 2, .op = .{ .field = .{ .base = 0, .tag = 0, .index = 0 } } },
        }, .term = .{ .branch = .{ .cond = 1, .yes = .{ .block = 1, .args = &.{ 0, 2 } }, .no = .{ .block = 2, .args = &.{ 0, 2 } } } } },
        .{ .loc = loc0, .params = &.{ 3, 4 }, .insts = &.{
            .{ .loc = loc0, .out = 5, .op = .{ .field = .{ .base = 4, .tag = 0, .index = 0 } } },
            drop(loc0, 4),
            drop(loc0, 3),
        }, .term = .{ .ret = 5 } },
        .{ .loc = loc0, .params = &.{ 6, 7 }, .insts = &miss, .term = .unreachable_case },
    };
    const f = m.Function{ .symbol = "nested", .result = 6, .values = &.{ 6, m.boolean, 6, 6, 6, 6, 6, 6 }, .blocks = &blocks };
    const p = m.Program{ .stage = .owned, .types = &types, .functions = &.{f} };
    const ids = try order(a, f);
    try verify(a, p);
    const loans = (try observations(a, &.{}, f, ids)).loans;
    try std.testing.expectEqual(3, loans.count());
    for ([_]V{ 2, 4, 7 }) |v| try std.testing.expect(loans.isSet(v));

    // A call that only reads the child, or that lends it to a reader, leaves
    // the loan alone. One that takes it ends the loan on both arms.
    const on_hit = blocks[1].insts;
    const reader = m.Function{ .symbol = "reader", .result = m.boolean, .values = &.{ 6, 6 }, .blocks = &.{}, .borrowed = &.{ true, false } };
    const calls = [_]struct { target: m.Target, args: []const V, loans: usize }{
        .{ .target = .{ .foreign = eq_read }, .args = &.{ 4, 4 }, .loans = 3 },
        .{ .target = .{ .function = 0 }, .args = &.{ 4, 5 }, .loans = 3 },
        .{ .target = .{ .function = 0 }, .args = &.{ 5, 4 }, .loans = 0 },
        .{ .target = .{ .builtin = .str_eq }, .args = &.{ 4, 4 }, .loans = 0 },
    };
    var calling = f;
    calling.values = &.{ 6, m.boolean, 6, 6, 6, 6, 6, 6, m.boolean };
    for (calls) |x| {
        blocks[1].insts = try std.mem.concat(a, m.Inst, &.{ on_hit[0..1], &.{.{ .loc = loc0, .out = 8, .op = .{ .call = .{ .target = x.target, .args = x.args } } }}, on_hit[1..] });
        try std.testing.expectEqual(x.loans, (try observations(a, &.{reader}, calling, ids)).loans.count());
    }
    blocks[1].insts = on_hit;

    // Releasing the root first, or returning the child on the miss alone,
    // must also disable the loan on the successful arm.
    std.mem.swap(m.Inst, &miss[0], &miss[1]);
    try verify(a, p);
    try std.testing.expectEqual(0, (try observations(a, &.{}, f, ids)).loans.count());
    blocks[2].insts = miss[0..1];
    blocks[2].term = .{ .ret = 7 };
    try verify(a, p);
    try std.testing.expectEqual(0, (try observations(a, &.{}, f, ids)).loans.count());

    // The success and miss parameters have different SSA names but refer
    // to the same projection. Reject a retained alias on just one edge.
    blocks[2].insts = &.{drop(loc0, 7)};
    blocks[2].term = .{ .ret = 6 };
    blocks[1].insts = &.{
        .{ .loc = loc0, .out = 5, .op = .{ .copy = 4 } },
        drop(loc0, 4),
        drop(loc0, 3),
    };
    try verify(a, p);
    try std.testing.expectEqual(0, (try observations(a, &.{}, f, ids)).loans.count());
}

test "a borrowed string needs its box until the last read and cannot be transferred" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const types = types0 ++ [_]m.Type{.{ .name = "Label", .variants = &.{&.{m.string}} }};
    var insts = [_]m.Inst{
        .{ .loc = loc0, .out = 1, .op = .{ .field = .{ .base = 0, .tag = 0, .index = 0, .borrowed = true } } },
        .{ .loc = loc0, .out = 2, .op = .{ .call = .{ .target = .{ .foreign = eq_read }, .args = &.{ 1, 3 } } } },
        drop(loc0, 0),
        drop(loc0, 3),
    };
    var blocks = [_]m.Block{.{ .loc = loc0, .params = &.{ 0, 3 }, .insts = &insts, .term = .{ .ret = 2 } }};
    const p = m.Program{ .stage = .owned, .types = &types, .functions = &.{.{
        .symbol = "compare",
        .result = m.boolean,
        .values = &.{ 6, m.string, m.boolean, m.string },
        .blocks = &blocks,
    }} };
    try verify(a, p);
    std.mem.swap(m.Inst, &insts[1], &insts[2]);
    try std.testing.expectError(invalid, verify(a, p));
    std.mem.swap(m.Inst, &insts[1], &insts[2]);
    insts[1].op.call.target = .{ .builtin = .str_eq };
    blocks[0].insts = insts[0..3];
    try std.testing.expectError(invalid, verify(a, p));
}

test "DESIGN §14: four of sixteen branch pairs already transfer both owners" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pairs = [_][2]V{ .{ 1, 1 }, .{ 1, 2 }, .{ 2, 1 }, .{ 2, 2 } };
    for (pairs) |yes| for (pairs) |no| {
        const blocks = [_]m.Block{
            .{ .loc = loc0, .params = &.{ 0, 1, 2 }, .insts = &.{}, .term = .{ .branch = .{ .cond = 0, .yes = .{ .block = 1, .args = &yes }, .no = .{ .block = 1, .args = &no } } } },
            .{ .loc = loc0, .params = &.{ 3, 4 }, .insts = &.{.{ .loc = loc0, .out = 5, .op = .{ .call = .{ .target = .{ .builtin = .concat }, .args = &.{ 3, 4 } } } }}, .term = .{ .ret = 5 } },
        };
        var p = m.Program{ .types = &types0, .functions = &.{.{ .symbol = "pair", .result = m.string, .values = &.{ 1, 3, 3, 3, 3, 3 }, .blocks = &blocks }} };
        const owned = try own(a, p);
        p.stage = .owned;
        if (yes[0] != yes[1] and no[0] != no[1]) {
            try verify(a, p);
            try std.testing.expectEqual(2, owned.functions[0].blocks.len);
        } else try std.testing.expectError(invalid, verify(a, p));
        // Recover argument identities across the inserted bridge, so a swap
        // or a copy of the wrong owner cannot pass merely by balancing RC.
        const bs = owned.functions[0].blocks;
        for (edges(bs[0].term), [_][2]V{ yes, no }) |maybe, want| {
            const e = maybe.?;
            if (e.block == 1) {
                try std.testing.expectEqualSlices(V, &want, e.args);
            } else {
                const bridge = bs[e.block];
                const ids = try a.alloc(V, owned.functions[0].values.len);
                for (bridge.params, e.args) |v, arg| ids[v] = arg;
                for (bridge.insts) |i| if (i.op == .copy) {
                    ids[i.out.?] = ids[i.op.copy];
                };
                for (bridge.term.jump.args, want) |v, arg| try std.testing.expectEqual(arg, ids[v]);
            }
        }
    };
}

test "guarded projection forwards the owner only where needed and drops after borrowing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var blocks = [_]m.Block{
        .{ .loc = loc0, .params = &.{0}, .insts = &.{
            .{ .loc = loc0, .out = 1, .op = .{ .tag = 0 } },
            .{ .loc = loc0, .out = 2, .op = .{ .constant = 0 } },
            .{ .loc = loc0, .out = 3, .op = .{ .binary = .{ .op = .eq, .lhs = 1, .rhs = 2 } } },
        }, .term = .{ .jump = .{ .block = 3 } } },
        .{ .loc = loc0, .insts = &.{}, .term = .{ .ret = 2 } },
        .{ .loc = loc0, .insts = &.{.{ .loc = loc0, .out = 4, .op = .{ .field = .{ .base = 0, .tag = 0, .index = 0 } } }}, .term = .{ .ret = 4 } },
        .{ .loc = loc0, .insts = &.{}, .term = .{ .branch = .{ .cond = 3, .yes = .{ .block = 2 }, .no = .{ .block = 1 } } } },
    };
    const p = m.Program{ .types = &types0, .functions = &.{.{ .symbol = "unwrap", .values = &.{ 5, 0, 0, 1, 0 }, .result = 0, .blocks = &blocks }} };
    const bs = (try own(a, p)).functions[0].blocks;
    try std.testing.expectEqual(bs[2].params[0], bs[2].insts[1].op.drop);
    try std.testing.expect(bs[bs[3].term.branch.no.block].insts[0].op == .drop);
    std.mem.swap(m.Edge, &blocks[3].term.branch.yes, &blocks[3].term.branch.no);
    try std.testing.expectError(invalid, verify(a, p));
}

test "a join rejects non-dominating definitions, mistyped arguments and cycles" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var blocks = [_]m.Block{
        .{ .loc = loc0, .params = &.{ 0, 1 }, .insts = &.{}, .term = .{ .branch = .{ .cond = 0, .yes = .{ .block = 1 }, .no = .{ .block = 2, .args = &.{1} } } } },
        .{ .loc = loc0, .insts = &.{.{ .loc = loc0, .out = 2, .op = .{ .neg = 1 } }}, .term = .{ .jump = .{ .block = 2, .args = &.{2} } } },
        .{ .loc = loc0, .params = &.{3}, .insts = &.{}, .term = .{ .ret = 3 } },
    };
    const p = m.Program{ .types = &types0, .functions = &.{.{ .symbol = "sign", .values = &.{ 1, 0, 0, 0 }, .result = 0, .blocks = &blocks }} };
    _ = try own(a, p);
    blocks[2].term = .{ .ret = 2 };
    try std.testing.expectError(invalid, verify(a, p));
    blocks[2].term = .{ .ret = 3 };
    blocks[1].term.jump.args = &.{0};
    try std.testing.expectError(invalid, verify(a, p));
    blocks[1].term = .{ .jump = .{ .block = 1 } };
    try std.testing.expectError(invalid, verify(a, p));
}

test "a drop discharges exactly one obligation and cannot appear in Core" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var blocks = [_]m.Block{.{ .loc = loc0, .params = &.{ 0, 1 }, .insts = &.{drop(loc0, 0)}, .term = .{ .ret = 1 } }};
    var p = m.Program{ .types = &types0, .functions = &.{.{ .symbol = "second", .values = &.{ 3, 3 }, .result = 3, .blocks = &blocks }} };
    try std.testing.expectError(invalid, verify(a, p));
    p.stage = .owned;
    try verify(a, p);
    blocks[0].insts = &.{};
    try std.testing.expectError(invalid, verify(a, p));
    blocks[0].insts = &.{ drop(loc0, 0), drop(loc0, 0) };
    try std.testing.expectError(invalid, verify(a, p));
    blocks[0].insts = &.{ drop(loc0, 0), drop(loc0, 1) };
    try std.testing.expectError(invalid, verify(a, p));
}

test "a join needs a drop if even one incoming constructor has fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const types = types0 ++ [_]m.Type{.{ .name = "Option", .variants = &.{ &.{}, &.{m.int} } }};
    var other = m.Inst{ .loc = loc0, .out = 3, .op = .{ .make = .{ .tag = 0, .args = &.{} } } };
    const blocks = [_]m.Block{
        .{ .loc = loc0, .params = &.{ 0, 1 }, .insts = &.{.{ .loc = loc0, .out = 2, .op = .{ .make = .{ .tag = 0, .args = &.{} } } }}, .term = .{ .branch = .{ .cond = 0, .yes = .{ .block = 2, .args = &.{2} }, .no = .{ .block = 1 } } } },
        // joins.zig would remove a box that arrives by a plain jump.
        .{ .loc = loc0, .insts = (&other)[0..1], .term = .{ .branch = .{ .cond = 0, .yes = .{ .block = 2, .args = &.{3} }, .no = .{ .block = 2, .args = &.{3} } } } },
        .{ .loc = loc0, .params = &.{4}, .insts = &.{}, .term = .{ .ret = 1 } },
    };
    var p = m.Program{ .types = &types, .functions = &.{.{ .symbol = "choose", .values = &.{ m.boolean, m.int, 6, 6, 6 }, .result = m.int, .blocks = &blocks }} };
    try std.testing.expectEqual(0, (try own(a, p)).functions[0].blocks[2].insts.len);
    other.op.make = .{ .tag = 1, .args = &.{1} };
    try std.testing.expectEqual(4, (try own(a, p)).functions[0].blocks[2].insts[0].op.drop);
    p.stage = .owned;
    try std.testing.expectError(invalid, verify(a, p));
}

test "print stable local IDs, escaped strings and last uses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blocks = [_]m.Block{.{ .loc = loc0, .insts = &.{
        .{ .loc = loc0, .out = 0, .op = .{ .literal = "a\n\x00" } },
        .{ .loc = loc0, .out = 1, .op = .{ .call = .{ .target = .{ .builtin = .concat }, .args = &.{ 0, 0 } } } },
    }, .term = .{ .ret = 0 } }};
    const p = m.Program{ .types = types0[0..5], .functions = &.{.{ .symbol = "twice", .values = &.{ 3, 3 }, .result = 3, .blocks = &blocks }} };
    var out = std.Io.Writer.Allocating.init(a);
    try print(try own(a, p), &out.writer);
    try std.testing.expectEqualStrings(
        \\owned
        \\type t0 Int
        \\type t1 Bool
        \\type t2 Nil
        \\type t3 String
        \\type t4 Float
        \\fn @twice -> t3
        \\  b0():
        \\    %0:t3 = literal "a\n\x00"
        \\    %1:t3 = call concat(%0, %0)
        \\    drop %1
        \\    ret %0
        \\
    , out.written());
}
