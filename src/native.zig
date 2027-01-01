//! Direct emission from verified Owned IR. AMD64 encodings follow Intel
//! SDM vol. 2, ch. 2 and the opcode tables. See aarch64.zig for A64.
const std = @import("std");
const m = @import("model.zig");
const tail = @import("tail.zig");
const tasks = @import("task_abi.zig");
const cpu = @import("target.zig");
const Object = @import("object.zig");
const Fragment = @import("fragment.zig");
const Cache = @import("cache.zig").Cache;
const Allocator = std.mem.Allocator;
const Arm = @import("aarch64.zig");
const arm64 = cpu.arm64;
const Reg = if (arm64) Arm.Reg else enum(u8) { ax = 0, cx = 1, dx = 2, si = 6, di = 7, r8, r9, r10, r11 };
// Select the calling convention by host ABI, separately from the ISA.
const args = switch (cpu.Target.host) {
    .aarch64_linux_gnu => [_]Reg{ .x0, .x1, .x2, .x3, .x4, .x5, .x6, .x7 },
    .x86_64_linux_gnu => [_]Reg{ .di, .si, .dx, .cx, .r8, .r9 },
    .aarch64_linux_musl => unreachable, // static release target only
};
const temps = if (arm64) [_]Reg{ .x10, .x11 } else [_]Reg{ .r10, .r11 };
const result: Reg = if (arm64) .x0 else .ax;
const rhs: Reg = if (arm64) .x1 else .cx;
const Home = union(enum) { reg: Reg, slot: i32 };

// A region ends at a call or block boundary. Record all uses before
// assigning homes: a successor can precede its dominator in layout order.
const Interval = struct {
    region: ?usize = null,
    last: usize = 0,

    fn use(v: *Interval, region: usize, pos: usize) void {
        if (v.region == null) v.region = region;
        if (v.region != region) v.region = 0;
        v.last = pos;
    }
};

fn calls(inst: m.Inst) bool {
    return switch (inst.op) {
        .constant, .literal, .neg, .binary => false,
        .make => |box| box.args.len != 0,
        else => true,
    };
}

fn allocate(a: Allocator, p: m.Program, f: m.Function, homes: []Home) !usize {
    const live = try a.alloc(Interval, homes.len);
    @memset(live, .{});
    var region: usize = 1;
    var outgoing: usize = 0;
    for (f.blocks) |b| {
        for (b.insts, 0..) |inst, i| {
            switch (inst.op) {
                .constant, .literal => {},
                .neg, .copy, .drop, .tag => |v| live[v].use(region, i),
                .field => |field| live[field.base].use(region, i),
                .binary => |bin| {
                    live[bin.lhs].use(region, i);
                    live[bin.rhs].use(region, i);
                },
                .make, .call => {
                    const vs = if (inst.op == .make) inst.op.make.args else inst.op.call.args;
                    const n = if (inst.op == .make or m.concatMany(inst)) vs.len else if (tasks.dispatch(p, f, inst.op.call)) |d| d.arity(vs.len) -| args.len else vs.len -| args.len;
                    outgoing = @max(outgoing, n);
                    for (vs) |v| live[v].use(region, i);
                },
            }
            if (calls(inst)) region += 1;
        }
        const end = b.insts.len;
        switch (b.term) {
            .ret => |v| live[v].use(region, end),
            .branch => |br| {
                live[br.cond].use(region, end);
                for (br.yes.args) |v| live[v].use(region, end);
                for (br.no.args) |v| live[v].use(region, end);
            },
            .jump => |edge| for (edge.args) |v| live[v].use(region, end),
            .unreachable_case => {},
        }
        region += 1;
    }

    // Linear scan with two caller-saved registers. Keep the argument and
    // arithmetic registers free for calls and signed division. A result
    // can reuse an operand's register once both inputs have been loaded.
    var slots: usize = 0;
    region = 1;
    for (f.blocks) |b| {
        for (b.params) |v| {
            slots += 1;
            homes[v] = .{ .slot = -@as(i32, @intCast(slots * cpu.word_bytes)) };
        }
        var until: [temps.len]usize = @splat(0);
        for (b.insts, 0..) |inst, i| {
            if (calls(inst)) region += 1;
            const v = inst.out orelse continue;
            for (temps, &until) |reg, *last| {
                if (live[v].region != region or last.* > i) continue;
                homes[v] = .{ .reg = reg };
                last.* = live[v].last;
                break;
            } else {
                slots += 1;
                homes[v] = .{ .slot = -@as(i32, @intCast(slots * cpu.word_bytes)) };
            }
        }
        region += 1;
    }
    return std.mem.alignForward(usize, (slots + outgoing) * cpu.word_bytes, cpu.stack_alignment);
}

const Fixup = struct { at: usize, target: usize };
const Encoder = struct {
    obj: *Fragment,
    p: m.Program,
    f: m.Function,
    homes: []Home,
    jumps: std.ArrayList(Fixup) = .empty,
    allocator: Allocator,

    fn arm(e: Encoder) Arm {
        return .{ .obj = e.obj };
    }

    fn pos(e: Encoder) usize {
        return e.obj.text().end;
    }
    fn bytes(e: Encoder, b: m.Str) !void {
        try e.obj.text().writeAll(b);
    }
    fn disp(e: Encoder, d: i32) !void {
        try e.obj.text().writeInt(i32, d, .little);
    }

    fn imm(e: Encoder, dest: Reg, n: u64) !void {
        if (arm64) return e.arm().imm(dest, n);
        const r = @backingInt(dest);
        try e.bytes(&.{ 0x48 | (r >> 3), 0xb8 | (r & 7) });
        try e.obj.text().writeInt(u64, n, .little);
    }

    // Move between a fixed register and a frame slot or temporary register.
    fn mov(e: Encoder, read: bool, reg: Reg, home: Home) !void {
        if (arm64) return switch (home) {
            .slot => |d| e.arm().memory(read, reg, .fp, d),
            .reg => |other| if (read) e.arm().move(reg, other) else e.arm().move(other, reg),
        };
        const opcode: u8 = if (read) 0x8b else 0x89;
        const r = @backingInt(reg);
        const rex = 0x48 | ((r >> 3) << 2);
        const field = (r & 7) << 3;
        switch (home) {
            .slot => |d| {
                try e.bytes(&.{ rex, opcode, 0x85 | field });
                try e.disp(d);
            },
            .reg => |other| try e.bytes(&.{ rex | 1, opcode, 0xc0 | field | (@backingInt(other) & 7) }),
        }
    }
    fn load(e: Encoder, reg: Reg, v: m.Value) !void {
        try e.mov(true, reg, e.homes[v]);
    }
    fn save(e: Encoder, v: m.Value, reg: Reg) !void {
        try e.mov(false, reg, e.homes[v]);
    }

    fn branch(e: Encoder, op: m.Str) !usize {
        try e.bytes(op);
        try e.disp(0);
        return e.pos() - 4;
    }
    fn patch(e: Encoder, at: usize, target: usize) void {
        const delta = @as(i64, @intCast(target)) - @as(i64, @intCast(at + 4));
        std.mem.writeInt(i32, e.obj.text().buffered()[at..][0..4], @intCast(delta), .little);
    }
    fn jump(e: *Encoder, target: usize) !void {
        const at = try e.branch(if (arm64) &.{} else &.{0xe9});
        try e.jumps.append(e.allocator, .{ .at = at, .target = target });
    }
    fn edge(e: *Encoder, to: m.Edge) !void {
        // Block parameters have distinct permanent slots. In the acyclic
        // v0.1 CFG no destination can be a source on its own incoming edge.
        for (to.args, e.f.blocks[to.block].params) |src, dst| {
            try e.load(result, src);
            try e.save(dst, result);
        }
        try e.jump(to.block);
    }

    fn trap(e: Encoder, reason: m.Str) !void {
        if (arm64) return e.arm().trap(reason);
        try e.bytes(&.{ 0x48, 0x8d, 0x3d }); // lea rdi,[rip+path]
        try e.obj.mark(.path, "");
        try e.bytes(&.{ 0x48, 0xbe }); // movabs rsi,line
        try e.obj.mark(.line, "");
        try e.bytes(&.{ 0x48, 0xba }); // movabs rdx,column
        try e.obj.mark(.column, "");
        try e.bytes(&.{ 0x48, 0x8d, 0x0d }); // lea rcx,[rip+reason]
        try e.obj.mark(.constant, reason);
        try e.obj.call("fl_trap");
        try e.bytes(&.{ 0x0f, 0x0b }); // ud2: fl_trap cannot return
    }
    fn checked(e: Encoder, op: m.Str) !void {
        try e.bytes(op);
        const ok = try e.branch(&.{ 0x0f, 0x81 }); // jno
        try e.trap("integer overflow");
        e.patch(ok, e.pos());
    }
    fn divide(e: Encoder, rem: bool) !void {
        // IDIV raises #DE for MIN/-1 even when only the remainder is
        // wanted. Reduce all divisions by -1 to checked negation or zero.
        try e.bytes(&.{ 0x48, 0x83, 0xf9, 0xff });
        const ordinary = try e.branch(&.{ 0x0f, 0x85 });
        if (rem) try e.bytes(&.{ 0x31, 0xc0 }) else try e.checked(&.{ 0x48, 0xf7, 0xd8 });
        const done = try e.branch(&.{0xe9});
        e.patch(ordinary, e.pos());
        try e.bytes(&.{ 0x48, 0x85, 0xc9 }); // test rcx,rcx
        const nonzero = try e.branch(&.{ 0x0f, 0x85 });
        try e.bytes(&.{ 0x31, 0xc0 }); // xor eax,eax
        const zero = try e.branch(&.{0xe9});
        e.patch(nonzero, e.pos());
        try e.bytes(&.{ 0x48, 0x99, 0x48, 0xf7, 0xf9 }); // cqo; idiv rcx
        if (rem) try e.bytes(&.{ 0x48, 0x89, 0xd0 });
        e.patch(zero, e.pos());
        e.patch(done, e.pos());
    }

    fn stackArgs(e: Encoder, values: []const m.Value) !void {
        for (values, 0..) |v, i| {
            try e.load(result, v);
            const offset: i32 = @intCast(cpu.word_bytes * i);
            if (arm64) {
                try e.arm().memory(false, result, .sp, offset);
            } else {
                try e.bytes(&.{ 0x48, 0x89, 0x84, 0x24 }); // mov [rsp+8*i],rax
                try e.disp(offset);
            }
        }
    }
    fn callArgs(e: Encoder, values: []const m.Value) !void {
        const n = @min(args.len, values.len);
        try e.stackArgs(values[n..]);
        for (args[0..n], values[0..n]) |reg, v| try e.load(reg, v);
    }
    fn address(e: Encoder, dest: Reg, kind: Fragment.Kind, data: m.Str) !void {
        if (arm64) return e.arm().address(dest, kind, data);
        // actor_launch takes its apply address in r9. Put the high register
        // bit in REX.R, not in the ModRM addressing mode.
        const r = @backingInt(dest);
        try e.bytes(&.{ 0x48 | ((r >> 3) << 2), 0x8d, 0x05 | ((r & 7) << 3) });
        try e.obj.mark(kind, data);
    }

    fn instruction(e: Encoder, inst: m.Inst) !void {
        switch (inst.op) {
            .constant => |n| try e.imm(result, @bitCast(n)),
            .neg => |v| {
                try e.load(result, v);
                if (arm64) try e.arm().negate() else try e.checked(&.{ 0x48, 0xf7, 0xd8 });
            },
            .binary => |bin| {
                try e.load(result, bin.lhs);
                try e.load(rhs, bin.rhs);
                if (arm64) try e.arm().binary(bin.op) else switch (bin.op) {
                    .add => try e.checked(&.{ 0x48, 0x01, 0xc8 }),
                    .sub => try e.checked(&.{ 0x48, 0x29, 0xc8 }),
                    .mul => try e.checked(&.{ 0x48, 0x0f, 0xaf, 0xc1 }),
                    .div, .rem => try e.divide(bin.op == .rem),
                    else => {
                        const cc: u8 = switch (bin.op) {
                            .eq => 0x94,
                            .ne => 0x95,
                            .lt => 0x9c,
                            .le => 0x9e,
                            .gt => 0x9f,
                            .ge => 0x9d,
                            else => unreachable,
                        };
                        try e.bytes(&.{ 0x48, 0x39, 0xc8, 0x0f, cc, 0xc0, 0x0f, 0xb6, 0xc0 }); // cmp; setcc al; movzx eax,al
                    },
                }
            },
            .literal => |s| try e.address(result, .literal, s),
            .call => |c| if (m.concatMany(inst)) {
                try e.stackArgs(c.args);
                try e.imm(args[0], c.args.len);
                if (arm64) try e.arm().word(0x910003e1) else try e.bytes(&.{ 0x48, 0x89, 0xe6 }); // arg 2 = sp
                try e.obj.call("fl_concat_many");
            } else {
                try e.callArgs(c.args);
                if (tasks.dispatch(e.p, e.f, c)) |d| {
                    if (d.unlimited) try e.imm(args[2], std.math.maxInt(i64));
                    const i = d.arity(c.args.len) - d.count;
                    // The code pointer always fits in an argument register.
                    // All four layout flags fit in registers on AAPCS64.
                    if (d.apply) |symbol| try e.address(args[i - 1], .address, symbol);
                    for (d.flags[0..d.count], i..) |flag, j| {
                        if (arm64 or j < args.len) try e.imm(args[j], flag) else {
                            try e.bytes(&.{ 0x48, 0xc7, 0x44, 0x24, @intCast((j - args.len) * cpu.word_bytes) });
                            try e.disp(@intCast(flag));
                        }
                    }
                    try e.obj.call(d.name);
                } else try e.obj.call(switch (c.target) {
                    .function => |id| e.p.functions[id].symbol,
                    .foreign => |symbol| symbol,
                    .builtin => |id| switch (id) {
                        inline else => |builtin| "fl_" ++ @tagName(builtin),
                    },
                });
            },
            .make => |box| if (box.args.len == 0) {
                try e.address(result, .singleton, std.mem.asBytes(&box.tag));
            } else {
                try e.stackArgs(box.args);
                var mask: u64 = 0;
                for (box.args, 0..) |v, i| {
                    if (m.managed(e.f.values[v])) mask |= @as(u64, 1) << @intCast(i);
                }
                try e.imm(args[0], box.tag);
                try e.imm(args[1], box.args.len);
                try e.imm(args[2], mask);
                if (arm64) try e.arm().word(0x910003e3) else try e.bytes(&.{ 0x48, 0x89, 0xe1 }); // arg 4 = sp
                try e.obj.call("fl_make");
            },
            .field => |field| {
                try e.load(args[0], field.base);
                try e.imm(args[1], field.index);
                try e.obj.call(if (field.borrowed) "fl_field_borrow" else "fl_field");
            },
            .copy, .drop, .tag => |v| {
                try e.load(args[0], v);
                try e.obj.call(switch (inst.op) {
                    .copy => "fl_copy",
                    .drop => "fl_drop",
                    else => "fl_tag",
                });
            },
        }
        if (inst.out) |v| try e.save(v, result);
    }

    fn saveParams(e: Encoder, stack_base: i32) !void {
        for (e.f.blocks[0].params, 0..) |v, i| {
            if (i < args.len) try e.save(v, args[i]) else {
                try e.mov(true, result, .{ .slot = stack_base + @as(i32, @intCast(cpu.word_bytes * (i - args.len))) });
                try e.save(v, result);
            }
        }
    }

    fn function(e: *Encoder, index: usize, frame: usize) !void {
        const labels = try e.allocator.alloc(usize, e.f.blocks.len + 1);
        try e.obj.mark(.row, "");
        // Reserve outgoing arguments below spills, keeping SP 16-byte aligned.
        if (arm64) {
            try e.arm().prologue(frame);
        } else {
            try e.bytes(&.{ 0x55, 0x48, 0x89, 0xe5, 0x48, 0x81, 0xec });
            try e.disp(@intCast(frame));
        }
        try e.saveParams(2 * cpu.word_bytes); // saved frame pointer and return address
        blocks: for (e.f.blocks, 0..) |b, i| {
            labels[i] = e.pos();
            for (b.insts) |inst| {
                try e.obj.mark(.row, "");
                if (!tail.isSelf(e.f, index, b, inst)) {
                    try e.instruction(inst);
                    continue;
                }
                // Stage all operands before overwriting any parameter. The
                // outgoing area starts one frame below the frame pointer.
                // Owned calls transfer references just like edges (model.zig).
                try e.callArgs(inst.op.call.args);
                try e.saveParams(-@as(i32, @intCast(frame)));
                try e.obj.mark(.row, "");
                try e.jump(0);
                continue :blocks;
            }
            try e.obj.mark(.row, "");
            switch (b.term) {
                .ret => |v| {
                    try e.load(result, v);
                    try e.jump(e.f.blocks.len);
                },
                .jump => |to| try e.edge(to),
                .branch => |br| {
                    try e.load(result, br.cond);
                    // Skip a full-range B on true rather than limiting the
                    // size of the true edge to the range of CBZ.
                    if (arm64) try e.arm().word(0xb5000040) else try e.bytes(&.{ 0x48, 0x85, 0xc0 });
                    const no = try e.branch(if (arm64) &.{} else &.{ 0x0f, 0x84 });
                    try e.edge(br.yes);
                    if (arm64) try e.arm().patch(no, e.pos()) else e.patch(no, e.pos());
                    try e.edge(br.no);
                },
                .unreachable_case => try e.trap("unreachable case"),
            }
        }
        labels[e.f.blocks.len] = e.pos();
        if (arm64) try e.arm().epilogue() else try e.bytes(&.{ 0xc9, 0xc3 });
        for (e.jumps.items) |j| {
            if (arm64) try e.arm().patch(j.at, labels[j.target]) else e.patch(j.at, labels[j.target]);
        }
    }
};

// DESIGN §13, “What makes a caller reusable”: the entry contract
// includes ownership, but a box crosses the boundary as one pointer. Only
// code inspecting or constructing it depends on its tags and field layouts.
fn shape(t: m.Ty) u8 {
    return @intCast(@min(t, m.float + 1));
}

fn abi(w: *std.Io.Writer, f: m.Function) !void {
    try w.writeInt(u32, @intCast(f.symbol.len), .little);
    try w.writeAll(f.symbol);
    try w.writeByte(shape(f.result));
    const params = f.blocks[0].params;
    try w.writeInt(u32, @intCast(params.len), .little);
    for (params) |v| try w.writeByte(shape(f.values[v]));
}

fn layout(w: *std.Io.Writer, ty: m.Type) !void {
    try w.writeInt(u32, @intCast(ty.variants.len), .little);
    for (ty.variants) |fields| {
        try w.writeInt(u32, @intCast(fields.len), .little);
        for (fields) |t| try w.writeByte(shape(t));
    }
}

// Local IR numbers are stable within this body. Never serialize program
// indices: replace function IDs with symbolic ABI records and types with
// representation facts. Bump the namespace for encoding or runtime changes.
fn fragmentKey(a: Allocator, p: m.Program, f: m.Function) !m.Str {
    var buf = std.Io.Writer.Allocating.init(a);
    const w = &buf.writer;
    try w.writeAll("native-v4:" ++ cpu.abi_id ++ ":");
    try abi(w, f);
    try w.writeInt(u32, @intCast(f.values.len), .little);
    for (f.values) |t| try w.writeByte(shape(t));
    for (f.blocks) |b| {
        try std.json.Stringify.value(b.params, .{}, w);
        try w.writeInt(u32, @intCast(b.insts.len), .little);
        for (b.insts) |inst| {
            try w.writeInt(u32, inst.out orelse std.math.maxInt(u32), .little);
            if (inst.op == .call and inst.op.call.target == .function) {
                try w.writeByte('F');
                try abi(w, p.functions[inst.op.call.target.function]);
                try std.json.Stringify.value(inst.op.call.args, .{}, w);
                continue;
            }
            try std.json.Stringify.value(inst.op, .{}, w);
            if (inst.op == .call) if (tasks.dispatch(p, f, inst.op.call)) |d| try std.json.Stringify.value(d, .{}, w);
            switch (inst.op) {
                .make => try layout(w, p.types[f.values[inst.out.?]]),
                .tag => |v| try layout(w, p.types[f.values[v]]),
                .field => |field| try layout(w, p.types[f.values[field.base]]),
                else => {},
            }
        }
        try std.json.Stringify.value(b.term, .{}, w);
    }
    return buf.written();
}

pub fn emit(a: Allocator, p: m.Program) ![]const u8 {
    return assemble(a, p, null);
}

pub fn emitCached(a: Allocator, p: m.Program, cache: *Cache) ![]const u8 {
    return assemble(a, p, cache);
}

fn assemble(a: Allocator, p: m.Program, cache: ?*Cache) !m.Str {
    std.debug.assert(p.stage == .owned);
    var obj = try Object.init(a);
    for (p.functions, 0..) |f, index| {
        // Bind each row to the current prologue, instruction or terminator.
        // A comment can move all three without changing the fragment.
        var rows: std.ArrayList(m.Loc) = .empty;
        try rows.append(a, f.blocks[0].loc);
        for (f.blocks) |b| {
            for (b.insts) |inst| try rows.append(a, inst.loc);
            try rows.append(a, b.loc);
        }
        const key = if (cache != null) try fragmentKey(a, p, f) else "";
        if (cache) |c| {
            if (c.get(a, key)) |data| {
                if (Fragment.valid(data, rows.items.len)) {
                    try obj.append(f.symbol, data, rows.items);
                    continue;
                }
            }
        }
        var fragment = Fragment.init(a);
        const homes = try a.alloc(Home, f.values.len);
        const frame = try allocate(a, p, f, homes);
        var e = Encoder{ .obj = &fragment, .p = p, .f = f, .homes = homes, .allocator = a };
        try e.function(index, frame);
        const data = try fragment.finish();
        if (cache) |c| {
            c.generated(f.symbol, "fragment missing or invalid");
            c.put(key, data);
        }
        try obj.append(f.symbol, data, rows.items);
    }
    return obj.finish();
}

test "box layout belongs to its constructor, not the forwarding caller's ABI" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cache = Cache.init(std.testing.io, false);
    defer cache.deinit();
    const loc = m.Loc{ .path = "box.fl", .line = 1, .column = 1 };
    var types = [_]m.Type{ .{ .name = "Int" }, .{ .name = "Bool" }, .{ .name = "Nil" }, .{ .name = "String" }, .{ .name = "Float" }, .{ .name = "Box", .variants = &.{&.{}} } };
    const p = m.Program{ .stage = .owned, .types = &types, .functions = &.{
        .{ .symbol = "box", .result = 5, .values = &.{5}, .blocks = &.{.{ .loc = loc, .insts = &.{
            .{ .loc = loc, .out = 0, .op = .{ .make = .{ .tag = 0, .args = &.{} } } },
        }, .term = .{ .ret = 0 } }} },
        .{ .symbol = "forward", .result = 5, .values = &.{5}, .blocks = &.{.{ .loc = loc, .insts = &.{
            .{ .loc = loc, .out = 0, .op = .{ .call = .{ .target = .{ .function = 0 }, .args = &.{} } } },
        }, .term = .{ .ret = 0 } }} },
    } };
    _ = try emitCached(a, p, &cache);
    types[5].variants = &.{ &.{}, &.{m.string} };
    cache.begin(a);
    try std.testing.expectEqualSlices(u8, try emit(a, p), try emitCached(a, p, &cache));
    try std.testing.expectEqual(1, cache.generations.items.len);
    try std.testing.expectEqualStrings("box", cache.generations.items[0].symbol);
}

test "C and Flint agree on register and stack arguments, spills and trap locations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loc = m.Loc{ .path = "abi.fl", .line = 42, .column = 7 };
    const params = &[_]m.Value{ 0, 1, 2, 3, 4, 5, 6, 7 };
    var outer = [_]m.Inst{
        .{ .loc = loc, .out = 8, .op = .{ .constant = 11 } },
        .{ .loc = loc, .out = 9, .op = .{ .call = .{ .target = .{ .function = 1 }, .args = &.{ 7, 6, 5, 4, 3, 2, 1, 0 } } } },
        .{ .loc = loc, .out = 10, .op = .{ .binary = .{ .op = .add, .lhs = 8, .rhs = 9 } } },
    };
    var inner = [_]m.Inst{
        .{ .loc = loc, .out = 8, .op = .{ .binary = .{ .op = .sub, .lhs = 7, .rhs = 6 } } },
        .{ .loc = loc, .out = 9, .op = .{ .binary = .{ .op = .sub, .lhs = 4, .rhs = 5 } } },
        .{ .loc = loc, .out = 10, .op = .{ .binary = .{ .op = .div, .lhs = 8, .rhs = 9 } } },
    };
    var functions = [_]m.Function{
        .{ .symbol = "outer", .result = m.int, .values = &@as([11]m.Ty, @splat(m.int)), .blocks = &.{.{ .loc = loc, .params = params, .insts = &outer, .term = .{ .ret = 10 } }} },
        .{ .symbol = "inner", .result = m.int, .values = &@as([11]m.Ty, @splat(m.int)), .blocks = &.{.{ .loc = loc, .params = params, .insts = &inner, .term = .{ .ret = 10 } }} },
    };
    const p = m.Program{ .stage = .owned, .types = &.{.{ .name = "Int" }}, .functions = &functions };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    {
        var cold = Cache.init(io, true);
        cold.root = tmp.dir;
        defer cold.deinit();
        cold.begin(a);
        try std.testing.expectEqualSlices(u8, try emit(a, p), try emitCached(a, p, &cold));
        try std.testing.expectEqual(2, cold.generations.items.len);
    }

    // Move the trapping division and reorder definitions. Neither change
    // requires instruction selection, even with an empty resident cache.
    var cache = Cache.init(io, true);
    cache.root = tmp.dir;
    defer cache.deinit();
    std.mem.swap(m.Function, &functions[0], &functions[1]);
    outer[1].op.call.target.function = 0;
    // Both coordinates need more than one A64 move-wide instruction.
    inner[2].loc = .{ .path = "moved.fl", .line = 65538, .column = 196612 };
    cache.begin(a);
    const object = try emitCached(a, p, &cache);
    try std.testing.expectEqual(0, cache.generations.items.len);
    try std.testing.expectEqualSlices(u8, try emit(a, p), object);

    inner[2].op.binary.op = .rem;
    cache.begin(a);
    try std.testing.expectEqualSlices(u8, try emit(a, p), try emitCached(a, p, &cache));
    try std.testing.expectEqual(1, cache.generations.items.len);
    try std.testing.expectEqualStrings("inner", cache.generations.items[0].symbol);

    const caller =
        \\#include <stdint.h>
        \\#include <stdlib.h>
        \\#include <string.h>
        \\extern int64_t outer(int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t);
        \\static int expect_overflow;
        \\void fl_trap(const char *path, int64_t line, int64_t col, const char *why) {
        \\    exit(!expect_overflow || strcmp(path,"moved.fl") || line != 65538 || col != 196612 || strcmp(why,"integer overflow"));
        \\}
        \\int main(void) {
        \\    if (outer(2,19,4,7,8,9,10,20) != 6) return 2;
        \\    expect_overflow = 1;
        \\    outer(INT64_MIN,0,1,0,8,9,10,20);
        \\    return 3;
        \\}
    ;
    try checkAbi(a, tmp.dir, object, caller);
}

test "packed functions share immutable strings and fieldless boxes by value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loc = m.Loc{ .path = "values.fl", .line = 1, .column = 1 };
    const text = m.Inst{ .loc = loc, .out = 0, .op = .{ .literal = "a\x00b" } };
    const first = m.Inst{ .loc = loc, .out = 0, .op = .{ .make = .{ .tag = 0, .args = &.{} } } };
    const second = m.Inst{ .loc = loc, .out = 0, .op = .{ .make = .{ .tag = 1, .args = &.{} } } };
    var functions: [5]m.Function = undefined;
    inline for (&functions, .{ "text1", "first", "second", "text2", "again" }, .{ text, first, second, text, first }) |*f, name, inst| {
        const ty: m.Ty = if (inst.op == .literal) m.string else 5;
        f.* = .{ .symbol = name, .result = ty, .values = &.{ty}, .blocks = &.{.{ .loc = loc, .insts = &.{inst}, .term = .{ .ret = 0 } }} };
    }
    const p = m.Program{ .stage = .owned, .types = &.{ .{ .name = "Int" }, .{ .name = "Bool" }, .{ .name = "Nil" }, .{ .name = "String" }, .{ .name = "Float" }, .{ .name = "Box", .variants = &.{ &.{}, &.{} } } }, .functions = &functions };
    var cache = Cache.init(std.testing.io, false);
    defer cache.deinit();
    _ = try emitCached(a, p, &cache);
    std.mem.swap(m.Function, &functions[0], &functions[1]);
    cache.begin(a);
    const object = try emitCached(a, p, &cache);
    try std.testing.expectEqual(0, cache.generations.items.len);
    try std.testing.expectEqualSlices(u8, try emit(a, p), object);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try checkAbi(a, tmp.dir, object,
        \\#include <stdint.h>
        \\#include <string.h>
        \\typedef const uint64_t *Value;
        \\extern Value text1(void), text2(void), first(void), second(void), again(void);
        \\static int valid(Value v, uint64_t n) {
        \\    // v[2] also holds the array flag and object kind bytes, both zero.
        \\    return (uintptr_t)v % 8 == 0 && v[0] == UINT64_MAX && !v[1] && v[2] == n && !((const unsigned char *)v)[21];
        \\}
        \\int main(void) {
        \\    if (!valid(text1(), 0) || text1()[3] != 3 || memcmp(text1() + 4, "a\0b", 4)) return 1;
        \\    if (!valid(first(), 0) || !valid(second(), 1)) return 2;
        \\    return text1() != text2() || first() != again();
        \\}
    );
}

fn checkAbi(a: Allocator, dir: std.Io.Dir, object: m.Str, caller: m.Str) !void {
    const io = std.testing.io;
    try dir.writeFile(io, .{ .sub_path = "abi.o", .data = object });
    try dir.writeFile(io, .{ .sub_path = "caller.c", .data = caller });
    for ([_][]const m.Str{ &.{ "cc", "-pie", "caller.c", "abi.o", "-o", "abi" }, &.{"./abi"} }) |argv| {
        const run = try std.process.run(a, io, .{ .cwd = .{ .dir = dir }, .argv = argv });
        if (!run.term.success()) {
            std.debug.print("{s}: {any} {s}\n", .{ argv[0], run.term, run.stderr });
            return error.NativeAbiFailure;
        }
    }
}

test "self calls through nested joins swap register and stack arguments and retain aliases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const main = try @import("parser.zig").parse(a, &d, "main", "main.fl",
        \\fn loop(n: Int, a: Int, b: Int, x: String, y: String, z: String, u: Int, v: Int, c: Int, d: Int) -> Int {
        \\  case n {
        \\    0 -> case x == "live" { True -> a * 1000 + b * 100 + c * 10 + d False -> 0 }
        \\    _ -> case n > 0 {
        \\      True -> loop(n - 1, c, d, y, "live", y, v, u, a, b)
        \\      False -> -1
        \\    }
        \\  }
        \\}
        \\fn count(n: Int) -> Int { case n { 0 -> 0 _ -> count(n - 1) + 1 } }
        \\pub fn main() -> Nil { assert loop(100001, 1, 2, "a", "b", "c", 5, 6, 3, 4) == 3412 assert count(3) == 3 }
    );
    const modules = try @import("specialize.zig").lower(a, &d, &.{main});
    const core = try @import("sema.zig").lower(a, &d, modules);
    const owned = try @import("ir.zig").own(a, core);
    try @import("ir.zig").verify(a, owned);
    try std.testing.expectEqual(0, try @import("interpreter.zig").run(std.heap.c_allocator, core));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "program.o", .data = try emit(a, owned) });
    try tmp.dir.writeFile(io, .{ .sub_path = "runtime.o", .data = @embedFile("runtime.o") });
    for ([_][]const m.Str{ &.{ "cc", "program.o", "runtime.o", "-o", "loop" }, &.{ "sh", "-c", "ulimit -s 64 && exec ./loop" } }) |argv| {
        const run = try std.process.run(a, io, .{ .cwd = .{ .dir = tmp.dir }, .argv = argv });
        try std.testing.expect(run.term.success());
    }
}
