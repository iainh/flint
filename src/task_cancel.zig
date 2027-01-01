//! DESIGN §17: cancellation from an outer scope is not a value. A nested
//! task.scope or task.map that observes it, and the failure path of a
//! rewritten await (task_await.zig), leave their function through abandon,
//! which sets a thread-local flag and returns an immortal placeholder
//! (src/task_scope.c). Every caller of such a function must then leave too,
//! releasing what it holds, until the runtime entry shim that invoked the
//! outermost callback reads the flag.
//!
//! Core IR calls are all direct: closures reach their bodies through
//! generated apply functions. So collect every function that can reach one
//! of the task thunks below, and after each call to one of them that is not
//! already in tail position, branch on fl_task_abandoned to a block that
//! returns a fresh placeholder. ir.own then drops every live value there.
const std = @import("std");
const m = @import("model.zig");

// The thunks sema emits for these flint/task members (task_abi.zig), and
// the src/channel.c operations that can park: a cancelled waiter leaves.
fn leaves(name: m.Str) bool {
    if (std.mem.eql(u8, name, "fl_task_yield")) return true;
    for ([_]m.Str{ "fl_chan_send_value_", "fl_chan_send_within_value_", "fl_chan_receive", "fl_chan_await_reply", "fl_chan_select" }) |parks| {
        if (std.mem.startsWith(u8, name, parks) and (name.len == parks.len or parks[parks.len - 1] == '_')) return true;
    }
    if (!std.mem.startsWith(u8, name, "fl_task_0spec")) return false;
    for ([_]m.Str{ "_scope", "_map", "_map_limit", "_abandon", "_race", "_race_ok", "_with_timeout", "_blocking" }) |suffix| {
        if (std.mem.endsWith(u8, name, suffix)) return true;
    }
    return false;
}

fn tail(b: m.Block, i: usize) bool {
    return i + 1 == b.insts.len and b.term == .ret and b.term.ret == b.insts[i].out.?;
}

pub fn check(a: std.mem.Allocator, p: m.Program) !m.Program {
    const n = p.functions.len;
    var may = try std.DynamicBitSetUnmanaged.initEmpty(a, n);
    for (p.functions, 0..) |f, i| for (f.blocks) |b| for (b.insts) |inst| {
        if (inst.op == .call and inst.op.call.target == .foreign and leaves(inst.op.call.target.foreign)) may.set(i);
    };
    if (may.count() == 0) return p;
    var changed = true;
    while (changed) {
        changed = false;
        for (p.functions, 0..) |f, i| {
            if (may.isSet(i)) continue;
            for (f.blocks) |b| for (b.insts) |inst| {
                if (inst.op == .call and inst.op.call.target == .function and may.isSet(inst.op.call.target.function)) {
                    may.set(i);
                    changed = true;
                    break;
                }
            };
        }
    }
    const functions = try a.dupe(m.Function, p.functions);
    for (functions) |*f| {
        var blocks: std.ArrayList(m.Block) = .empty;
        try blocks.appendSlice(a, f.blocks);
        var values: std.ArrayList(m.Ty) = .empty;
        try values.appendSlice(a, f.values);
        var id: usize = 0;
        while (id < blocks.items.len) : (id += 1) {
            const b = blocks.items[id];
            const k = for (b.insts, 0..) |inst, i| {
                if (inst.op != .call or inst.op.call.target != .function) continue;
                if (may.isSet(inst.op.call.target.function) and !tail(b, i)) break i;
            } else continue;
            const loc = b.insts[k].loc;
            const flag: m.Value = @intCast(values.items.len);
            try values.append(a, m.boolean);
            const placeholder: m.Value = @intCast(values.items.len);
            try values.append(a, f.result);
            const head = try a.alloc(m.Inst, k + 2);
            @memcpy(head[0 .. k + 1], b.insts[0 .. k + 1]);
            head[k + 1] = .{ .loc = loc, .out = flag, .op = .{ .call = .{ .target = .{ .foreign = "fl_task_abandoned" }, .args = &.{} } } };
            const leave: u32 = @intCast(blocks.items.len);
            blocks.items[id] = .{ .params = b.params, .insts = head, .loc = b.loc, .term = .{ .branch = .{
                .cond = flag,
                .yes = .{ .block = leave },
                .no = .{ .block = leave + 1 },
            } } };
            try blocks.append(a, .{ .insts = try a.dupe(m.Inst, &.{.{ .loc = loc, .out = placeholder, .op = .{ .call = .{
                .target = .{ .foreign = "fl_task_abandon" },
                .args = &.{},
            } } }}), .loc = loc, .term = .{ .ret = placeholder } });
            // The rest of the block may hold another call to check.
            try blocks.append(a, .{ .insts = b.insts[k + 1 ..], .loc = b.loc, .term = b.term });
        }
        if (blocks.items.len == f.blocks.len) continue;
        f.blocks = blocks.items;
        f.values = values.items;
    }
    return .{ .types = p.types, .functions = functions, .stage = p.stage };
}
