//! DESIGN §§13–14. Lower verified Owned IR to LLVM, leaving target-specific
//! argument placement and PIC relocations to clang. See rt.h for the ABI.
const std = @import("std");
const Target = @import("target.zig").Target;
const m = @import("model.zig");
const ranges = @import("ranges.zig");
const Allocator = std.mem.Allocator;
const Str = m.Str;

pub fn emit(a: Allocator, io: std.Io, d: *m.Diagnostic, p: m.Program, target: Target) !Str {
    std.debug.assert(p.stage == .owned);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, "build");
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const path = try std.fmt.allocPrint(a, "build/.flint-{x}.ll", .{&nonce});
    const file = try cwd.createFile(io, path, .{ .exclusive = true });
    defer cwd.deleteFile(io, path) catch {};
    defer file.close(io);
    var buffer: [16384]u8 = undefined;
    var out = file.writerStreaming(io, &buffer);
    var e = Emitter{ .a = a, .w = &out.interface, .p = p };
    e.module(target) catch |err| return out.err orelse err;
    try out.flush();
    const loc = m.Loc{ .path = "llvm", .line = 1, .column = 1 };
    const run = std.process.run(a, io, .{ .argv = &.{ "clang", target.clangArg(), "-x", "ir", "-O2", "-fPIC", "-c", path, "-o", "-" } }) catch |err|
        return d.fail(loc, "cannot run clang: {s}", .{@errorName(err)});
    if (!run.term.success()) return d.fail(loc, "clang failed ({any}): {s}", .{ run.term, run.stderr });
    return run.stdout;
}

const Emitter = struct {
    a: Allocator,
    w: *std.Io.Writer,
    p: m.Program,
    strings: std.StringArrayHashMapUnmanaged(void) = .empty,
    literals: std.StringArrayHashMapUnmanaged(void) = .empty,
    tags: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,
    imports: std.StringArrayHashMapUnmanaged(usize) = .empty,
    checks: usize = 0,
    proofs: []const ranges.Proof = &.{},
    names: []m.Value = &.{},

    fn string(e: *Emitter, bytes: Str) !usize {
        return (try e.strings.getOrPut(e.a, bytes)).index;
    }

    fn module(e: *Emitter, target: Target) !void {
        const w = e.w;
        try w.print("source_filename = \"flint\"\ntarget triple = \"{s}\"\n", .{target.triple()});
        // LLVM LangRef, parameter attributes: returned describes identity,
        // not purity. fl_copy writes the count. Tag and raw projection only
        // read live boxes and always terminate (runtime.c), so LLVM may
        // discard unused reads. Neither is safe to speculate before a guard.
        try w.writeAll(
            \\declare {i64,i1} @llvm.sadd.with.overflow.i64(i64,i64)
            \\declare {i64,i1} @llvm.ssub.with.overflow.i64(i64,i64)
            \\declare {i64,i1} @llvm.smul.with.overflow.i64(i64,i64)
            \\declare void @fl_trap(ptr,i64,i64,ptr) cold noreturn
            \\declare i64 @fl_make(i64,i64,i64,ptr nocapture readonly)
            \\declare i64 @fl_field(i64,i64)
            \\declare i64 @fl_field_borrow(i64,i64) readonly nounwind willreturn
            \\declare i64 @fl_copy(i64 returned)
            \\declare void @fl_drop(i64)
            \\declare i64 @fl_tag(i64) readonly nounwind willreturn
            \\
        );
        var scratch = std.heap.ArenaAllocator.init(e.a);
        defer scratch.deinit();
        for (e.p.functions, 0..) |f, id| {
            _ = scratch.reset(.retain_capacity);
            e.names = try scratch.allocator().alloc(m.Value, f.values.len);
            for (e.names, 0..) |*name, i| name.* = @intCast(i);
            const general = try ranges.analyze(scratch.allocator(), f, null);
            if (@import("countdown.zig").counter(e.p, id)) |counter| {
                const fast = try ranges.analyze(scratch.allocator(), f, counter);
                // A safe decrement alone rarely pays for a second body.
                // Require a division or remainder that loses its sign work.
                for (general, fast) |before, after| {
                    if (!before.unsigned and after.unsigned) break;
                } else {
                    try e.function(scratch.allocator(), f, id, general, "");
                    continue;
                }
                // As in LLVM LoopVersioning, dispatch outside the loop. Both
                // copies recurse directly, so neither repeats the sign test.
                // Dots cannot occur in Flint identifiers or C import names.
                const params = f.blocks[0].params;
                try w.print("define {s}i64 @{s}(", .{ linkage(f), f.symbol });
                try e.arguments(params);
                try w.print(") {{\n%ok = icmp sge i64 %v{d}, 0\nbr i1 %ok, label %fast, label %slow\n", .{counter});
                inline for (.{ "fast", "slow" }) |path| {
                    try w.print(path ++ ":\n%result." ++ path ++ " = musttail call i64 @{s}." ++ path ++ "(", .{f.symbol});
                    try e.arguments(params);
                    try w.writeAll(")\nret i64 %result." ++ path ++ "\n");
                }
                try w.writeAll("}\n");
                try e.function(scratch.allocator(), f, id, fast, ".fast");
                try e.function(scratch.allocator(), f, id, general, ".slow");
            } else try e.function(scratch.allocator(), f, id, general, "");
        }
        for (e.imports.keys(), e.imports.values()) |name, arity| {
            try w.print("declare i64 @{s}(", .{name});
            // bytes.c shares the String representation without examining it.
            // The two borrowed readers inspect memory behind integer handles,
            // so neither readnone nor argmemonly would be valid for them.
            if (std.mem.eql(u8, name, "fl_bytes_from_string")) {
                try w.writeAll("i64 returned) readnone nounwind willreturn\n");
                continue;
            }
            for (0..arity) |i| try w.writeAll(if (i == 0) "i64" else ",i64");
            const read = std.mem.eql(u8, name, "fl_str_eq_borrow") or std.mem.eql(u8, name, "fl_bytes_get_or_borrow");
            try w.writeAll(if (read) ") readonly nounwind willreturn\n" else ")\n");
        }
        // fl_trap takes C strings, not pointers to Flint headers.
        for (e.strings.keys(), 0..) |bytes, i| {
            try w.print("@.s{d} = private unnamed_addr constant ", .{i});
            try e.cString(bytes);
            try w.writeByte('\n');
        }
        // rt.h and LLVM LangRef §Data Layout: both targets are little-endian.
        // A zero-extended u32 tag leaves the managed-array flag clear. Only
        // strings have a fourth word, their byte length.
        for (e.literals.keys(), 0..) |bytes, i| {
            try w.print("@.lit{d} = private constant {{ [4 x i64], [{d} x i8] }} {{ [4 x i64] [i64 -1, i64 0, i64 0, i64 {d}], ", .{ i, bytes.len + 1, bytes.len });
            try e.cString(bytes);
            try w.writeAll(" }, align 8\n");
        }
        for (e.tags.keys()) |tag| {
            try w.print("@.box{0d} = private constant [3 x i64] [i64 -1, i64 0, i64 {0d}], align 8\n", .{tag});
        }
    }

    // LLVM LangRef §String Constants: two hex digits encode one byte, even
    // an embedded NUL. Only the final NUL falls outside fl_length (rt.h).
    fn cString(e: *Emitter, bytes: Str) !void {
        try e.w.print("[{d} x i8] c\"", .{bytes.len + 1});
        for (bytes) |byte| try e.w.print("\\{x:0>2}", .{byte});
        try e.w.writeAll("\\00\"");
    }

    fn trap(e: *Emitter, loc: m.Loc, reason: Str) !void {
        try e.w.print("call void @fl_trap(ptr @.s{d}, i64 {d}, i64 {d}, ptr @.s{d})\nunreachable\n", .{
            try e.string(loc.path), loc.line, loc.column, try e.string(reason),
        });
    }

    // The preceding instruction produced %badN. Split the block here so
    // even a dead arithmetic result retains its observable trap.
    fn guard(e: *Emitter, loc: m.Loc, reason: Str) !void {
        const n = e.checks;
        e.checks += 1;
        try e.w.print("br i1 %bad{0d}, label %trap{0d}, label %ok{0d}\ntrap{0d}:\n", .{n});
        try e.trap(loc, reason);
        try e.w.print("ok{d}:\n", .{n});
    }

    // https://llvm.org/docs/LangRef.html#arithmetic-with-overflow-intrinsics
    // nsw would make overflow poison instead of reporting it.
    fn checked(e: *Emitter, inst: m.Inst, op: Str, lhs: ?m.Value, rhs: m.Value) !void {
        const v = inst.out.?;
        if (e.proofs[v].safe) {
            try e.w.print("%v{d} = {s} nsw i64 ", .{ v, op });
            if (lhs) |x| try e.w.print("%v{d}", .{x}) else try e.w.writeAll("0");
            return e.w.print(", %v{d}\n", .{rhs});
        }
        try e.w.print("%pair{d} = call {{i64,i1}} @llvm.s{s}.with.overflow.i64(i64 ", .{ v, op });
        if (lhs) |x| try e.w.print("%v{d}", .{x}) else try e.w.writeAll("0");
        try e.w.print(", i64 %v{d})\n", .{rhs});
        try e.w.print("%bad{d} = extractvalue {{i64,i1}} %pair{d}, 1\n", .{ e.checks, v });
        try e.guard(inst.loc, "integer overflow");
        try e.w.print("%v{0d} = extractvalue {{i64,i1}} %pair{0d}, 0\n", .{v});
    }

    fn binary(e: *Emitter, inst: m.Inst) !void {
        const w = e.w;
        const v = inst.out.?;
        var b = inst.op.binary;
        b.lhs = e.names[b.lhs];
        b.rhs = e.names[b.rhs];
        switch (b.op) {
            .add, .sub, .mul => try e.checked(inst, @tagName(b.op), b.lhs, b.rhs),
            .div, .rem => {
                // LLVM LangRef §udiv/urem: the bit patterns denote the same
                // numbers only on the nonnegative side of the signed range.
                const proof = e.proofs[v];
                if (proof.safe) return w.print("%v{d} = {s}{s} i64 %v{d}, %v{d}\n", .{
                    v, if (proof.unsigned) "u" else "s", @tagName(b.op), b.lhs, b.rhs,
                });
                const rem = b.op == .rem;
                try w.print("%bad{d} = icmp eq i64 %v{d}, 0\n", .{ e.checks, b.rhs });
                try e.guard(inst.loc, if (rem) "remainder by zero" else "division by zero");
                // LangRef §sdiv and §srem both exclude MIN/-1. Modulo
                // either sign of one is zero, so select a safe divisor first.
                try w.print("%minus{d} = icmp eq i64 %v{d}, -1\n", .{ v, b.rhs });
                if (rem) {
                    try w.print("%den{0d} = select i1 %minus{0d}, i64 1, i64 %v{1d}\n", .{ v, b.rhs });
                    try w.print("%v{0d} = srem i64 %v{1d}, %den{0d}\n", .{ v, b.lhs });
                } else {
                    try w.print("%min{d} = icmp eq i64 %v{d}, -9223372036854775808\n", .{ v, b.lhs });
                    try w.print("%bad{0d} = and i1 %min{1d}, %minus{1d}\n", .{ e.checks, v });
                    try e.guard(inst.loc, "integer overflow");
                    try w.print("%v{d} = sdiv i64 %v{d}, %v{d}\n", .{ v, b.lhs, b.rhs });
                }
            },
            else => {
                const prefix: Str = if (b.op == .eq or b.op == .ne) "" else "s";
                try w.print("%cmp{d} = icmp {s}{s} i64 %v{d}, %v{d}\n", .{ v, prefix, @tagName(b.op), b.lhs, b.rhs });
                try w.print("%v{0d} = zext i1 %cmp{0d} to i64\n", .{v});
            },
        }
    }

    fn arguments(e: *Emitter, args: []const m.Value) !void {
        for (args, 0..) |x, i| try e.w.print("{s}i64 %v{d}", .{ if (i == 0) "" else ",", e.names[x] });
    }

    fn instruction(e: *Emitter, f: m.Function, inst: m.Inst, tail: ?Str) !void {
        const w = e.w;
        if (inst.op == .drop) return w.print("call void @fl_drop(i64 %v{d})\n", .{e.names[inst.op.drop]});
        const v = inst.out.?;
        switch (inst.op) {
            .drop => unreachable,
            .constant => |k| try w.print("%v{d} = add i64 0, {d}\n", .{ v, k }),
            .neg => |x| try e.checked(inst, "sub", null, e.names[x]),
            .binary => try e.binary(inst),
            .literal => |s| {
                const id = (try e.literals.getOrPut(e.a, s)).index;
                try w.print("%v{d} = ptrtoint ptr @.lit{d} to i64\n", .{ v, id });
            },
            .tag, .copy => |x| try w.print("%v{d} = call i64 @fl_{s}(i64 %v{d})\n", .{ v, @tagName(inst.op), e.names[x] }),
            .field => |x| try w.print("%v{d} = call i64 @fl_field{s}(i64 %v{d}, i64 {d})\n", .{ v, if (x.borrowed) "_borrow" else "", e.names[x.base], x.index }),
            .make => |box| {
                if (box.args.len == 0) {
                    try e.tags.put(e.a, box.tag, {});
                    return w.print("%v{d} = ptrtoint ptr @.box{d} to i64\n", .{ v, box.tag });
                }
                var mask: u64 = 0;
                for (box.args, 0..) |x, i| {
                    if (m.managed(f.values[x])) mask |= @as(u64, 1) << @intCast(i);
                    try w.print("%field{d}_{d} = getelementptr i64, ptr %fields, i64 {d}\n", .{ v, i, i });
                    try w.print("store i64 %v{d}, ptr %field{d}_{d}\n", .{ e.names[x], v, i });
                }
                try w.print("%v{d} = call i64 @fl_make(i64 {d}, i64 {d}, i64 {d}, ptr %fields)\n", .{ v, box.tag, box.args.len, mask });
            },
            .call => |c| {
                if (@import("task_abi.zig").dispatch(e.p, f, c)) |d| {
                    try e.imports.put(e.a, d.name, d.arity(c.args.len));
                    try w.print("%v{d} = call i64 @{s}(", .{ v, d.name });
                    try e.arguments(c.args);
                    if (d.unlimited) try w.print(", i64 {d}", .{std.math.maxInt(i64)});
                    if (d.apply) |symbol| try w.print(", i64 ptrtoint (ptr @{s} to i64)", .{symbol});
                    for (d.flags[0..d.count]) |flag| try w.print(", i64 {d}", .{flag});
                    return w.writeAll(")\n");
                }
                const name = switch (c.target) {
                    .function => |id| e.p.functions[id].symbol,
                    .foreign => |s| s,
                    .builtin => |id| switch (id) {
                        inline else => |builtin| "fl_" ++ @tagName(builtin),
                    },
                };
                if (c.target != .function) try e.imports.put(e.a, name, c.args.len);
                try w.print("%v{d} = {s}call i64 @{s}{s}(", .{ v, if (tail != null) "musttail " else "", name, tail orelse "" });
                try e.arguments(c.args);
                try w.writeAll(")\n");
            },
        }
    }

    const Incoming = struct { label: Str, args: []const m.Value };

    fn linkage(f: m.Function) Str {
        // lookup.c calls the private task trampoline from a separate object.
        return if (f.public or std.mem.eql(u8, f.symbol, "fl_invoke_map")) "" else "internal ";
    }

    fn function(e: *Emitter, a: Allocator, f: m.Function, id: usize, proofs: []const ranges.Proof, suffix: Str) !void {
        e.proofs = proofs;
        const w = e.w;
        try w.print("define {s}i64 @{s}{s}(", .{ if (suffix.len == 0) linkage(f) else "internal ", f.symbol, suffix });
        try e.arguments(f.blocks[0].params);
        try w.writeAll(") {\nb0:\n");
        // fl_make copies its input before returning (runtime.c).
        var fields: usize = 0;
        for (f.blocks) |b| for (b.insts) |inst| {
            if (inst.op == .make) fields = @max(fields, inst.op.make.args.len);
        };
        if (fields != 0) try w.print("%fields = alloca i64, i64 {d}\n", .{fields});
        // Owned CFGs are acyclic. Record only emitted edges, so a musttail
        // return contributes neither a phi input nor an orphaned join.
        const incoming = try a.alloc(std.ArrayList(Incoming), f.blocks.len);
        @memset(incoming, .empty);
        blocks: for (try @import("ir.zig").order(a, f)) |i| {
            const b = f.blocks[i];
            if (i != 0) {
                const preds = incoming[i].items;
                if (preds.len == 0) continue;
                try w.print("b{d}:\n", .{i});
                for (b.params, 0..) |v, j| {
                    // With one live predecessor the source dominates every
                    // use. Resolve chains here without rewriting Owned IR.
                    if (preds.len == 1) {
                        e.names[v] = e.names[preds[0].args[j]];
                        continue;
                    }
                    try w.print("%v{d} = phi i64 ", .{v});
                    for (preds, 0..) |pred, k| {
                        if (k != 0) try w.writeByte(',');
                        try w.print("[%v{d}, %{s}]", .{ e.names[pred.args[j]], pred.label });
                    }
                    try w.writeByte('\n');
                }
            }
            const start = e.checks;
            for (b.insts) |inst| {
                // LangRef §call: musttail requires matching prototypes and
                // an immediate ret. It guarantees bounded stack even if the
                // optimizer doesn't turn this self-call into a loop.
                const tail = @import("tail.zig").isSelf(f, id, b, inst);
                try e.instruction(f, inst, if (tail) suffix else null);
                if (tail) {
                    try w.print("ret i64 %v{d}\n", .{inst.out.?});
                    continue :blocks;
                }
            }
            // A guard splits the block. Its last success label, not the
            // original block label, is the predecessor seen by LLVM.
            const label = if (e.checks == start) try std.fmt.allocPrint(a, "b{d}", .{i}) else try std.fmt.allocPrint(a, "ok{d}", .{e.checks - 1});
            switch (b.term) {
                .ret => |v| try w.print("ret i64 %v{d}\n", .{e.names[v]}),
                .unreachable_case => try e.trap(b.loc, "unreachable case"),
                .jump => |to| {
                    try incoming[to.block].append(a, .{ .label = label, .args = to.args });
                    try w.print("br label %b{d}\n", .{to.block});
                },
                .branch => |br| {
                    try w.print("%cond{d} = icmp ne i64 %v{d}, 0\n", .{ i, e.names[br.cond] });
                    try incoming[br.yes.block].append(a, .{ .label = label, .args = br.yes.args });
                    // A phi cannot select different values from one label.
                    // Split just the false edge when both arms enter a join.
                    if (br.yes.block == br.no.block) {
                        try w.print("br i1 %cond{0d}, label %b{1d}, label %no{0d}\nno{0d}:\nbr label %b{1d}\n", .{ i, br.no.block });
                        try incoming[br.no.block].append(a, .{ .label = try std.fmt.allocPrint(a, "no{d}", .{i}), .args = br.no.args });
                    } else {
                        try w.print("br i1 %cond{d}, label %b{d}, label %b{d}\n", .{ i, br.yes.block, br.no.block });
                        try incoming[br.no.block].append(a, .{ .label = label, .args = br.no.args });
                    }
                },
            }
        }
        try w.writeAll("}\n");
    }
};

test "only a proved countdown earns unsigned remainder and a signed fallback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const source =
        \\fn count(n: Int, x: Int) -> Int {
        \\  case n { 0 -> x _ -> count(n - 1, x + (n % 97) * 7 / 3) }
        \\}
        \\fn skip(n: Int, x: Int) -> Int { case n { 0 -> x _ -> skip(n - 2, n % 5) } }
        \\fn bounded(n: Int) -> Int { case n < 0 { False -> n / 5 True -> 0 } }
        \\fn plain(n: Int) -> Int { case n { 0 -> n _ -> plain(n - 1) } }
        \\pub fn main() -> Int { count(4, 0) }
    ;
    const mod = try @import("parser.zig").parse(a, &d, "main", "main.fl", source);
    const core = try @import("sema.zig").lower(a, &d, &.{mod});
    var text = std.Io.Writer.Allocating.init(a);
    var e = Emitter{ .a = a, .w = &text.writer, .p = try @import("ir.zig").own(a, core) };
    try e.module(.x86_64_linux_gnu);
    const ir = text.written();
    try std.testing.expectEqual(1, std.mem.count(u8, ir, "urem i64"));
    try std.testing.expectEqual(2, std.mem.count(u8, ir, "srem i64"));
    try std.testing.expectEqual(2, std.mem.count(u8, ir, "udiv i64"));
    try std.testing.expectEqual(2, std.mem.count(u8, ir, "call {i64,i1} @llvm.sadd.with.overflow"));
    try std.testing.expectEqual(2, std.mem.count(u8, ir, "define internal i64 @fl_main_count."));
    try std.testing.expect(std.mem.find(u8, ir, "define internal i64 @fl_main_plain(") != null);
    try std.testing.expect(std.mem.find(u8, ir, "define i64 @fl_main(") != null);
}

test "optimized object preserves match tail calls, embedded bytes and checked arithmetic" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    errdefer std.debug.print("{s}\n", .{d.message});
    const source =
        \\import flint/io
        \\type Pair { Pair(Int, String) Empty }
        \\fn loop(n: Int, x: Int, y: Int) -> Int {
        \\  case n { 0 -> x _ -> loop(n - 1, y, x) }
        \\}
        \\pub fn main() -> Int {
        \\  let n = loop(2000001, 4, 7)
        \\  io.println_int(n)
        \\  io.println_int(-9223372036854775808 % -1)
        \\  io.println_int(-7 % 3)
        \\
    ++ "  case Pair(n, \"a\x00é\") { Pair(_, s) -> io.println(s) Empty -> Nil }\n" ++
        \\  case Empty { Empty -> io.println("again") _ -> Nil }
        \\  case Empty { Empty -> io.println("again") _ -> Nil }
        \\  (-9223372036854775808 / -1)
        \\}
    ;
    const mod = try @import("parser.zig").parse(a, &d, "main", "a\"b.fl", source);
    const core = try @import("sema.zig").lower(a, &d, &.{mod});
    const owned = try @import("ir.zig").own(a, core);
    const object = try emit(a, t.io, &d, owned, .x86_64_linux_gnu);
    const arm = try emit(a, t.io, &d, owned, .aarch64_linux_musl);
    var x86_reader = std.Io.Reader.fixed(object);
    var arm_reader = std.Io.Reader.fixed(arm);
    try t.expectEqual(std.elf.EM.X86_64, (try std.elf.Header.read(&x86_reader)).machine);
    try t.expectEqual(std.elf.EM.AARCH64, (try std.elf.Header.read(&arm_reader)).machine);
    for ([_]Str{ object, arm }) |elf| {
        const empty = std.mem.asBytes(&[3]u64{ std.math.maxInt(u64), 0, 1 });
        try t.expectEqual(1, std.mem.count(u8, elf, empty));
        inline for (.{ 5, 4 }, .{ "again\x00", "a\x00é\x00" }) |word, bytes| {
            const data = comptime std.mem.asBytes(&[4]u64{ std.math.maxInt(u64), 0, 0, word }) ++ bytes;
            try t.expectEqual(1, std.mem.count(u8, elf, data));
        }
        try t.expect(std.mem.find(u8, elf, "fl_literal") == null);
    }
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const host = if (Target.host == .x86_64_linux_gnu) object else try emit(a, t.io, &d, owned, Target.host);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "program.o", .data = host });
    const runtime = try std.Io.Dir.cwd().realPathFileAlloc(t.io, "src/runtime.c", a);
    const link = try std.process.run(a, t.io, .{ .cwd = .{ .dir = tmp.dir }, .argv = &.{ "clang", "-pie", runtime, "program.o", "-o", "program" } });
    if (!link.term.success()) std.debug.print("{s}\n", .{link.stderr});
    try t.expect(link.term.success());
    const run = try std.process.run(a, t.io, .{ .cwd = .{ .dir = tmp.dir }, .argv = &.{"./program"} });
    try t.expectEqualStrings("7\n0\n-1\na\x00é\nagain\nagain\n", run.stdout);
    try t.expectEqualStrings("a\"b.fl:14:25: integer overflow\n", run.stderr);
    try t.expect(run.term == .exited and run.term.exited == 70);
}
