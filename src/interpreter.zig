//! A reference evaluator for verified Core (DESIGN §14). Deliberately skip
//! Owned lowering: a bad last-use decision must not affect both test oracles.
const std = @import("std");
const m = @import("model.zig");
const tail = @import("tail.zig");
// Scalar bindings to rt.h. No C translator is needed to build the compiler.
const rt = struct {
    extern fn fl_literal([*]const u8, i64) i64;
    extern fn fl_make(i64, i64, u64, [*]const i64) i64;
    extern fn fl_tag(i64) i64;
    extern fn fl_field(i64, i64) i64;
    extern fn fl_copy(i64) i64;
    extern fn fl_dict_get_borrow(i64, i64, i64) i64;
    extern fn fl_drop(i64) void;
    extern fn fl_process_set_exit_status(i64) i64;
    extern fn fl_exit_status() i64;
    extern fn fl_read_line() i64;
    extern fn fl_parse(i64) i64;
    extern fn fl_print(i64) i64;
    extern fn fl_println(i64) i64;
    extern fn fl_print_error(i64) i64;
    extern fn fl_println_error(i64) i64;
    extern fn fl_to_string(i64) i64;
    extern fn fl_concat(i64, i64) i64;
    extern fn fl_str_eq(i64, i64) i64;
};
const Allocator = std.mem.Allocator;

pub fn run(a: Allocator, p: m.Program) !u8 {
    std.debug.assert(p.stage == .core);
    for (p.functions, 0..) |f, index| {
        if (std.mem.eql(u8, f.symbol, "fl_entry")) {
            _ = rt.fl_process_set_exit_status(0);
            _ = try eval(a, p, index, &.{});
            return @intCast(rt.fl_exit_status());
        }
    }
    return error.MissingMain;
}

fn eval(a: Allocator, p: m.Program, index: usize, args: []const i64) error{ OutOfMemory, ForeignCallRequiresNativeBuild }!i64 {
    const f = p.functions[index];
    const values = try a.alloc(i64, f.values.len);
    defer a.free(values);
    var owners: std.ArrayList(i64) = .empty;
    defer {
        for (owners.items) |v| rt.fl_drop(v);
        owners.deinit(a);
    }
    // The initial parameters borrow from the caller. Join parameters alias
    // existing values. Keep managed results until return or frame replacement.
    var block = f.blocks[0];
    for (block.params, args) |id, v| values[id] = v;
    dispatch: while (true) {
        for (block.insts) |inst| {
            const id = inst.out.?;
            values[id] = switch (inst.op) {
                .constant => |v| v,
                .literal => |s| rt.fl_literal(s.ptr, @intCast(s.len)),
                .neg => |v| arithmetic(.sub, 0, values[v], inst.loc),
                .binary => |b| arithmetic(b.op, values[b.lhs], values[b.rhs], inst.loc),
                .tag => |v| rt.fl_tag(values[v]),
                .field => |field| rt.fl_field(values[field.base], field.index),
                .make => |box| blk: {
                    var fields: [64]i64 = undefined;
                    var mask: u64 = 0;
                    for (box.args, 0..) |v, i| {
                        fields[i] = values[v];
                        if (m.managed(f.values[v])) {
                            mask |= @as(u64, 1) << @intCast(i);
                            _ = rt.fl_copy(values[v]);
                        }
                    }
                    break :blk rt.fl_make(box.tag, @intCast(box.args.len), mask, &fields);
                },
                .call => |call| blk: {
                    const words = try a.alloc(i64, call.args.len);
                    defer a.free(words);
                    for (call.args, words) |v, *w| {
                        w.* = values[v];
                        if (call.target == .builtin and m.managed(f.values[v])) _ = rt.fl_copy(w.*);
                    }
                    if (tail.isSelf(f, index, block, inst)) {
                        // Unlike the initial borrowed parameters, these can alias
                        // this frame's results. Retain each occurrence before
                        // releasing any owner (runtime.c, fl_copy/fl_drop).
                        block = f.blocks[0];
                        try owners.ensureTotalCapacity(a, words.len);
                        for (block.params, words) |param, word| {
                            values[param] = if (m.managed(f.values[param])) rt.fl_copy(word) else word;
                        }
                        for (owners.items) |v| rt.fl_drop(v);
                        owners.clearRetainingCapacity();
                        for (block.params) |param| {
                            if (m.managed(f.values[param])) owners.appendAssumeCapacity(values[param]);
                        }
                        continue :dispatch;
                    }
                    break :blk switch (call.target) {
                        .function => |callee| try eval(a, p, callee, words),
                        .foreign => |symbol| pure: {
                            if (std.mem.eql(u8, symbol, "fl_process_set_exit_status")) break :pure rt.fl_process_set_exit_status(words[0]);
                            if (std.mem.eql(u8, symbol, "fl_process_host_target")) {
                                const name = comptime @import("target.zig").Target.host.name();
                                break :pure rt.fl_literal(name.ptr, name.len);
                            }
                            if (std.mem.eql(u8, symbol, "fl_dict_get_borrow")) break :pure rt.fl_dict_get_borrow(words[0], words[1], words[2]);
                            // Only runtime primitives linked into the evaluator are available.
                            // Their ABI consumes copies of Core's borrowed inputs.
                            inline for (.{
                                .{ "writer_new", "bit_array_empty", "float_random" },
                                .{ "float_neg", "float_ceiling", "float_literal_bits", "float_parse", "float_to_string", "float_from_int", "float_truncate", "float_do_log", "float_exponential", "int_to_float", "int_bitwise_not", "int_random", "array_length", "bytes_from_string", "bytes_to_string", "bytes_from_list", "bytes_length", "string_byte_length", "string_length", "string_uppercase", "string_lowercase", "string_trim_start", "string_trim_end", "string_reverse", "string_hash", "writer_finish", "bit_array_from_string", "bit_array_to_string", "bit_array_bit_size", "bit_array_byte_size", "bit_array_concat", "bit_array_inspect" },
                                .{ "hash", "champ_slot", "champ_at", "inspect", "list_restore", "float_add", "float_sub", "float_mul", "float_div", "float_lt", "float_le", "float_gt", "float_ge", "float_eq", "float_ne", "float_do_power", "int_base_parse", "int_format_base", "int_bitwise_and", "int_bitwise_or", "int_bitwise_exclusive_or", "int_bitwise_shift_left", "int_bitwise_shift_right", "array_new", "array_new_managed", "array_get", "array_get_tag", "array_get_scalar", "bytes_decode", "bytes_skip_ascii_word", "bytes_skip_ascii_line", "bytes_skip_spaces", "string_drop_start", "string_drop_end", "string_starts_with", "suffix", "string_ends_with", "string_find", "string_less_than", "string_split", "writer_write", "bit_array_starts_with", "bit_array_tail_at" },
                                .{ "panic", "assert_fail", "equal", "champ_put", "list_push", "array_set", "array_set_or_keep", "bytes_get_or", "bytes_slice", "bytes_slice_utf8_or_empty", "string_byte_slice", "string_slice", "bit_array_slice", "bit_array_read_int", "bit_array_read_float", "bit_array_read_bits", "bit_array_read_string", "bit_array_read_codepoint" },
                                .{ "echo", "bit_array_push_int", "bit_array_push_float", "bit_array_push_bits", "bit_array_push_string", "bit_array_push_codepoint", "bit_array_int_at" },
                            }, 0..) |names, arity| {
                                const Fn = switch (arity) {
                                    0 => fn () callconv(.c) i64,
                                    1 => fn (i64) callconv(.c) i64,
                                    2 => fn (i64, i64) callconv(.c) i64,
                                    3 => fn (i64, i64, i64) callconv(.c) i64,
                                    4 => fn (i64, i64, i64, i64) callconv(.c) i64,
                                    else => unreachable,
                                };
                                inline for (names) |name| {
                                    if (words.len == arity and std.mem.eql(u8, symbol, "fl_" ++ name)) {
                                        const invoke = @extern(*const Fn, .{ .name = "fl_" ++ name });
                                        var inputs: std.meta.ArgsTuple(Fn) = undefined;
                                        inline for (0..arity) |i| inputs[i] = if (m.managed(f.values[call.args[i]])) rt.fl_copy(words[i]) else words[i];
                                        break :pure @call(.auto, invoke, inputs);
                                    }
                                }
                            }
                            return error.ForeignCallRequiresNativeBuild;
                        },
                        .builtin => |b| switch (b) {
                            .read_line => rt.fl_read_line(),
                            .parse => rt.fl_parse(words[0]),
                            .print => rt.fl_print(words[0]),
                            .println => rt.fl_println(words[0]),
                            .print_error => rt.fl_print_error(words[0]),
                            .println_error => rt.fl_println_error(words[0]),
                            .to_string => rt.fl_to_string(words[0]),
                            // Keep the reference path independent of the sized copy.
                            .concat => joined: {
                                var value = words[0];
                                for (words[1..]) |part| value = rt.fl_concat(value, part);
                                break :joined value;
                            },
                            .str_eq => rt.fl_str_eq(words[0], words[1]),
                        },
                    };
                },
                .copy, .drop => unreachable,
            };
            if (m.managed(f.values[id])) try owners.append(a, values[id]);
        }
        const edge = switch (block.term) {
            .ret => |id| return if (m.managed(f.result)) rt.fl_copy(values[id]) else values[id],
            .branch => |b| if (values[b.cond] != 0) b.yes else b.no,
            .jump => |e| e,
            .unreachable_case => trap(block.loc, "unreachable case"),
        };
        block = f.blocks[edge.block];
        // SSA plus acyclic edges means destination IDs are still unassigned.
        for (edge.args, block.params) |src, dst| values[dst] = values[src];
    }
}

fn trap(loc: m.Loc, reason: m.Str) noreturn {
    std.debug.print("{s}:{d}:{d}: {s}\n", .{ loc.path, loc.line, loc.column, reason });
    std.c.exit(70);
}

// Widen first, then check each operation's result. Unlike x86 idiv, this
// computes minInt % -1 without first overflowing a 64-bit quotient.
fn arithmetic(op: m.Binary, x: i128, y: i128, loc: m.Loc) i64 {
    const result: i128 = switch (op) {
        .add => x + y,
        .sub => x - y,
        .mul => x * y,
        .div => if (y == 0) 0 else @divTrunc(x, y),
        .rem => if (y == 0) 0 else @rem(x, y),
        .eq => @intFromBool(x == y),
        .ne => @intFromBool(x != y),
        .lt => @intFromBool(x < y),
        .le => @intFromBool(x <= y),
        .gt => @intFromBool(x > y),
        .ge => @intFromBool(x >= y),
    };
    return std.math.cast(i64, result) orelse trap(loc, "integer overflow");
}
