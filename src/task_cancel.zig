//! DESIGN §§17, 21. Checked calls return a tagged FlCallStatus. Only OK
//! carries a field. Split before ownership lowering so ir.own releases live
//! owners on failure without ever defining a fictitious result there.
const std = @import("std");
const m = @import("model.zig");
const tasks = @import("task_abi.zig");

fn leaves(name: m.Str) bool {
    for ([_]m.Str{ "fl_task_yield", "fl_actor_send", "fl_actor_send_within", "fl_actor_request", "fl_native_launch", "fl_chan_send_value_s", "fl_chan_send_value_m", "fl_chan_send_within_value_s", "fl_chan_send_within_value_m", "fl_chan_receive", "fl_chan_await_reply", "fl_chan_select" }) |parks| {
        if (std.mem.eql(u8, name, parks)) return true;
    }
    if (!std.mem.startsWith(u8, name, "fl_task_0spec")) return false;
    for ([_]m.Str{ "_scope", "_map", "_map_limit", "_abandon", "_race", "_race_ok", "_with_timeout", "_blocking" }) |suffix| {
        if (std.mem.endsWith(u8, name, suffix)) return true;
    }
    return false;
}

pub fn check(a: std.mem.Allocator, p: m.Program) !m.Program {
    var may = try std.DynamicBitSetUnmanaged.initEmpty(a, p.functions.len);
    for (p.functions, 0..) |f, i| for (f.blocks) |b| for (b.insts) |inst| {
        if (inst.op != .call or inst.op.call.target != .foreign) continue;
        if (leaves(inst.op.call.target.foreign)) may.set(i);
        // Even a non-suspending leaf must match the runtime's apply ABI.
        const d = tasks.dispatch(p, f, inst.op.call) orelse continue;
        const symbol = d.apply orelse continue;
        for (p.functions, 0..) |apply, j| if (std.mem.eql(u8, apply.symbol, symbol)) {
            may.set(j);
            break;
        };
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
    var types: std.ArrayList(m.Type) = .empty;
    try types.appendSlice(a, p.types);
    const checked = try a.alloc(m.Ty, p.types.len);
    @memset(checked, 0);
    const functions = try a.dupe(m.Function, p.functions);
    for (functions, 0..) |*f, i| {
        if (!may.isSet(i)) continue;
        // The process wrapper discards main's entire return, including any
        // success payload. Its own C signature stays unchanged.
        if (std.mem.eql(u8, f.symbol, "fl_entry")) continue;
        const t = &checked[f.result];
        if (t.* == 0) {
            t.* = @intCast(types.items.len);
            const payload = try a.dupe(m.Ty, &.{f.result});
            try types.append(a, .{ .name = "0CallStatus", .variants = try a.dupe([]const m.Ty, &.{ payload, &.{}, &.{} }) });
        }
        f.result = t.*;
    }
    for (functions, 0..) |*f, i| {
        if (!may.isSet(i)) continue;
        const entry = std.mem.eql(u8, f.symbol, "fl_entry");
        var blocks: std.ArrayList(m.Block) = .empty;
        try blocks.appendSlice(a, f.blocks);
        var values: std.ArrayList(m.Ty) = .empty;
        try values.appendSlice(a, f.values);
        // sema.match emits one-parameter joins after their arms. Carry the
        // checked box through empty return joins so tail.isSelf can still
        // see the recursive call. Other arms box their values on the edge.
        var original = f.blocks.len;
        while (original != 0) {
            original -= 1;
            const b = f.blocks[original];
            const returned: ?m.Value = switch (b.term) {
                .ret => |v| v,
                .jump => |edge| if (values.items[f.blocks[edge.block].params[0]] == f.result) edge.args[0] else null,
                else => null,
            };
            if (!entry and original != 0 and b.insts.len == 0 and b.params.len == 1 and returned == b.params[0]) {
                values.items[b.params[0]] = f.result;
                continue;
            }
            var id = original;
            var insts: std.ArrayList(m.Inst) = .empty;
            var forward = false;
            for (b.insts, 0..) |inst, k| {
                try insts.append(a, inst);
                if (inst.op != .call) continue;
                switch (inst.op.call.target) {
                    .function => |callee| if (!may.isSet(callee)) continue,
                    .foreign => |name| if (!leaves(name)) continue,
                    .builtin => continue,
                }
                const v = inst.out.?;
                const status = checked[values.items[v]];
                // Admission happens only at the runtime shim. Once entered,
                // generated callees and parking primitives cannot refuse.
                forward = k + 1 == b.insts.len and returned == v;
                if (forward or entry) {
                    values.items[v] = status;
                    continue;
                }
                const loc = inst.loc;
                const box: m.Value = @intCast(values.items.len);
                try values.appendSlice(a, &.{ status, m.int, m.int, m.boolean, f.result });
                insts.items[insts.items.len - 1].out = box;
                try insts.appendSlice(a, &.{
                    .{ .loc = loc, .out = box + 1, .op = .{ .tag = box } },
                    .{ .loc = loc, .out = box + 2, .op = .{ .constant = 0 } },
                    .{ .loc = loc, .out = box + 3, .op = .{ .binary = .{ .op = .eq, .lhs = box + 1, .rhs = box + 2 } } },
                });
                const leave: u32 = @intCast(blocks.items.len);
                blocks.items[id].insts = insts.items;
                blocks.items[id].term = .{ .branch = .{ .cond = box + 3, .yes = .{ .block = leave + 1 }, .no = .{ .block = leave } } };
                const abnormal = m.Inst{ .loc = loc, .out = box + 4, .op = .{ .make = .{ .tag = 2, .args = &.{} } } };
                try blocks.append(a, .{ .loc = loc, .insts = try a.dupe(m.Inst, &.{abnormal}), .term = .{ .ret = box + 4 } });
                id = leave + 1;
                try blocks.append(a, .{ .loc = loc, .insts = &.{}, .term = b.term });
                insts = .empty;
                try insts.append(a, .{ .loc = loc, .out = v, .op = .{ .field = .{ .base = box, .tag = 0, .index = 0 } } });
            }
            if (returned) |v| if (!entry and !forward) {
                const ok: m.Value = @intCast(values.items.len);
                try values.append(a, f.result);
                const args = try a.dupe(m.Value, &.{v});
                try insts.append(a, .{ .loc = b.loc, .out = ok, .op = .{ .make = .{ .tag = 0, .args = args } } });
                if (b.term == .ret) blocks.items[id].term.ret = ok else blocks.items[id].term.jump.args = try a.dupe(m.Value, &.{ok});
            };
            blocks.items[id].insts = insts.items;
        }
        f.blocks = blocks.items;
        f.values = values.items;
    }
    return .{ .types = types.items, .functions = functions, .stage = p.stage };
}
