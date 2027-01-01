//! DESIGN §§13, 17–18. A closure is a tagged environment, not a code
//! pointer. Pass the apply function for its concrete arrow alongside it.
//! The scheduler also needs the payload layouts after stripping List/Result.
const std = @import("std");
const m = @import("model.zig");

const Dispatch = struct {
    name: m.Str,
    apply: ?m.Str = null,
    flags: [4]u64 = @splat(0),
    count: usize = 0,
    unlimited: bool = false,

    pub fn arity(d: Dispatch, n: usize) usize {
        return n + @as(usize, @intFromBool(d.unlimited)) + @as(usize, @intFromBool(d.apply != null)) + d.count;
    }
};

pub fn dispatch(p: m.Program, f: m.Function, call: @FieldType(@FieldType(m.Inst, "op"), "call")) ?Dispatch {
    if (call.target != .foreign) return null;
    const name = call.target.foreign;
    const actor = std.mem.eql(u8, name, "fl_actor_launch") or std.mem.eql(u8, name, "fl_native_launch");
    if (!actor and !std.mem.startsWith(u8, name, "fl_task_0spec")) return null;
    // src/task_await.zig replaces every await with these two calls.
    if (std.mem.endsWith(u8, name, "_await_status")) return .{ .name = "fl_task_await_status" };
    if (std.mem.endsWith(u8, name, "_abandon")) return .{ .name = "fl_task_abandon" };
    if (std.mem.endsWith(u8, name, "_discard")) return .{ .name = "fl_task_discard_run" };
    // fail_fast keeps a reference to the first Error payload it sees.
    if (std.mem.endsWith(u8, name, "_fail_fast")) return .{
        .name = "fl_task_fail_fast",
        .flags = .{ @intFromBool(m.managed(p.types[f.values[call.args[0]]].variants[1][0])), 0, 0, 0 },
        .count = 1,
    };
    const scope = std.mem.endsWith(u8, name, "_scope");
    // race, race_ok, with_timeout and blocking take their callback first.
    const Leading = struct { suffix: m.Str, runtime: m.Str };
    const leading = for ([_]Leading{
        .{ .suffix = "_race", .runtime = "fl_task_race_run" },
        .{ .suffix = "_race_ok", .runtime = "fl_task_race_ok_run" },
        .{ .suffix = "_with_timeout", .runtime = "fl_task_with_timeout_run" },
        .{ .suffix = "_blocking", .runtime = "fl_task_blocking_run" },
    }) |l| {
        if (std.mem.endsWith(u8, name, l.suffix)) break l;
    } else null;
    const closure = f.values[call.args[if (scope or leading != null) 0 else 1]];
    for (p.functions) |apply| {
        const params = apply.blocks[0].params;
        if (params.len == 0 or apply.values[params[0]] != closure or
            !std.mem.startsWith(u8, apply.symbol, std.fmt.comptimePrint("fl_0{x}_apply", .{"0closures"}))) continue;
        // Actors and native owners exchange boxes, so no layout flags are needed.
        if (actor) return .{ .name = name, .apply = apply.symbol };
        // task_cancel discovers callbacks before wrapping their results.
        // After lowering, the scheduler still owns only the success payload.
        const ty = p.types[apply.result];
        const result = if (std.mem.eql(u8, ty.name, "0CallStatus")) ty.variants[0][0] else apply.result;
        // race_ok needs its error's layout to build AllBranchesFailed;
        // the others drop or wrap the value itself.
        if (leading) |l| return .{
            .name = l.runtime,
            .apply = apply.symbol,
            .flags = .{ @intFromBool(m.managed(if (std.mem.eql(u8, l.suffix, "_race_ok")) p.types[result].variants[1][0] else result)), 0, 0, 0 },
            .count = 1,
        };
        // The scope drops a body result displaced by a late failure.
        if (scope) return .{
            .name = "fl_task_scope_enter",
            .apply = apply.symbol,
            .flags = .{ @intFromBool(m.managed(result)), 0, 0, 0 },
            .count = 1,
        };
        if (std.mem.endsWith(u8, name, "_start")) return .{
            .name = "fl_task_start_run",
            .apply = apply.symbol,
            .flags = .{ @intFromBool(m.managed(result)), 0, 0, 0 },
            .count = 1,
        };
        const fallible = std.mem.endsWith(u8, name, "_try_map") or std.mem.endsWith(u8, name, "_try_map_limit");
        const variants = p.types[result].variants;
        return .{
            .name = "fl_task_map_run",
            .apply = apply.symbol,
            .unlimited = call.args.len == 2,
            .count = 4,
            .flags = .{
                @intFromBool(fallible),                                            @intFromBool(m.managed(apply.values[params[1]])),
                @intFromBool(m.managed(if (fallible) variants[0][0] else result)), @intFromBool(fallible and m.managed(variants[1][0])),
            },
        };
    }
    unreachable; // specialize emits one dispatcher per concrete arrow.
}
