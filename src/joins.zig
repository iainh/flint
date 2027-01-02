//! Case-of-case on the block graph. When a branch builds a box that a later
//! block only takes apart, jump past the tests that the constructor already
//! decides and pass its fields as block arguments. See Maurer et al.,
//! Compiling without Continuations, doi:10.1145/3062341.3062380, and GHC
//! 9.12.2's Simplify/Iteration.hs. Runs on verified Core, before ownership.
const std = @import("std");
const m = @import("model.zig");
const ir = @import("ir.zig");

const A = std.mem.Allocator;
const V = m.Value;
const List = std.ArrayList;
const Known = union(enum) { value: V, int: i64 };
const Env = std.AutoHashMapUnmanaged(V, Known);
const Where = struct { block: u32, make: ?*const m.Inst = null };

const max_work = 8_000_000;

pub fn run(a: A, types: []const m.Type, f: *m.Function) !void {
    // Most functions have no candidate. Check before building anything.
    const made = try a.alloc(bool, f.values.len);
    @memset(made, false);
    for (f.blocks) |b| for (b.insts) |i| {
        if (i.op == .make and i.op.make.args.len != 0) made[i.out.?] = true;
    };
    var found = false;
    for (f.blocks) |b| if (b.term == .jump) for (b.term.jump.args) |v| {
        found = found or made[v];
    };
    if (!found) return;
    // The callers work on one function at a time in an arena that keeps its
    // pages. Mapping new ones here took longer than the pass.
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var pass = Pass{ .a = a, .tmp = scratch.allocator(), .types = types };
    try pass.values.appendSlice(pass.a, f.values);
    try pass.blocks.appendSlice(pass.a, f.blocks);
    var changed = try pass.retest();
    // Each change removes a box from an edge or splits one parameter, then
    // reads the whole function again. Bound that work, so that a generated
    // match with thousands of arms keeps some boxes instead of stalling.
    var work: usize = 0;
    while (work < max_work) : (work += pass.blocks.items.len + pass.values.items.len) {
        _ = scratch.reset(.retain_capacity);
        if (try pass.step()) {
            changed = true;
            pass.stale = true;
        } else if (pass.stale) {
            // A later change can decide a test that stopped an earlier box.
            pass.rejected.clearRetainingCapacity();
            pass.stale = false;
        } else break;
    }
    if (changed) try pass.compact(f);
}

pub const Pass = struct {
    a: A,
    // Facts about one version of the function.
    tmp: A,
    types: []const m.Type,
    values: List(m.Ty) = .empty,
    blocks: List(m.Block) = .empty,
    where: []Where = &.{},
    uses: []u32 = &.{},
    ids: []const usize = &.{},
    rejected: std.AutoHashMapUnmanaged(V, void) = .empty,
    stale: bool = false,

    fn edges(t: *m.Term) [2]?*m.Edge {
        return switch (t.*) {
            .jump => |*e| .{ e, null },
            .branch => |*b| .{ &b.yes, &b.no },
            else => .{ null, null },
        };
    }

    pub fn operands(i: m.Inst, out: *[2]V) []const V {
        switch (i.op) {
            .constant, .literal => return &.{},
            .neg, .tag, .copy, .drop => |v| out[0] = v,
            .field => |x| out[0] = x.base,
            .binary => |x| {
                out.* = .{ x.lhs, x.rhs };
                return out;
            },
            inline .call, .make => |x| return x.args,
        }
        return out[0..1];
    }

    fn analyze(p: *Pass) !void {
        const a = p.tmp;
        p.where = try a.alloc(Where, p.values.items.len);
        p.uses = try a.alloc(u32, p.values.items.len);
        @memset(p.uses, 0);
        p.ids = try ir.order(a, .{ .symbol = "", .result = 0, .values = p.values.items, .blocks = p.blocks.items });
        for (p.ids) |id| {
            const b = &p.blocks.items[id];
            for (b.params) |v| p.where[v] = .{ .block = @intCast(id) };
            for (b.insts) |*i| {
                if (i.out) |v| p.where[v] = .{ .block = @intCast(id), .make = if (i.op == .make and i.op.make.args.len != 0) i else null };
                var two: [2]V = undefined;
                for (operands(i.*, &two)) |v| p.uses[v] += 1;
            }
            switch (b.term) {
                .ret => |v| p.uses[v] += 1,
                .branch => |x| p.uses[x.cond] += 1,
                else => {},
            }
            for (edges(&b.term)) |maybe| if (maybe) |e| for (e.args) |v| {
                p.uses[v] += 1;
            };
        }
    }

    // The blocks that top dominates. Without back edges, a block belongs when
    // all its predecessors do, and one pass in execution order is exact.
    fn below(p: *Pass, top: u32) ![]const bool {
        const inside = try p.tmp.alloc(bool, p.blocks.items.len);
        @memset(inside, true);
        inside[0] = top == 0;
        for (p.ids) |id| {
            if (id == top) inside[id] = true;
            for (edges(&p.blocks.items[id].term)) |maybe| if (maybe) |e| {
                inside[e.block] = inside[e.block] and inside[id];
            };
        }
        return inside;
    }

    fn resolve(env: Env, v: V) Known {
        return env.get(v) orelse .{ .value = v };
    }

    fn maker(p: *Pass, k: Known) ?*const m.Inst {
        return if (k == .value) p.where[k.value].make else null;
    }

    fn known(p: *Pass, env: *Env, i: m.Inst) !bool {
        const result: Known = switch (i.op) {
            .constant => |n| .{ .int = n },
            .tag => |v| .{ .int = (p.maker(resolve(env.*, v)) orelse return false).op.make.tag },
            .field => |x| blk: {
                const box = (p.maker(resolve(env.*, x.base)) orelse return false).op.make;
                if (box.tag != x.tag) return false;
                break :blk .{ .value = box.args[x.index] };
            },
            .binary => |x| blk: {
                const l = resolve(env.*, x.lhs);
                const r = resolve(env.*, x.rhs);
                if (l != .int or r != .int or (x.op != .eq and x.op != .ne)) return false;
                break :blk .{ .int = @intFromBool((l.int == r.int) == (x.op == .eq)) };
            },
            else => return false,
        };
        try env.put(p.tmp, i.out.?, result);
        return true;
    }

    fn bind(p: *Pass, env: *Env, e: m.Edge) !void {
        const params = p.blocks.items[e.block].params;
        const ks = try p.tmp.alloc(Known, params.len);
        for (e.args, ks) |v, *k| k.* = resolve(env.*, v);
        for (params, ks) |v, k| try env.put(p.tmp, v, k);
    }

    fn step(p: *Pass) !bool {
        try p.prune();
        try p.analyze();
        for (p.blocks.items, 0..) |b, id| {
            if (b.term != .jump) continue;
            for (b.term.jump.args) |v| {
                if (p.where[v].make == null or p.uses[v] != 1 or p.rejected.contains(v)) continue;
                if (try p.follow(@intCast(id), v)) return true;
                try p.rejected.put(p.a, v, {});
            }
        }
        return false;
    }

    const Test = struct { base: V, bit: u64, equal: bool };

    // A literal that fails, as in Ok(47), falls to the next arm, which tests
    // for Ok again. Jump past a test that the path has decided, so that the
    // tests under one constructor form one region. This gives the decision
    // tree of Maranget (2008), doi:10.1145/1411304.1411311, from tests in
    // source order.
    fn retest(p: *Pass) !bool {
        const a = p.tmp;
        try p.analyze();
        const defs = try a.alloc(?Op, p.values.items.len);
        @memset(defs, null);
        for (p.blocks.items) |b| for (b.insts) |i| {
            defs[i.out.?] = i.op;
        };
        const tests = try a.alloc(?Test, p.blocks.items.len);
        for (p.blocks.items, tests) |b, *t| t.* = p.tested(defs, b);
        // For each box, the tags that it can still have on entry to a block.
        const Tags = std.AutoHashMapUnmanaged(V, u64);
        const in = try a.alloc(?Tags, p.blocks.items.len);
        @memset(in, null);
        in[0] = .empty;
        var changed = false;
        for (p.ids) |id| {
            const facts = in[id] orelse continue;
            for (edges(&p.blocks.items[id].term), 0..) |maybe, side| if (maybe) |e| {
                var out = try facts.clone(a);
                if (tests[id]) |t| {
                    const all = p.tags(t.base);
                    const old = out.get(t.base) orelse all;
                    const rest = old & ~t.bit;
                    // Like ir.verify, prove a tag by exclusion only for two,
                    // even on a path that can't happen. An empty set would
                    // be lost where paths meet.
                    const other = if (all == 3) all & ~t.bit else if (@popCount(rest) > 1) rest else old;
                    try out.put(a, t.base, if (t.equal == (side == 0)) t.bit else other);
                }
                while (tests[e.block]) |t| {
                    const b = p.blocks.items[e.block];
                    const left = out.get(t.base) orelse break;
                    if (b.params.len != 0 or (left != t.bit and left & t.bit != 0)) break;
                    // Another value here could have its one use further on.
                    const cond = b.term.branch.cond;
                    const x = defs[cond].?.binary;
                    const only = for (b.insts) |i| {
                        const v = i.out.?;
                        if (p.uses[v] != 1 or (v != cond and v != x.lhs and v != x.rhs)) break false;
                    } else true;
                    if (!only) break;
                    e.* = if (t.equal == (left == t.bit)) b.term.branch.yes else b.term.branch.no;
                    changed = true;
                }
                // A fact must hold on every path into the block.
                if (in[e.block]) |*old| {
                    var it = old.iterator();
                    while (it.next()) |x| x.value_ptr.* |= out.get(x.key_ptr.*) orelse p.tags(x.key_ptr.*);
                } else in[e.block] = out;
            };
        }
        return changed;
    }

    fn tags(p: *Pass, v: V) u64 {
        return @as(u64, std.math.maxInt(u64)) >> @intCast(64 - p.types[p.values.items[v]].variants.len);
    }

    // A branch on whether a box has one constructor.
    fn tested(p: *Pass, defs: []const ?Op, b: m.Block) ?Test {
        if (b.term != .branch) return null;
        const cond = defs[b.term.branch.cond] orelse return null;
        if (cond != .binary or (cond.binary.op != .eq and cond.binary.op != .ne)) return null;
        const l = defs[cond.binary.lhs] orelse return null;
        const r = defs[cond.binary.rhs] orelse return null;
        if (l != .tag or r != .constant) return null;
        const count = p.types[p.values.items[l.tag]].variants.len;
        if (count > 64 or r.constant < 0 or r.constant >= count) return null;
        return .{ .base = l.tag, .bit = @as(u64, 1) << @intCast(r.constant), .equal = cond.binary.op == .eq };
    }

    // Walk the blocks that do nothing but test and project known values.
    fn follow(p: *Pass, from: u32, box: V) !bool {
        var env: Env = .empty;
        var passed: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
        var at = p.blocks.items[from].term.jump.block;
        try p.bind(&env, p.blocks.items[from].term.jump);
        while (true) {
            const b = p.blocks.items[at];
            var trial = try env.clone(p.tmp);
            const pure = for (b.insts) |i| {
                if (!try p.known(&trial, i)) break false;
            } else true;
            if (!pure) break;
            const next = switch (b.term) {
                .jump => |e| e,
                .branch => |x| blk: {
                    const k = resolve(trial, x.cond);
                    if (k != .int) break;
                    break :blk if (k.int != 0) x.yes else x.no;
                },
                else => break,
            };
            try p.bind(&trial, next);
            env = trial;
            try passed.put(p.tmp, at, {});
            at = next.block;
        }

        // Code after the last decided test can read values that the skipped
        // blocks define. They must become parameters of that block.
        const reach = try p.tmp.alloc(bool, p.blocks.items.len);
        @memset(reach, false);
        reach[at] = true;
        var wanted: std.AutoArrayHashMapUnmanaged(V, void) = .empty;
        var whole: std.AutoArrayHashMapUnmanaged(V, void) = .empty;
        for (p.blocks.items[at].params) |v| try wanted.put(p.tmp, v, {});
        const below_at = try p.below(at);
        for (p.ids) |id| if (reach[id]) {
            const b = &p.blocks.items[id];
            const inside = below_at[id];
            for (b.insts) |i| {
                var two: [2]V = undefined;
                for (operands(i, &two)) |v| if (!try p.reads(passed, at, inside, v, i.op != .field, &wanted, &whole)) return false;
            }
            switch (b.term) {
                .ret => |v| if (!try p.reads(passed, at, inside, v, true, &wanted, &whole)) return false,
                .branch => |x| if (!try p.reads(passed, at, inside, x.cond, true, &wanted, &whole)) return false,
                else => {},
            }
            for (edges(&b.term)) |maybe| if (maybe) |e| {
                for (e.args) |v| if (!try p.reads(passed, at, inside, v, true, &wanted, &whole)) return false;
                reach[e.block] = true;
            };
        };
        var split: ?V = null;
        for (wanted.keys()) |v| {
            const k = resolve(env, v);
            if (k != .value or k.value != box) continue;
            if (whole.contains(v)) return false;
            split = v;
        }
        // Everything arrives through parameters already: skip the tests.
        if (split == null and wanted.count() == p.blocks.items[at].params.len) {
            if (passed.count() == 0) return false;
            try p.enter(from, at, env);
            return true;
        }
        if (split == null and passed.count() == 0) return false;
        try p.parameters(at, wanted.keys(), split);
        return true;
    }

    fn reads(p: *Pass, passed: anytype, at: u32, inside: bool, v: V, all: bool, wanted: anytype, whole: anytype) !bool {
        const b = p.where[v].block;
        const param = b == at and std.mem.findScalar(V, p.blocks.items[at].params, v) != null;
        if (!param and !passed.contains(b)) return true;
        // Another path could reach this use without passing the new block.
        if (!inside) return false;
        try wanted.put(p.tmp, v, {});
        if (all) try whole.put(p.tmp, v, {});
        return true;
    }

    fn fresh(p: *Pass, t: m.Ty) !V {
        try p.values.append(p.a, t);
        return @intCast(p.values.items.len - 1);
    }

    fn enter(p: *Pass, from: u32, at: u32, env: Env) !void {
        const b = &p.blocks.items[from];
        const params = p.blocks.items[at].params;
        const args = try p.a.alloc(V, params.len);
        var insts: List(m.Inst) = .empty;
        try insts.appendSlice(p.a, b.insts);
        for (params, args) |v, *arg| switch (resolve(env, v)) {
            .value => |x| arg.* = x,
            .int => |n| {
                arg.* = try p.fresh(p.values.items[v]);
                try insts.append(p.a, .{ .loc = b.loc, .out = arg.*, .op = .{ .constant = n } });
            },
        };
        b.insts = insts.items;
        b.term = .{ .jump = .{ .block = at, .args = args } };
    }

    // Give a block one parameter per value it reads from the tests, and one
    // per field of the box that disappears. Every present edge gets a block
    // that reads those fields, so a box from elsewhere still works.
    fn parameters(p: *Pass, at: u32, wanted: []const V, split: ?V) !void {
        const old = p.blocks.items[at].params;
        const inside = try p.below(at);
        var index: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
        var tag: u32 = 0;
        if (split) |box| for (p.blocks.items) |b| for (b.insts) |i| {
            // All reads on this side of the test name the same constructor.
            if (i.op == .field and i.op.field.base == box and inside[p.where[i.out.?].block]) {
                tag = i.op.field.tag;
                try index.put(p.a, i.op.field.index, {});
            }
        };
        const names = try p.a.alloc(V, p.values.items.len);
        for (names, 0..) |*v, i| v.* = @intCast(i);
        var params: List(V) = .empty;
        for (wanted) |v| if (v != split) {
            if (std.mem.findScalar(V, old, v) == null) names[v] = try p.fresh(p.values.items[v]);
            try params.append(p.a, names[v]);
        };
        const first = params.items.len;
        if (split) |box| for (index.keys()) |i| try params.append(p.a, try p.fresh(p.types[p.values.items[box]].variants[tag][i]));
        const count = p.blocks.items.len;
        for (0..count) |id| for (0..2) |side| {
            const e = (edges(&p.blocks.items[id].term)[side] orelse continue).*;
            if (e.block != at) continue;
            var args: List(V) = .empty;
            var insts: List(m.Inst) = .empty;
            const loc = p.blocks.items[id].loc;
            const arg = struct {
                fn of(ps: []const V, edge: m.Edge, v: V) V {
                    return if (std.mem.findScalar(V, ps, v)) |i| edge.args[i] else v;
                }
            }.of;
            for (wanted) |v| if (v != split) try args.append(p.a, arg(old, e, v));
            if (split) |box| for (index.keys(), first..) |i, n| {
                const v = try p.fresh(p.values.items[params.items[n]]);
                try insts.append(p.a, .{ .loc = loc, .out = v, .op = .{ .field = .{ .base = arg(old, e, box), .tag = tag, .index = i } } });
                try args.append(p.a, v);
            };
            const middle: u32 = @intCast(p.blocks.items.len);
            try p.blocks.append(p.a, .{ .insts = insts.items, .loc = loc, .term = .{ .jump = .{ .block = at, .args = args.items } } });
            edges(&p.blocks.items[id].term)[side].?.* = .{ .block = middle };
        };
        // Rename inside the region the block dominates.
        for (p.blocks.items[0..count], 0..) |*b, id| if (inside[id]) {
            var insts: List(m.Inst) = .empty;
            for (b.insts) |i| {
                if (split != null and i.op == .field and i.op.field.base == split.?) {
                    names[i.out.?] = params.items[first + index.getIndex(i.op.field.index).?];
                    continue;
                }
                try insts.append(p.a, i);
            }
            b.insts = insts.items;
        };
        for (p.blocks.items[0..count], 0..) |*b, id| if (inside[id]) {
            const insts = try p.a.dupe(m.Inst, b.insts);
            for (insts) |*i| i.op = try rename(p.a, names, i.op);
            b.insts = insts;
            switch (b.term) {
                .ret => |v| b.term.ret = names[v],
                .branch => |x| b.term.branch.cond = names[x.cond],
                else => {},
            }
            for (edges(&b.term)) |maybe| if (maybe) |e| {
                e.args = try renamed(p.a, names, e.args);
            };
        };
        p.blocks.items[at].params = params.items;
    }

    // Redirecting the last edge into a test leaves that block unreachable.
    fn prune(p: *Pass) !void {
        const a = p.a;
        const numbers = try p.tmp.alloc(u32, p.blocks.items.len);
        @memset(numbers, std.math.maxInt(u32));
        var keep: List(u32) = .empty;
        try keep.append(p.tmp, 0);
        numbers[0] = 0;
        var i: usize = 0;
        while (i < keep.items.len) : (i += 1) for (edges(&p.blocks.items[keep.items[i]].term)) |maybe| if (maybe) |e| {
            if (numbers[e.block] != std.math.maxInt(u32)) continue;
            numbers[e.block] = @intCast(keep.items.len);
            try keep.append(p.tmp, e.block);
        };
        if (keep.items.len == p.blocks.items.len) return;
        const blocks = try a.alloc(m.Block, keep.items.len);
        for (keep.items, blocks) |id, *b| {
            b.* = p.blocks.items[id];
            for (edges(&b.term)) |maybe| if (maybe) |e| {
                e.block = numbers[e.block];
            };
        }
        p.blocks = .fromOwnedSlice(blocks);
    }

    // Drop unused pure values, then number the rest densely in execution
    // order, as the verifier requires.
    pub fn compact(p: *Pass, f: *m.Function) !void {
        const a = p.a;
        try p.prune();
        const blocks = p.blocks.items;
        f.blocks = blocks;
        f.values = p.values.items;
        const ids = try ir.order(a, f.*);
        const uses = try a.alloc(u32, f.values.len);
        @memset(uses, 0);
        for (blocks) |*b| {
            switch (b.term) {
                .ret => |v| uses[v] += 1,
                .branch => |x| uses[x.cond] += 1,
                else => {},
            }
            for (edges(&b.term)) |maybe| if (maybe) |e| for (e.args) |v| {
                uses[v] += 1;
            };
        }
        // Uses follow definitions, so one walk backwards finds all of them.
        var n = ids.len;
        while (n > 0) {
            n -= 1;
            const b = &blocks[ids[n]];
            var kept: List(m.Inst) = .empty;
            var k = b.insts.len;
            while (k > 0) {
                k -= 1;
                const inst = b.insts[k];
                const pure = switch (inst.op) {
                    .make, .constant, .literal, .tag, .field => true,
                    .binary => |x| x.op == .eq or x.op == .ne,
                    else => false,
                };
                if (pure and uses[inst.out.?] == 0) continue;
                var two: [2]V = undefined;
                for (operands(inst, &two)) |v| uses[v] += 1;
                try kept.append(a, inst);
            }
            std.mem.reverse(m.Inst, kept.items);
            b.insts = kept.items;
        }
        const names = try a.alloc(V, f.values.len);
        var values: List(m.Ty) = .empty;
        for (ids) |id| {
            const b = &blocks[id];
            for (b.params) |v| {
                names[v] = @intCast(values.items.len);
                try values.append(a, f.values[v]);
            }
            b.params = try renamed(a, names, b.params);
            const insts = try a.dupe(m.Inst, b.insts);
            b.insts = insts;
            for (insts) |*inst| {
                inst.op = try rename(a, names, inst.op);
                const v = inst.out.?;
                names[v] = @intCast(values.items.len);
                try values.append(a, f.values[v]);
                inst.out = names[v];
            }
            try renameTerm(a, names, &b.term);
        }
        f.values = values.items;
    }
};

// Put a callee's blocks in its caller, so that the tests above see what it
// builds. Release builds only: incremental machine code is cached for one
// function at a time. Three kinds of call qualify. A private function with one
// call site moves without growing the program; this includes a callback that
// runs once. A small consumer such as result.unwrap may be copied when it only
// takes apart a value made for that call, and a small producer when its caller
// only takes the result apart. GHC 9.12.2 gives the same discounts in
// Core/Unfold.hs.
pub fn open(a: A, p: m.Program) !m.Program {
    const functions = try a.dupe(m.Function, p.functions);
    // A named constant is a function without parameters. Use its value, so
    // that reading a string constant neither calls nor releases anything.
    for (functions) |*f| {
        const blocks = try a.dupe(m.Block, f.blocks);
        for (blocks) |*b| for (b.insts, 0..) |i, n| {
            if (i.op != .call or i.op.call.target != .function) continue;
            const body = p.functions[i.op.call.target.function].blocks;
            if (body[0].params.len != 0 or body[0].insts.len != 1 or body[0].term != .ret) continue;
            const value = body[0].insts[0].op;
            if (value != .literal and value != .constant) continue;
            const insts = try a.dupe(m.Inst, b.insts);
            insts[n].op = value;
            b.insts = insts;
        };
        f.blocks = blocks;
    }
    var work = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer work.deinit();
    var o = Open{ .a = a, .work = &work, .types = p.types, .functions = functions, .sites = try a.alloc(u32, functions.len), .state = try a.alloc(Open.State, functions.len) };
    @memset(o.sites, 0);
    @memset(o.state, .new);
    for (functions) |f| for (f.blocks) |b| for (b.insts) |i| {
        if (i.op == .call and i.op.call.target == .function) o.sites[i.op.call.target.function] += 1;
    };
    for (0..functions.len) |id| try o.single(id);
    // Open one level of the bodies as they are now, so recursion can't unroll.
    // Consumers go first: they show which results are only taken apart.
    for ([_]Open.Kind{ .consumer, .producer }) |kind| {
        o.functions = try a.dupe(m.Function, functions);
        for (functions, o.state, 0..) |*f, s, id| if (s != .moved) try o.expand(f, id, kind);
    }
    try spread(a, &work, p.types, functions);
    return .{ .types = p.types, .functions = functions, .stage = p.stage };
}

// Pass the fields of a record instead of the record when a function only
// takes it apart. Each iteration of a loop then builds nothing. This is
// constructor specialization (Peyton Jones, Call-pattern Specialisation for
// Haskell Programs, doi:10.1145/1291151.1291200) for a type with one shape,
// so one worker serves every caller and nothing is copied. A caller that
// holds a record reads its fields once, before the call. A whole-record use
// keeps the box: GHC 9.12.2's SpecConstr.hs explains how reboxing loses.
fn spread(a: A, work: *std.heap.ArenaAllocator, types: []const m.Type, functions: []m.Function) !void {
    const Plan = struct { fields: std.AutoArrayHashMapUnmanaged(u32, void) = .empty, ok: bool = false, fresh: bool = false };
    const plans = try a.alloc([]Plan, functions.len);
    for (functions, plans) |f, *plan| {
        const params = f.blocks[0].params;
        plan.* = try a.alloc(Plan, params.len);
        // The scheduler calls a dispatcher through its code pointer.
        const open_to_all = f.public or std.mem.startsWith(u8, f.symbol, ir.dispatcher) or
            (if (ir.forwardingTarget(f)) |t| t == .foreign else false);
        for (params, plan.*) |v, *x| {
            const variants = types[f.values[v]].variants;
            x.* = .{ .ok = !open_to_all and variants.len == 1 and variants[0].len != 0 };
        }
    }
    for (functions, 0..) |*f, id| {
        const own = plans[id];
        const params = f.blocks[0].params;
        const made = try a.alloc(bool, f.values.len);
        @memset(made, false);
        for (f.blocks) |b| for (b.insts) |i| {
            if (i.op == .make) made[i.out.?] = true;
        };
        for (f.blocks) |*b| {
            for (b.insts) |i| {
                if (i.op == .call and i.op.call.target == .function) {
                    const target = i.op.call.target.function;
                    for (i.op.call.args, plans[target], 0..) |v, *x, n| {
                        if (made[v]) x.fresh = true;
                        if (target != id) continue;
                        // A loop that receives a record from elsewhere would
                        // read fields that it may not need.
                        if (v != params[n] and !made[v]) x.ok = false;
                    }
                }
                var two: [2]V = undefined;
                for (Pass.operands(i, &two), 0..) |v, n| {
                    const at = std.mem.findScalar(V, params, v) orelse continue;
                    if (i.op == .field) {
                        try own[at].fields.put(a, i.op.field.index, {});
                    } else if (i.op != .tag and !(i.op == .call and i.op.call.target == .function and i.op.call.target.function == id and n == at)) own[at].ok = false;
                }
            }
            if (b.term == .ret) if (std.mem.findScalar(V, params, b.term.ret)) |at| {
                own[at].ok = false;
            };
            var term = b.term;
            for (Pass.edges(&term)) |maybe| if (maybe) |e| for (e.args) |v| if (std.mem.findScalar(V, params, v)) |at| {
                own[at].ok = false;
            };
        }
    }
    // GHC's -fmax-worker-args default. More arguments only move to the stack.
    const most = 10;
    for (plans) |plan| {
        var count = plan.len;
        for (plan) |*x| {
            x.ok = x.ok and x.fresh and count - 1 + x.fields.count() <= most;
            if (x.ok) count = count - 1 + x.fields.count();
        }
    }
    for (functions, 0..) |*f, id| {
        var touched = false;
        for (plans[id]) |x| touched = touched or x.ok;
        for (f.blocks) |b| for (b.insts) |i| if (i.op == .call and i.op.call.target == .function) {
            for (plans[i.op.call.target.function]) |x| touched = touched or x.ok;
        };
        if (!touched) continue;
        _ = work.reset(.retain_capacity);
        const w = work.allocator();
        var pass = Pass{ .a = w, .tmp = w, .types = types };
        try pass.values.appendSlice(w, f.values);
        try pass.blocks.appendSlice(w, f.blocks);
        const old = f.blocks[0].params;
        var params: List(V) = .empty;
        const firsts = try w.alloc(usize, old.len);
        for (old, plans[id], firsts) |v, x, *first| {
            first.* = params.items.len;
            if (!x.ok) {
                try params.append(w, v);
                continue;
            }
            for (x.fields.keys()) |n| try params.append(w, try pass.fresh(types[f.values[v]].variants[0][n]));
        }
        pass.blocks.items[0].params = params.items;
        const names = try w.alloc(V, f.values.len);
        for (names, 0..) |*v, n| v.* = @intCast(n);
        for (f.blocks) |b| for (b.insts) |i| if (i.op == .field) {
            const at = std.mem.findScalar(V, old, i.op.field.base) orelse continue;
            if (plans[id][at].ok) names[i.out.?] = params.items[firsts[at] + plans[id][at].fields.getIndex(i.op.field.index).?];
        };
        for (pass.blocks.items) |*b| {
            var insts: List(m.Inst) = .empty;
            for (b.insts) |original| {
                var i = original;
                const mine = if (i.op == .field or i.op == .tag) std.mem.findScalar(V, old, if (i.op == .tag) i.op.tag else i.op.field.base) else null;
                if (mine) |at| if (plans[id][at].ok) {
                    if (i.op == .field) continue;
                    i.op = .{ .constant = 0 };
                };
                if (i.op == .call and i.op.call.target == .function) {
                    const plan = plans[i.op.call.target.function];
                    var args: List(V) = .empty;
                    for (i.op.call.args, plan) |v, x| {
                        if (!x.ok) {
                            try args.append(w, v);
                            continue;
                        }
                        const at = std.mem.findScalar(V, old, v);
                        for (x.fields.keys(), 0..) |n, k| {
                            // Only this function's own loop forwards the
                            // record that it no longer has.
                            if (at != null and plans[id][at.?].ok) {
                                try args.append(w, params.items[firsts[at.?] + k]);
                                continue;
                            }
                            const out = try pass.fresh(types[f.values[v]].variants[0][n]);
                            try insts.append(w, .{ .loc = i.loc, .out = out, .op = .{ .field = .{ .base = v, .tag = 0, .index = n } } });
                            try args.append(w, out);
                        }
                    }
                    i.op.call.args = args.items;
                }
                try insts.append(w, i);
            }
            b.insts = insts.items;
        }
        const all = try w.alloc(V, pass.values.items.len);
        for (all, 0..) |*v, n| v.* = if (n < names.len) names[n] else @intCast(n);
        for (pass.blocks.items) |*b| {
            const insts = try w.dupe(m.Inst, b.insts);
            for (insts) |*i| i.op = try rename(w, all, i.op);
            b.insts = insts;
            b.term = try Open.exit(w, all, b.term, null);
        }
        try pass.compact(f);
        f.* = try ir.copy(a, f.*);
    }
}

const Open = struct {
    a: A,
    work: *std.heap.ArenaAllocator,
    types: []const m.Type,
    functions: []m.Function,
    sites: []u32,
    state: []State,

    const State = enum { new, active, done, moved };
    const Kind = enum { single, consumer, producer };
    const limit = 60;

    fn single(o: *Open, id: usize) std.mem.Allocator.Error!void {
        if (o.state[id] != .new) return;
        o.state[id] = .active;
        for (o.functions[id].blocks) |b| for (b.insts) |i| {
            if (i.op == .call and i.op.call.target == .function) try o.single(i.op.call.target.function);
        };
        o.expand(&o.functions[id], id, .single) catch return error.OutOfMemory;
        if (o.state[id] == .active) o.state[id] = .done;
    }

    fn wanted(o: *Open, id: usize, i: m.Inst, apart: []const bool, kind: Kind) bool {
        if (i.op != .call or i.op.call.target != .function) return false;
        const at = i.op.call.target.function;
        if (at == id) return false;
        const f = o.functions[at];
        // The verifier reads a C import's signature off its wrapper.
        if (ir.forwardingTarget(f)) |t| if (t == .foreign) return false;
        if (kind == .single) return o.sites[at] == 1 and !f.public and o.state[at] == .done;
        if (kind == .consumer) return for (i.op.call.args, f.blocks[0].params) |v, x| {
            if (apart[v] and consumes(f, at, x)) break true;
        } else false;
        if (!apart[i.out.?]) return false;
        var size: usize = 0;
        var boxes = false;
        for (f.blocks) |b| {
            size += b.insts.len;
            for (b.insts) |x| {
                if (x.op == .call and x.op.call.target == .function and x.op.call.target.function == at) return false;
                if (x.op != .make or x.op.make.args.len == 0) continue;
                boxes = boxes or switch (b.term) {
                    .ret => |v| v == x.out.?,
                    .jump => |e| f.values[x.out.?] == f.result and std.mem.findScalar(V, e.args, x.out.?) != null,
                    else => false,
                };
            }
        }
        return boxes and size <= limit;
    }

    // Whether a small function only tests a parameter and reads its fields.
    fn consumes(f: m.Function, id: usize, x: V) bool {
        var size: usize = 0;
        var read = false;
        for (f.blocks) |b| {
            size += b.insts.len;
            if (size > limit) return false;
            for (b.insts) |i| {
                if (i.op == .call and i.op.call.target == .function and i.op.call.target.function == id) return false;
                var two: [2]V = undefined;
                if (std.mem.findScalar(V, Pass.operands(i, &two), x) == null) continue;
                if (i.op != .tag and i.op != .field) return false;
                read = true;
            }
            if (b.term == .ret and b.term.ret == x) return false;
            var term = b.term;
            for (Pass.edges(&term)) |maybe| if (maybe) |e| {
                if (std.mem.findScalar(V, e.args, x) != null) return false;
            };
        }
        return read;
    }

    // Boxes that this function makes or receives from a call or a branch, and
    // then uses once.
    fn lone(o: *Open, w: A, f: m.Function, out: []bool) !void {
        const uses = try w.alloc(u32, f.values.len);
        @memset(uses, 0);
        for (f.blocks, 0..) |b, n| {
            if (n != 0) for (b.params) |v| {
                out[v] = true;
            };
            for (b.insts) |i| {
                if (i.op == .make or (i.op == .call and i.op.call.target == .function)) out[i.out.?] = true;
                var two: [2]V = undefined;
                for (Pass.operands(i, &two)) |v| uses[v] += 1;
            }
            if (b.term == .ret) uses[b.term.ret] += 1;
            var term = b.term;
            for (Pass.edges(&term)) |maybe| if (maybe) |e| for (e.args) |v| {
                uses[v] += 1;
            };
        }
        for (out, uses, f.values) |*x, n, t| x.* = x.* and n == 1 and for (o.types[t].variants) |fields| {
            if (fields.len != 0) break true;
        } else false;
    }

    fn expand(o: *Open, f: *m.Function, id: usize, kind: Kind) !void {
        _ = o.work.reset(.retain_capacity);
        const w = o.work.allocator();
        // For a producer, results that nothing uses except a test or a
        // projection. For a consumer, arguments that nothing else uses.
        const apart = try w.alloc(bool, f.values.len);
        @memset(apart, false);
        if (kind == .consumer) try o.lone(w, f.*, apart);
        if (kind == .producer) {
            const read = try w.alloc(bool, f.values.len);
            @memset(read, false);
            @memset(apart, true);
            for (f.blocks) |*b| {
                for (b.insts) |i| {
                    var two: [2]V = undefined;
                    for (Pass.operands(i, &two)) |v| if (i.op == .tag or i.op == .field) {
                        read[v] = true;
                    } else {
                        apart[v] = false;
                    };
                }
                if (b.term == .ret) apart[b.term.ret] = false;
                var term = b.term;
                for (Pass.edges(&term)) |maybe| if (maybe) |e| for (e.args) |v| {
                    apart[v] = false;
                };
            }
            for (apart, read) |*x, r| x.* = x.* and r;
        }
        var found = false;
        for (f.blocks) |b| for (b.insts) |i| {
            found = found or o.wanted(id, i, apart, kind);
        };
        if (!found) return;

        var values: List(m.Ty) = .empty;
        try values.appendSlice(w, f.values);
        var blocks: List(m.Block) = .empty;
        try blocks.appendSlice(w, f.blocks);
        // A callee's parameters and single result are the caller's values.
        var same: std.AutoHashMapUnmanaged(V, V) = .empty;
        for (f.blocks, 0..) |b, first| {
            var at = first;
            var insts: List(m.Inst) = .empty;
            for (b.insts) |i| {
                if (!o.wanted(id, i, apart, kind)) {
                    try insts.append(w, i);
                    continue;
                }
                const target = i.op.call.target.function;
                const g = o.functions[target];
                if (kind == .single) o.state[target] = .moved;
                const names = try w.alloc(V, g.values.len);
                for (names, values.items.len..) |*v, n| v.* = @intCast(n);
                try values.appendSlice(w, g.values);
                for (g.blocks[0].params, i.op.call.args) |v, arg| try same.put(w, names[v], arg);
                for (g.blocks[0].insts) |x| try insts.append(w, try moved(w, names, x));
                if (g.blocks[0].term == .ret) {
                    try same.put(w, i.out.?, names[g.blocks[0].term.ret]);
                    continue;
                }
                // Callee block n moves to base + n. Block 0 joins this one,
                // and its number holds the rest of the caller's block.
                const base: u32 = @intCast(blocks.items.len);
                blocks.items[at].insts = insts.items;
                blocks.items[at].term = try exit(w, names, g.blocks[0].term, base);
                try blocks.append(w, .{ .params = try w.dupe(V, &.{i.out.?}), .insts = &.{}, .loc = b.loc, .term = b.term });
                for (g.blocks[1..]) |x| {
                    const body = try w.alloc(m.Inst, x.insts.len);
                    for (x.insts, body) |y, *out| out.* = try moved(w, names, y);
                    try blocks.append(w, .{ .params = try renamed(w, names, x.params), .insts = body, .loc = x.loc, .term = try exit(w, names, x.term, base) });
                }
                insts = .empty;
                at = base;
            }
            blocks.items[at].insts = insts.items;
            blocks.items[at].term = b.term;
        }
        const names = try w.alloc(V, values.items.len);
        for (names, 0..) |*v, n| {
            v.* = @intCast(n);
            while (same.get(v.*)) |x| v.* = x;
        }
        for (blocks.items) |*b| {
            const insts = try w.dupe(m.Inst, b.insts);
            for (insts) |*i| i.op = try rename(w, names, i.op);
            b.insts = insts;
            b.term = try exit(w, names, b.term, null);
        }
        var pass = Pass{ .a = w, .tmp = w, .types = &.{}, .values = values, .blocks = blocks };
        try pass.compact(f);
        f.* = try ir.copy(o.a, f.*);
    }

    fn moved(a: A, names: []const V, i: m.Inst) !m.Inst {
        return .{ .loc = i.loc, .out = names[i.out.?], .op = try rename(a, names, i.op) };
    }

    // Rename a terminator. With a base, also move it out of its function.
    fn exit(a: A, names: []const V, t: m.Term, base: ?u32) !m.Term {
        var out = t;
        switch (out) {
            .ret => |v| out = if (base) |n| .{ .jump = .{ .block = n, .args = try a.dupe(V, &.{names[v]}) } } else .{ .ret = names[v] },
            .branch => |*x| x.cond = names[x.cond],
            else => {},
        }
        if (t != .ret) for (Pass.edges(&out)) |maybe| if (maybe) |e| {
            e.args = try renamed(a, names, e.args);
            e.block += base orelse 0;
        };
        return out;
    }
};

fn renamed(a: A, names: []const V, args: []const V) ![]const V {
    const out = try a.alloc(V, args.len);
    for (args, out) |v, *x| x.* = names[v];
    return out;
}

const Op = @FieldType(m.Inst, "op");
pub fn rename(a: A, names: []const V, op: Op) !Op {
    var out = op;
    switch (out) {
        .constant, .literal => {},
        .neg, .tag, .copy, .drop => |*v| v.* = names[v.*],
        .field => |*x| x.base = names[x.base],
        .binary => |*x| {
            x.lhs = names[x.lhs];
            x.rhs = names[x.rhs];
        },
        inline .call, .make => |*x| x.args = try renamed(a, names, x.args),
    }
    return out;
}

pub fn renameTerm(a: A, names: []const V, t: *m.Term) !void {
    switch (t.*) {
        .ret => |*v| v.* = names[v.*],
        .branch => |*x| x.cond = names[x.cond],
        else => {},
    }
    for (Pass.edges(t)) |maybe| if (maybe) |e| {
        e.args = try renamed(a, names, e.args);
    };
}
