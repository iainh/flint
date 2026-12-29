//! Direct AMD64 emission from verified Owned IR. Instruction encodings:
//! Intel SDM vol. 2, ch. 2 (REX, ModR/M and SIB) and the opcode tables.
const std = @import("std");
const m = @import("model.zig");
const Object = @import("object.zig");
const Allocator = std.mem.Allocator;
const Reg = enum(u8) { ax = 0, cx = 1, dx = 2, si = 6, di = 7, r8, r9, r10, r11 };
const args = [_]Reg{ .di, .si, .dx, .cx, .r8, .r9 };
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
        .constant, .neg, .binary => false,
        else => true,
    };
}

fn allocate(a: Allocator, f: m.Function, homes: []Home) !usize {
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
                    outgoing = @max(outgoing, if (inst.op == .make) vs.len else vs.len -| args.len);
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

    // Linear scan with two caller-saved registers. Keep the ABI argument
    // registers and rax:rdx free for calls and signed division. A result
    // can reuse an operand's register once both inputs have been loaded.
    var slots: usize = 0;
    region = 1;
    for (f.blocks) |b| {
        for (b.params) |v| {
            slots += 1;
            homes[v] = .{ .slot = -@as(i32, @intCast(slots * 8)) };
        }
        var until = [_]usize{ 0, 0 };
        for (b.insts, 0..) |inst, i| {
            if (calls(inst)) region += 1;
            const v = inst.out orelse continue;
            for ([_]Reg{ .r10, .r11 }, &until) |reg, *last| {
                if (live[v].region != region or last.* > i) continue;
                homes[v] = .{ .reg = reg };
                last.* = live[v].last;
                break;
            } else {
                slots += 1;
                homes[v] = .{ .slot = -@as(i32, @intCast(slots * 8)) };
            }
        }
        region += 1;
    }
    return std.mem.alignForward(usize, (slots + outgoing) * 8, 16);
}

const Fixup = struct { at: usize, target: usize };
const Encoder = struct {
    obj: *Object,
    p: m.Program,
    f: m.Function,
    homes: []Home,
    jumps: std.ArrayList(Fixup) = .empty,
    allocator: Allocator,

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
        const r = @backingInt(dest);
        try e.bytes(&.{ 0x48 | (r >> 3), 0xb8 | (r & 7) });
        try e.obj.text().writeInt(u64, n, .little);
    }

    // MOV between a fixed register and either [rbp+disp32] or r10/r11.
    fn mov(e: Encoder, opcode: u8, reg: Reg, home: Home) !void {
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
        try e.mov(0x8b, reg, e.homes[v]);
    }
    fn save(e: Encoder, v: m.Value, reg: Reg) !void {
        try e.mov(0x89, reg, e.homes[v]);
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
        try e.jumps.append(e.allocator, .{ .at = try e.branch(&.{0xe9}), .target = target });
    }
    fn edge(e: *Encoder, to: m.Edge) !void {
        // Block parameters have distinct permanent slots. In the acyclic
        // v0.1 CFG no destination can be a source on its own incoming edge.
        for (to.args, e.f.blocks[to.block].params) |src, dst| {
            try e.load(.ax, src);
            try e.save(dst, .ax);
        }
        try e.jump(to.block);
    }

    fn trap(e: Encoder, loc: m.Loc, reason: m.Str) !void {
        try e.bytes(&.{ 0x48, 0x8d, 0x3d }); // lea rdi,[rip+path]
        try e.obj.constant(loc.path);
        try e.imm(.si, loc.line);
        try e.imm(.dx, loc.column);
        try e.bytes(&.{ 0x48, 0x8d, 0x0d }); // lea rcx,[rip+reason]
        try e.obj.constant(reason);
        try e.obj.call("fl_trap");
        try e.bytes(&.{ 0x0f, 0x0b }); // ud2: fl_trap cannot return
    }
    fn checked(e: Encoder, op: m.Str, loc: m.Loc) !void {
        try e.bytes(op);
        const ok = try e.branch(&.{ 0x0f, 0x81 }); // jno
        try e.trap(loc, "integer overflow");
        e.patch(ok, e.pos());
    }
    fn divide(e: Encoder, rem: bool, loc: m.Loc) !void {
        try e.bytes(&.{ 0x48, 0x85, 0xc9 }); // test rcx,rcx
        const nonzero = try e.branch(&.{ 0x0f, 0x85 });
        try e.trap(loc, if (rem) "remainder by zero" else "division by zero");
        e.patch(nonzero, e.pos());
        // IDIV raises #DE for MIN/-1 even when only the remainder is
        // wanted. Reduce all divisions by -1 to checked negation or zero.
        try e.bytes(&.{ 0x48, 0x83, 0xf9, 0xff });
        const ordinary = try e.branch(&.{ 0x0f, 0x85 });
        if (rem) try e.bytes(&.{ 0x31, 0xc0 }) else try e.checked(&.{ 0x48, 0xf7, 0xd8 }, loc);
        const done = try e.branch(&.{0xe9});
        e.patch(ordinary, e.pos());
        try e.bytes(&.{ 0x48, 0x99, 0x48, 0xf7, 0xf9 }); // cqo; idiv rcx
        if (rem) try e.bytes(&.{ 0x48, 0x89, 0xd0 });
        e.patch(done, e.pos());
    }

    fn stackArgs(e: Encoder, values: []const m.Value) !void {
        for (values, 0..) |v, i| {
            try e.load(.ax, v);
            try e.bytes(&.{ 0x48, 0x89, 0x84, 0x24 }); // mov [rsp+8*i],rax
            try e.disp(@intCast(8 * i));
        }
    }
    fn instruction(e: Encoder, inst: m.Inst) !void {
        try e.obj.location(inst.loc);
        switch (inst.op) {
            .constant => |n| try e.imm(.ax, @bitCast(n)),
            .neg => |v| {
                try e.load(.ax, v);
                try e.checked(&.{ 0x48, 0xf7, 0xd8 }, inst.loc);
            },
            .binary => |bin| {
                try e.load(.ax, bin.lhs);
                try e.load(.cx, bin.rhs);
                switch (bin.op) {
                    .add => try e.checked(&.{ 0x48, 0x01, 0xc8 }, inst.loc),
                    .sub => try e.checked(&.{ 0x48, 0x29, 0xc8 }, inst.loc),
                    .mul => try e.checked(&.{ 0x48, 0x0f, 0xaf, 0xc1 }, inst.loc),
                    .div, .rem => try e.divide(bin.op == .rem, inst.loc),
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
            .literal => |s| {
                try e.bytes(&.{ 0x48, 0x8d, 0x3d });
                try e.obj.constant(s);
                try e.imm(.si, s.len);
                try e.obj.call("fl_literal");
            },
            .call => |c| {
                const n = @min(args.len, c.args.len);
                try e.stackArgs(c.args[n..]);
                for (args[0..n], c.args[0..n]) |reg, v| try e.load(reg, v);
                try e.obj.call(switch (c.target) {
                    .function => |id| e.p.functions[id].symbol,
                    .builtin => |id| switch (id) {
                        inline else => |builtin| "fl_" ++ @tagName(builtin),
                    },
                });
            },
            .make => |box| {
                try e.stackArgs(box.args);
                var mask: u64 = 0;
                for (box.args, 0..) |v, i| {
                    if (m.managed(e.f.values[v])) mask |= @as(u64, 1) << @intCast(i);
                }
                try e.imm(.di, box.tag);
                try e.imm(.si, box.args.len);
                try e.imm(.dx, mask);
                try e.bytes(&.{ 0x48, 0x89, 0xe1 }); // mov rcx,rsp
                try e.obj.call("fl_make");
            },
            .field => |field| {
                try e.load(.di, field.base);
                try e.imm(.si, field.index);
                try e.obj.call("fl_field");
            },
            .copy, .drop, .tag => |v| {
                try e.load(.di, v);
                try e.obj.call(switch (inst.op) {
                    .copy => "fl_copy",
                    .drop => "fl_drop",
                    else => "fl_tag",
                });
            },
        }
        if (inst.out) |v| try e.save(v, .ax);
    }

    fn function(e: *Encoder, frame: usize) !void {
        const labels = try e.allocator.alloc(usize, e.f.blocks.len + 1);
        const start = e.pos();
        try e.obj.location(e.f.blocks[0].loc);
        // AMD64 psABI §3.2. After push rbp, rsp is 16-byte aligned. Reserve
        // outgoing stack arguments once, below spills, so it stays aligned.
        try e.bytes(&.{ 0x55, 0x48, 0x89, 0xe5, 0x48, 0x81, 0xec });
        try e.disp(@intCast(frame));
        for (e.f.blocks[0].params, 0..) |v, i| {
            if (i < args.len) try e.save(v, args[i]) else {
                try e.mov(0x8b, .ax, .{ .slot = @intCast(16 + 8 * (i - args.len)) });
                try e.save(v, .ax);
            }
        }
        for (e.f.blocks, 0..) |b, i| {
            labels[i] = e.pos();
            for (b.insts) |inst| try e.instruction(inst);
            try e.obj.location(b.loc);
            switch (b.term) {
                .ret => |v| {
                    try e.load(.ax, v);
                    try e.jump(e.f.blocks.len);
                },
                .jump => |to| try e.edge(to),
                .branch => |br| {
                    try e.load(.ax, br.cond);
                    try e.bytes(&.{ 0x48, 0x85, 0xc0 });
                    const no = try e.branch(&.{ 0x0f, 0x84 });
                    try e.edge(br.yes);
                    e.patch(no, e.pos());
                    try e.edge(br.no);
                },
                .unreachable_case => try e.trap(b.loc, "unreachable case"),
            }
        }
        labels[e.f.blocks.len] = e.pos();
        try e.bytes(&.{ 0xc9, 0xc3 });
        for (e.jumps.items) |j| e.patch(j.at, labels[j.target]);
        try e.obj.function(e.f.symbol, start);
    }
};

pub fn emit(a: Allocator, p: m.Program) ![]const u8 {
    std.debug.assert(p.stage == .owned);
    var obj = try Object.init(a);
    for (p.functions) |f| {
        const homes = try a.alloc(Home, f.values.len);
        const frame = try allocate(a, f, homes);
        var e = Encoder{ .obj = &obj, .p = p, .f = f, .homes = homes, .allocator = a };
        try e.function(frame);
    }
    return obj.finish();
}

test "C and Flint agree on register and stack arguments, spills and trap locations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const loc = m.Loc{ .path = "abi.fl", .line = 42, .column = 7 };
    const params = &[_]m.Value{ 0, 1, 2, 3, 4, 5, 6, 7 };
    const functions = [_]m.Function{
        .{ .symbol = "outer", .result = m.int, .values = &@as([11]m.Ty, @splat(m.int)), .blocks = &.{.{ .loc = loc, .params = params, .insts = &.{
            .{ .loc = loc, .out = 8, .op = .{ .constant = 11 } },
            .{ .loc = loc, .out = 9, .op = .{ .call = .{ .target = .{ .function = 1 }, .args = &.{ 7, 6, 5, 4, 3, 2, 1, 0 } } } },
            .{ .loc = loc, .out = 10, .op = .{ .binary = .{ .op = .add, .lhs = 8, .rhs = 9 } } },
        }, .term = .{ .ret = 10 } }} },
        .{ .symbol = "inner", .result = m.int, .values = &@as([11]m.Ty, @splat(m.int)), .blocks = &.{.{ .loc = loc, .params = params, .insts = &.{
            .{ .loc = loc, .out = 8, .op = .{ .binary = .{ .op = .sub, .lhs = 7, .rhs = 6 } } },
            .{ .loc = loc, .out = 9, .op = .{ .binary = .{ .op = .sub, .lhs = 4, .rhs = 5 } } },
            .{ .loc = loc, .out = 10, .op = .{ .binary = .{ .op = .div, .lhs = 8, .rhs = 9 } } },
        }, .term = .{ .ret = 10 } }} },
    };
    const p = m.Program{ .stage = .owned, .types = &.{.{ .name = "Int" }}, .functions = &functions };
    const object = try emit(a, p);
    try std.testing.expectEqualSlices(u8, object, try emit(a, p));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "abi.o", .data = object });
    const caller =
        \\#include <stdint.h>
        \\#include <stdlib.h>
        \\#include <string.h>
        \\extern int64_t outer(int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t,int64_t);
        \\static int expect_overflow;
        \\void fl_trap(const char *path, int64_t line, int64_t col, const char *why) {
        \\    exit(!expect_overflow || strcmp(path,"abi.fl") || line != 42 || col != 7 || strcmp(why,"integer overflow"));
        \\}
        \\int main(void) {
        \\    if (outer(2,19,4,7,8,9,10,20) != 6) return 2;
        \\    expect_overflow = 1;
        \\    outer(INT64_MIN,0,1,0,8,9,10,20);
        \\    return 3;
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "caller.c", .data = caller });
    for ([_][]const m.Str{ &.{ "cc", "-pie", "caller.c", "abi.o", "-o", "abi" }, &.{"./abi"} }) |argv| {
        const run = try std.process.run(a, io, .{ .cwd = .{ .dir = tmp.dir }, .argv = argv });
        if (!run.term.success()) {
            std.debug.print("{s}: {any} {s}\n", .{ argv[0], run.term, run.stderr });
            return error.NativeAbiFailure;
        }
    }
}
