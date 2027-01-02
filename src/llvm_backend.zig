//! DESIGN §§13–14. Lower verified Owned IR to LLVM, leaving target-specific
//! argument placement and PIC relocations to clang. See rt.h for the ABI.
const std = @import("std");
const Target = @import("target.zig").Target;
const m = @import("model.zig");
const countdown = @import("countdown.zig");
const ranges = @import("ranges.zig");
const recursion = @import("recursion.zig");
const unbox = @import("unbox.zig");
const Allocator = std.mem.Allocator;
const Str = m.Str;

const Live = std.AutoArrayHashMapUnmanaged(usize, void);

fn runtimeRoot(symbol: Str) bool {
    return std.mem.eql(u8, symbol, "fl_entry");
}

// DESIGN §13: discard unreachable bodies before LLVM optimization, not just
// at link time (Lattner & Adve, doi:10.1109/CGO.2004.1281665). The insertion
// order doubles as a work queue. Keep the original IDs for calls and proofs.
pub fn reachable(a: Allocator, p: m.Program) !Live {
    var live: Live = .empty;
    for (p.functions, 0..) |f, i| if (runtimeRoot(f.symbol)) try live.put(a, i, {});
    var next: usize = 0;
    while (next < live.count()) : (next += 1) {
        const f = p.functions[live.keys()[next]];
        for (f.blocks) |block| for (block.insts) |inst| {
            if (inst.op != .call) continue;
            const call = inst.op.call;
            if (call.target == .function) {
                try live.put(a, call.target.function, {});
            } else if (@import("task_abi.zig").dispatch(p, f, call)) |dispatch| {
                // The scheduler calls this dispatcher through a code pointer.
                const name = dispatch.apply orelse continue;
                for (p.functions, 0..) |apply, id| {
                    if (!std.mem.eql(u8, apply.symbol, name)) continue;
                    try live.put(a, id, {});
                    break;
                } else unreachable;
            }
        };
    }
    return live;
}

// `clang` names the driver only (CLANG's first word): C flags never reach IR.
pub fn emit(a: Allocator, io: std.Io, d: *m.Diagnostic, p: m.Program, target: Target, live: ?Live, clang: Str) !Str {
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
    var e = Emitter{ .a = a, .w = &out.interface, .p = p, .live = live };
    e.module(target) catch |err| return out.err orelse err;
    try out.flush();
    // The extra tool invocations don't pay for small programs. Keep cross
    // compilation independent of the host linker's target support.
    if (target == Target.host and out.logicalPos() >= 4 * 1024 * 1024) {
        if (partitioned(a, io, path, clang)) |object| return object else |_| {}
    } else if (target == Target.host) {
        if (std.process.run(a, io, .{ .argv = &.{ "flint-llvm", path, "-" } })) |run| {
            if (run.term.success() and std.mem.startsWith(u8, run.stdout, "\x7fELF")) return run.stdout;
        } else |_| {}
    }
    const loc = m.Loc{ .path = "llvm", .line = 1, .column = 1 };
    const run = std.process.run(a, io, .{ .argv = &.{ clang, target.clangArg(), "-x", "ir", "-O2", "-fPIC", "-c", path, "-o", "-" } }) catch |err|
        return d.fail(loc, "cannot run {s}: {s}", .{ clang, @errorName(err) });
    if (!run.term.success()) return d.fail(loc, "clang failed ({any}): {s}", .{ run.term, run.stderr });
    return run.stdout;
}

fn tool(a: Allocator, io: std.Io, argv: []const Str) !void {
    const run = try std.process.run(a, io, .{ .argv = argv });
    if (!run.term.success()) return error.ToolFailed;
}

fn thinLto(a: Allocator, io: std.Io, path: Str, data: Str, prefix: Str) !void {
    tool(a, io, &.{ "flint-thinlto", path, data, prefix }) catch {
        const bin = try std.process.executableDirPathAlloc(io, a);
        const helper = try std.fs.path.join(a, &.{ bin, "flint-thinlto" });
        try tool(a, io, &.{ helper, path, data, prefix });
    };
}

// Johnson, Amini and Li, ThinLTO (CGO 2017), doi:10.1109/CGO.2017.7863733.
// LLD keys each object on its module and any imports (llvm/lib/LTO/LTO.cpp,
// computeLTOCacheKey). Importing a single literal from each other partition
// made every edit invalidate all four. Link data separately, expand required
// helpers before splitting by symbol name and leave optional inlining local.
fn partitioned(a: Allocator, io: std.Io, path: Str, clang: Str) !Str {
    const cwd = std.Io.Dir.cwd();
    const dir = try std.mem.concat(a, u8, &.{ path, ".parts" });
    try cwd.createDir(io, dir, .default_dir);
    defer cwd.deleteTree(io, dir) catch {};
    const prefix = try std.fs.path.join(a, &.{ dir, "part" });
    const data = try std.fs.path.join(a, &.{ dir, "data.bc" });
    const globals = try std.fs.path.join(a, &.{ dir, "data.o" });
    var units: [4]Str = undefined;
    for (&units, 0..) |*unit, i| unit.* = try std.fmt.allocPrint(a, "{s}{d}.o", .{ prefix, i });
    // The optional helper keeps the same passes in memory. On failure the
    // command-line tools rewrite every output in this private directory.
    thinLto(a, io, path, data, prefix) catch {
        const code = try std.fs.path.join(a, &.{ dir, "code.bc" });
        const ready = try std.fs.path.join(a, &.{ dir, "ready.bc" });
        try tool(a, io, &.{ "llvm-extract", "--rglob=.*", path, "-o", data });
        try tool(a, io, &.{ "llvm-extract", "--delete", "--rglob=.*", path, "-o", code });
        try tool(a, io, &.{ "opt", "-passes=always-inline", "-discard-value-names", code, "-o", ready });
        try tool(a, io, &.{ "llvm-split", "-j=4", ready, "-o", prefix });
        for (units, 0..) |unit, i| {
            const input = try std.fmt.allocPrint(a, "{s}{d}", .{ prefix, i });
            try tool(a, io, &.{ "opt", "-passes=strip-dead-prototypes", "-module-summary", "-module-hash", input, "-o", unit });
        }
    };
    try tool(a, io, &.{ clang, "-fPIC", "-c", data, "-o", globals });
    // LLD's --lto-obj-path omits cached objects. Use the relocatable link
    // itself and request PIC explicitly for downstream PIE and shared links.
    const output = try std.fs.path.join(a, &.{ dir, "program.o" });
    const pic = "-Wl,-mllvm=-relocation-model=pic,-mllvm=-import-instr-limit=0";
    const cache = "-Wl,--thinlto-jobs=2,--thinlto-cache-dir=build/.flint-cache,--thinlto-cache-policy=cache_size_bytes=256m";
    try tool(a, io, &.{ clang, "-fuse-ld=lld", "-nostdlib", "-r", pic, cache, units[0], units[1], units[2], units[3], globals, "-o", output });
    return cwd.readFileAlloc(io, output, a, .unlimited);
}

const Emitter = struct {
    a: Allocator,
    w: *std.Io.Writer,
    p: m.Program,
    live: ?Live = null,
    strings: std.StringArrayHashMapUnmanaged(void) = .empty,
    literals: std.StringArrayHashMapUnmanaged(void) = .empty,
    tags: std.AutoArrayHashMapUnmanaged(u32, void) = .empty,
    imports: std.StringArrayHashMapUnmanaged(usize) = .empty,
    checks: usize = 0,
    releases: usize = 0,
    proofs: []const ranges.Proof = &.{},
    names: []m.Value = &.{},
    shared_tests: std.DynamicBitSetUnmanaged = .{},
    raw_lines: std.DynamicBitSetUnmanaged = .{},
    // Results held as a tag, %vN.t, and a field, %vN.f (unbox.zig).
    pairs: std.DynamicBitSetUnmanaged = .{},

    // Reads of one box, then its last use. Load every field while the box
    // is live and let it hand over the managed ones. Reading a slot twice
    // needs two references, so leave that to the separate copies.
    fn handover(f: m.Function, insts: []const m.Inst, loans: std.DynamicBitSetUnmanaged) ?struct { len: usize, slots: u64 } {
        const base = insts[0].op.field.base;
        var slots: u64 = 0;
        for (insts, 0..) |i, n| switch (i.op) {
            .field => |x| {
                if (x.base != base or x.borrowed or loans.isSet(i.out.?)) return null;
                if (!m.managed(f.values[i.out.?])) continue;
                const bit = @as(u64, 1) << @intCast(x.index);
                if (slots & bit != 0) return null;
                slots |= bit;
            },
            .drop => |v| return if (v == base and slots != 0) .{ .len = n, .slots = slots } else null,
            else => return null,
        };
        return null;
    }

    fn string(e: *Emitter, bytes: Str) !usize {
        return (try e.strings.getOrPut(e.a, bytes)).index;
    }

    fn module(e: *Emitter, target: Target) !void {
        const w = e.w;
        try w.print("source_filename = \"flint\"\ntarget triple = \"{s}\"\n", .{target.triple()});
        // Metadata 1 to 4 give tags and payloads separate alias classes
        // (https://llvm.org/docs/LangRef.html#tbaa-metadata). 5 and 6 bound
        // lengths and Bools (#range-metadata). 7 to 9 are estimates, not
        // profiles (https://llvm.org/docs/BranchWeightMetadata.html).
        // LLVM LangRef, parameter attributes: returned describes identity,
        // not purity. fl_copy writes the count.
        try w.writeAll(
            \\declare {i64,i1} @llvm.sadd.with.overflow.i64(i64,i64)
            \\declare {i64,i1} @llvm.ssub.with.overflow.i64(i64,i64)
            \\declare {i64,i1} @llvm.smul.with.overflow.i64(i64,i64)
            \\declare void @llvm.assume(i1)
            \\declare i64 @llvm.abs.i64(i64,i1 immarg)
            \\declare i4 @llvm.bitreverse.i4(i4)
            \\declare void @fl_trap(ptr,i64,i64,ptr) cold noreturn nounwind
            \\declare noundef i64 @fl_make(i64,i64,i64,ptr nocapture readonly) nounwind
            \\declare noundef i64 @fl_concat_many(i64,ptr nocapture readonly) nounwind
            \\declare noundef i64 @fl_make1(i64,i64,i64) nounwind
            \\declare noundef i64 @fl_make2(i64,i64,i64,i64) nounwind
            \\declare noundef i64 @fl_make3(i64,i64,i64,i64,i64) nounwind
            \\declare noundef i64 @fl_make4(i64,i64,i64,i64,i64,i64) nounwind
            \\declare noundef i64 @fl_field(i64,i64) nounwind
            \\declare void @fl_take_fields(i64,i64) nounwind
            \\declare noundef i64 @fl_copy(i64 returned) nounwind
            \\declare void @fl_drop(i64) nounwind
            \\declare noundef i32 @memcmp(ptr nocapture readonly, ptr nocapture readonly, i64) readonly nounwind willreturn
            \\!0 = !{!"Flint"}
            \\!1 = !{!"header", !0, i64 0}
            \\!2 = !{!"payload", !0, i64 0}
            \\!3 = !{!1, !1, i64 0}
            \\!4 = !{!2, !2, i64 0}
            \\!5 = !{i64 0, i64 -9223372036854775808}
            \\!6 = !{i64 0, i64 2}
            \\!7 = !{!"branch_weights", i32 1, i32 2000}
            \\!8 = !{!"branch_weights", i32 16, i32 1}
            \\!9 = !{!"branch_weights", i32 1, i32 16}
            \\!10 = !{}
            \\
        );
        var scratch = std.heap.ArenaAllocator.init(e.a);
        defer scratch.deinit();
        for (e.p.functions, 0..) |f, id| {
            if (e.live) |live| if (!live.contains(id)) continue;
            _ = scratch.reset(.retain_capacity);
            e.names = try scratch.allocator().alloc(m.Value, f.values.len);
            for (e.names, 0..) |*name, i| name.* = @intCast(i);
            const general = try ranges.analyze(scratch.allocator(), f, null);
            if (countdown.counter(e.p, id)) |counter| {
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
                const result: Str = if (f.paired) "{i64,i64}" else "i64";
                try w.print("define {s}{s} @{s}(", .{ e.linkage(f), if (f.paired) result else "noundef i64", f.symbol });
                try e.arguments(params);
                const reduction = countdown.periodic(e.p, id, counter);
                if (reduction) |plan| {
                    // Unsigned <= rejects negative counts too. With zero seed
                    // every prefix is bounded by count * upper, even for a
                    // term that is identically zero.
                    const bound = @divTrunc(std.math.maxInt(i64), @max(plan.upper, 1));
                    try w.print(") {{\n%fits = icmp ule i64 %v{d}, {d}\n%zero = icmp eq i64 %v{d}, 0\n%ok = and i1 %fits, %zero\n", .{ counter, bound, plan.seed });
                } else try w.print(") {{\n%ok = icmp sge i64 %v{d}, 0\n", .{counter});
                try w.writeAll("br i1 %ok, label %fast, label %slow, !prof !8\n");
                inline for (.{ "fast", "slow" }) |path| {
                    try w.print(path ++ ":\n%result." ++ path ++ " = musttail call {s} @{s}." ++ path ++ "(", .{ result, f.symbol });
                    try e.arguments(params);
                    try w.print(")\nret {s} %result." ++ path ++ "\n", .{result});
                }
                try w.writeAll("}\n");
                if (reduction) |plan| {
                    try e.periodic(f, counter, plan);
                } else try e.function(scratch.allocator(), f, id, fast, ".fast");
                try e.function(scratch.allocator(), f, id, general, ".slow");
            } else try e.function(scratch.allocator(), f, id, general, "");
        }
        for (e.imports.keys(), e.imports.values()) |name, arity| {
            // bytes.c: the unsigned comparison also rejects negative indices.
            // Never load even a single byte past the logical end.
            if (std.mem.eql(u8, name, "fl_bytes_get_or.inline")) {
                try w.writeAll(
                    \\define internal noundef i64 @fl_bytes_get_or.inline(i64 %s, i64 %i, i64 %fallback) alwaysinline readonly nounwind willreturn {
                    \\  %p = inttoptr i64 %s to ptr
                    \\  %lp = getelementptr i64, ptr %p, i64 3
                    \\  %len = load i64, ptr %lp, !range !5, !noundef !10, !tbaa !4
                    \\  %data = getelementptr i64, ptr %p, i64 4
                    \\  %ok = icmp ult i64 %i, %len
                    \\  br i1 %ok, label %get, label %exit, !prof !8
                    \\get:
                    \\  %addr = getelementptr i8, ptr %data, i64 %i
                    \\  %b = load i8, ptr %addr, !noundef !10, !tbaa !4
                    \\  %byte = zext i8 %b to i64
                    \\  ret i64 %byte
                    \\exit:
                    \\  ret i64 %fallback
                    \\}
                    \\
                );
                continue;
            }
            // Maranget (2008), §1, and OCaml #6269: discriminate by length
            // before contents. Inlining exposes the common length load and
            // repeated bounds tests to LLVM without reordering guarded arms.
            // rt.h: strings have a three-word header, byte count, then data.
            const prefix = std.mem.eql(u8, name, "fl_prefix_borrow.match");
            if (prefix or std.mem.eql(u8, name, "fl_str_eq_borrow.match")) {
                try w.print(
                    \\define internal noundef i64 @{s}(i64 %a, i64 %b) alwaysinline readonly nounwind willreturn {{
                    \\  %x = inttoptr i64 %a to ptr
                    \\  %y = inttoptr i64 %b to ptr
                    \\  %xp = getelementptr i64, ptr %x, i64 3
                    \\  %yp = getelementptr i64, ptr %y, i64 3
                    \\  %n = load i64, ptr %xp, !range !5, !noundef !10, !tbaa !4
                    \\  %m = load i64, ptr %yp, !range !5, !noundef !10, !tbaa !4
                    \\  %fits = icmp {s} i64 %n, %m
                    \\  br i1 %fits, label %compare, label %miss
                    \\compare:
                    \\  %xs = getelementptr i64, ptr %x, i64 4
                    \\  %ys = getelementptr i64, ptr %y, i64 4
                    \\  %cmp = call i32 @memcmp(ptr %xs, ptr %ys, i64 %m)
                    \\  %same = icmp eq i32 %cmp, 0
                    \\  %r = zext i1 %same to i64
                    \\  ret i64 %r
                    \\miss:
                    \\  ret i64 0
                    \\}}
                    \\
                , .{ name, if (prefix) "uge" else "eq" });
                continue;
            }
            try w.print("declare noundef i64 @{s}(", .{name});
            // bytes.c shares the String representation without examining it.
            // The borrowed readers inspect memory behind integer handles,
            // so neither readnone nor argmemonly would be valid for them.
            if (std.mem.eql(u8, name, "fl_bytes_from_string") or std.mem.eql(u8, name, "fl_bytes_text")) {
                try w.writeAll("i64 returned) readnone nounwind willreturn\n");
                continue;
            }
            for (0..arity) |i| try w.writeAll(if (i == 0) "i64 noundef" else ",i64 noundef");
            const read = std.mem.eql(u8, name, "fl_str_eq_borrow") or std.mem.eql(u8, name, "fl_prefix_borrow") or
                std.mem.eql(u8, name, "fl_structure_hash_borrow") or std.mem.eql(u8, name, "fl_structure_leaf_hash") or std.mem.eql(u8, name, "fl_structure_leaf_equal");
            const fatal = std.mem.eql(u8, name, "fl_panic") or std.mem.eql(u8, name, "fl_assert_fail");
            try w.writeAll(if (read) ") readonly nounwind willreturn\n" else if (fatal) ") cold noreturn nounwind\n" else ")\n");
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
        // Zero-extending the tag keeps the array flag and the object kind
        // byte (rt.h FL_KIND_BOX) zero, so no constant has a release hook.
        for (e.tags.keys()) |tag| {
            try w.print("@.box{0d} = private constant [3 x i64] [i64 -1, i64 0, i64 {0d}], align 8\n", .{tag});
        }
    }

    // Split at modulo discontinuities (Sheldon et al., doi:10.1007/3-540-35767-X_17;
    // see also doi:10.1145/3652561.3652573). Each run visits r down to 0,
    // except the final partial run, which ends at 1. Thus 1 <= take <= left
    // and 0 <= x < modulus. Only the unused last decrement can produce -1.
    fn periodic(e: *Emitter, f: m.Function, counter: m.Value, plan: countdown.Periodic) !void {
        const w = e.w;
        try w.print("define internal noundef i64 @{s}.fast(", .{f.symbol});
        try e.arguments(f.blocks[0].params);
        try w.print(
            \\) {{
            \\start:
            \\%empty = icmp eq i64 %v{0d}, 0
            \\br i1 %empty, label %done, label %outer
            \\outer:
            \\%left = phi i64 [%v{0d}, %start], [%rem, %end]
            \\%subtotal = phi i64 [0, %start], [%next, %end]
            \\%r = urem i64 %left, {1d}
            \\%len = add nuw nsw i64 %r, 1
            \\%final = icmp ult i64 %left, {1d}
            \\%take = select i1 %final, i64 %left, i64 %len
            \\br label %loop
            \\loop:
            \\%count = phi i64 [%take, %outer], [%dec, %loop]
            \\%total = phi i64 [%subtotal, %outer], [%next, %loop]
            \\%x0 = phi i64 [%r, %outer], [%newx, %loop]
            \\%range = icmp ult i64 %x0, {1d}
            \\call void @llvm.assume(i1 %range)
            \\
        , .{ counter, plan.modulus });
        for (plan.steps[0..plan.len], 0..) |step, i| {
            const op: Str = switch (step.op) {
                .add => "add nuw nsw",
                .mul => "mul nuw nsw",
                .div => "udiv",
                else => unreachable,
            };
            try w.print("%x{d} = {s} i64 %x{d}, {d}\n", .{ i + 1, op, i, step.literal });
        }
        try w.print(
            \\%next = add nuw nsw i64 %total, %x{d}
            \\%newx = sub nsw i64 %x0, 1
            \\%dec = sub nuw nsw i64 %count, 1
            \\%last = icmp eq i64 %dec, 0
            \\br i1 %last, label %end, label %loop, !prof !9
            \\end:
            \\%rem = sub nuw nsw i64 %left, %take
            \\%finish = icmp eq i64 %rem, 0
            \\br i1 %finish, label %done, label %outer, !prof !9
            \\done:
            \\%answer = phi i64 [0, %start], [%next, %end]
            \\ret i64 %answer
            \\}}
            \\
        , .{plan.len});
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
        try e.w.print("br i1 %bad{0d}, label %trap{0d}, label %ok{0d}, !prof !7\ntrap{0d}:\n", .{n});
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
                try w.print("%zero{d} = icmp eq i64 %v{d}, 0\n", .{ v, b.rhs });
                // LangRef §sdiv and §srem both exclude MIN/-1. Modulo
                // either sign of one is zero, so select a safe divisor first.
                try w.print("%minus{d} = icmp eq i64 %v{d}, -1\n", .{ v, b.rhs });
                if (rem) {
                    try w.print("%special{0d} = or i1 %zero{0d}, %minus{0d}\n", .{v});
                    try w.print("%den{0d} = select i1 %special{0d}, i64 1, i64 %v{1d}\n", .{ v, b.rhs });
                    try w.print("%v{0d} = srem i64 %v{1d}, %den{0d}\n", .{ v, b.lhs });
                } else {
                    try w.print("%min{d} = icmp eq i64 %v{d}, -9223372036854775808\n", .{ v, b.lhs });
                    try w.print("%bad{0d} = and i1 %min{1d}, %minus{1d}\n", .{ e.checks, v });
                    try e.guard(inst.loc, "integer overflow");
                    try w.print("%den{0d} = select i1 %zero{0d}, i64 1, i64 %v{1d}\n", .{ v, b.rhs });
                    try w.print("%quot{0d} = sdiv i64 %v{1d}, %den{0d}\n", .{ v, b.lhs });
                    try w.print("%v{0d} = select i1 %zero{0d}, i64 0, i64 %quot{0d}\n", .{v});
                }
            },
            else => {
                const prefix: Str = if (b.op == .eq or b.op == .ne) "" else "s";
                try w.print("%cmp{d} = icmp {s}{s} i64 %v{d}, %v{d}\n", .{ v, prefix, @tagName(b.op), b.lhs, b.rhs });
                try w.print("%v{0d} = zext i1 %cmp{0d} to i64\n", .{v});
            },
        }
    }

    fn uses(f: m.Function, x: m.Value) usize {
        var n: usize = 0;
        for (f.blocks) |b| {
            var two: [2]m.Value = undefined;
            for (b.insts) |i| n += std.mem.count(m.Value, @import("joins.zig").Pass.operands(i, &two), &.{x});
            n += @intFromBool((b.term == .ret and b.term.ret == x) or (b.term == .branch and b.term.branch.cond == x));
            for (@import("ir.zig").edges(b.term)) |maybe| if (maybe) |edge| {
                n += std.mem.count(m.Value, edge.args, &.{x});
            };
        }
        return n;
    }

    // n >= m / d is the usual test for room before n * d, for example when
    // parsing digits (SEI CERT C, INT32-C). For d > 0, truncation rounds up
    // when m <= 0 and down when m >= 0, so the test is n * d >= m, or
    // n * d <= m for <= (Warren, Hacker's Delight, 2nd ed., chapter 9). Take
    // the product, which the program often needs next. LLVM's InstCombine
    // knows only the unsigned form whose dividend is ~0. When the product
    // overflows, the sign of n decides.
    fn quotientTest(e: *Emitter, f: m.Function, div: m.Inst, cmp: m.Inst) !bool {
        if (div.op != .binary or div.op.binary.op != .div or e.proofs[div.out.?].unsigned or cmp.op != .binary) return false;
        const c = cmp.op.binary;
        if (c.rhs != div.out.? or uses(f, c.rhs) != 1) return false;
        const Form = struct { side: Str, sign: Str };
        const form: Form = switch (c.op) {
            .ge => .{ .side = "sle", .sign = "sgt" },
            .lt => .{ .side = "sle", .sign = "slt" },
            .le => .{ .side = "sge", .sign = "slt" },
            .gt => .{ .side = "sge", .sign = "sgt" },
            else => return false,
        };
        const w = e.w;
        const v = cmp.out.?;
        const n = e.names[c.lhs];
        const dividend = e.names[div.op.binary.lhs];
        const d = e.names[div.op.binary.rhs];
        try w.print("%mul{0d} = call {{i64,i1}} @llvm.smul.with.overflow.i64(i64 %v{1d}, i64 %v{2d})\n%up{0d} = icmp sgt i64 %v{2d}, 0\n", .{ v, n, d });
        try w.print("%near{0d} = icmp {1s} i64 %v{2d}, 0\n%exact{0d} = and i1 %up{0d}, %near{0d}\n", .{ v, form.side, dividend });
        try w.print("br i1 %exact{0d}, label %quick{0d}, label %divide{0d}\nquick{0d}:\n", .{v});
        try w.print("%product{0d} = extractvalue {{i64,i1}} %mul{0d}, 0\n%over{0d} = extractvalue {{i64,i1}} %mul{0d}, 1\n", .{v});
        try w.print("%fits{0d} = icmp s{1s} i64 %product{0d}, %v{2d}\n%far{0d} = icmp {3s} i64 %v{4d}, 0\n", .{ v, @tagName(c.op), dividend, form.sign, n });
        try w.print("%cmpq{0d} = select i1 %over{0d}, i1 %far{0d}, i1 %fits{0d}\nbr label %join{0d}\ndivide{0d}:\n", .{v});
        try e.binary(div);
        try w.print("%cmpd{0d} = icmp s{1s} i64 %v{2d}, %v{3d}\nbr label %last{0d}\nlast{0d}:\nbr label %join{0d}\njoin{0d}:\n", .{ v, @tagName(c.op), n, div.out.? });
        // body expects the last success label to end the block.
        try w.print("%cmp{0d} = phi i1 [%cmpq{0d}, %quick{0d}],[%cmpd{0d}, %last{0d}]\n%v{0d} = zext i1 %cmp{0d} to i64\nbr label %ok{1d}\nok{1d}:\n", .{ v, e.checks });
        e.checks += 1;
        return true;
    }

    fn arguments(e: *Emitter, args: []const m.Value) !void {
        for (args, 0..) |x, i| try e.w.print("{s}i64 noundef %v{d}", .{ if (i == 0) "" else ",", e.names[x] });
    }

    fn storeFields(e: *Emitter, v: m.Value, args: []const m.Value) !void {
        for (args, 0..) |x, i| {
            try e.w.print("%field{d}_{d} = getelementptr i64, ptr %fields, i64 {d}\n", .{ v, i, i });
            try e.w.print("store i64 %v{d}, ptr %field{d}_{d}\n", .{ e.names[x], v, i });
        }
    }

    // Keep the one-word ABI at both ends, including for Float. This is an
    // exact list of runtime imports, never a match on a user's function.
    const Direct = enum {
        fl_float_add,
        fl_float_sub,
        fl_float_mul,
        fl_float_div,
        fl_float_neg,
        fl_float_eq,
        fl_float_ne,
        fl_float_lt,
        fl_float_le,
        fl_float_gt,
        fl_float_ge,
        fl_int_to_float,
        fl_float_from_int,
        fl_float_truncate,
        fl_int_bitwise_and,
        fl_int_bitwise_or,
        fl_int_bitwise_exclusive_or,
        fl_int_bitwise_not,
        fl_int_bitwise_shift_left,
        fl_int_bitwise_shift_right,
        fl_string_byte_length,
        fl_bytes_length,
        fl_array_length,
        fl_length,
        fl_array_length_borrow,
        fl_array_get_tag_borrow,
        fl_array_get_scalar_borrow,
        fl_array_get_item_view,
        fl_structure_tag,
        fl_structure_field,
        fl_structure_mix,
        fl_inspect_tag,
        fl_inspect_field,
    };

    fn direct(e: *Emitter, op: Direct, v: m.Value, args: []const m.Value) !void {
        const w = e.w;
        const a = e.names[args[0]];
        const b = if (args.len == 2) e.names[args[1]] else undefined;
        switch (op) {
            .fl_string_byte_length, .fl_bytes_length, .fl_array_length, .fl_length, .fl_array_length_borrow => {
                try w.print("%box{0d} = inttoptr i64 %v{1d} to ptr\n%lp{0d} = getelementptr i64, ptr %box{0d}, i64 3\n", .{ v, a });
                try w.print("%v{0d} = load i64, ptr %lp{0d}, align 8, !range !5, !noundef !10, !tbaa !4\n", .{v});
                if (op == .fl_length or op == .fl_array_length_borrow) return;
                return w.print("call void @fl_drop(i64 %v{d})\n", .{a});
            },
            // rt.h: an array's length follows its header, then the elements.
            .fl_array_get_tag_borrow => return w.print(
                \\%box{0d} = inttoptr i64 %v{1d} to ptr
                \\%lp{0d} = getelementptr i64, ptr %box{0d}, i64 3
                \\%len{0d} = load i64, ptr %lp{0d}, align 8, !range !5, !noundef !10, !tbaa !4
                \\%out{0d} = icmp uge i64 %v{2d}, %len{0d}
                \\%v{0d} = zext i1 %out{0d} to i64
                \\
            , .{ v, a, b }),
            .fl_array_get_scalar_borrow, .fl_array_get_item_view, .fl_structure_field, .fl_inspect_field => {
                const first: usize = if (op == .fl_structure_field or op == .fl_inspect_field) 3 else 4;
                return w.print(
                    \\%box{0d} = inttoptr i64 %v{1d} to ptr
                    \\%data{0d} = getelementptr i64, ptr %box{0d}, i64 {3d}
                    \\%ep{0d} = getelementptr i64, ptr %data{0d}, i64 %v{2d}
                    \\%v{0d} = load i64, ptr %ep{0d}, align 8, !noundef !10
                    \\
                , .{ v, a, b, first });
            },
            .fl_structure_tag, .fl_inspect_tag => return w.print(
                \\%box{0d} = inttoptr i64 %v{1d} to ptr
                \\%slot{0d} = getelementptr i64, ptr %box{0d}, i64 2
                \\%tag{0d} = load i32, ptr %slot{0d}, align 4, !noundef !10
                \\%v{0d} = zext i32 %tag{0d} to i64
                \\
            , .{ v, a }),
            .fl_structure_mix => return w.print("%part{0d} = xor i64 %v{1d}, %v{2d}\n%v{0d} = mul i64 %part{0d}, 1099511628211\n", .{ v, a, b }),
            .fl_int_bitwise_not => return w.print("%v{d} = xor i64 %v{d}, -1\n", .{ v, a }),
            .fl_int_bitwise_and, .fl_int_bitwise_or, .fl_int_bitwise_exclusive_or => {
                const instruction_name: Str = if (op == .fl_int_bitwise_and) "and" else if (op == .fl_int_bitwise_or) "or" else "xor";
                return w.print("%v{d} = {s} i64 %v{d}, %v{d}\n", .{ v, instruction_name, a, b });
            },
            .fl_int_bitwise_shift_left, .fl_int_bitwise_shift_right => {
                // abs(MIN, false) is 2^63 unsigned. Both shifts must use a
                // valid count, even when the requested magnitude is >= 64:
                // https://llvm.org/docs/LangRef.html#shl-instruction makes the
                // result poison otherwise, and a select can't undo that.
                return w.print(
                    \\%mag{0d} = call i64 @llvm.abs.i64(i64 %v{2d}, i1 false)
                    \\%wide{0d} = icmp uge i64 %mag{0d}, 64
                    \\%count{0d} = select i1 %wide{0d}, i64 63, i64 %mag{0d}
                    \\%shl{0d} = shl i64 %v{1d}, %count{0d}
                    \\%left{0d} = select i1 %wide{0d}, i64 0, i64 %shl{0d}
                    \\%right{0d} = ashr i64 %v{1d}, %count{0d}
                    \\%goLeft{0d} = icmp {3s} i64 %v{2d}, 0
                    \\%v{0d} = select i1 %goLeft{0d}, i64 %left{0d}, i64 %right{0d}
                    \\
                , .{ v, a, b, if (op == .fl_int_bitwise_shift_left) "sge" else "slt" });
            },
            .fl_int_to_float, .fl_float_from_int => try w.print("%fp{d} = sitofp i64 %v{d} to double\n", .{ v, a }),
            else => {
                try w.print("%fa{d} = bitcast i64 %v{d} to double\n", .{ v, a });
                if (args.len == 2) try w.print("%fb{d} = bitcast i64 %v{d} to double\n", .{ v, b });
                switch (op) {
                    .fl_float_truncate => {
                        // Ordered bounds reject NaN and values that don't fit
                        // before fptosi can produce poison:
                        // https://llvm.org/docs/LangRef.html#fptosi-to-instruction
                        try w.print("%lo{0d} = fcmp oge double %fa{0d}, 0xC3E0000000000000\n%hi{0d} = fcmp olt double %fa{0d}, 0x43E0000000000000\n%fits{0d} = and i1 %lo{0d}, %hi{0d}\n%bad{1d} = xor i1 %fits{0d}, true\n", .{ v, e.checks });
                        try e.guard(.{ .path = "float.truncate", .line = 0, .column = 0 }, "integer overflow");
                        return w.print("%v{0d} = fptosi double %fa{0d} to i64\n", .{v});
                    },
                    .fl_float_neg => try w.print("%fp{0d} = fneg double %fa{0d}\n", .{v}),
                    .fl_float_div => try w.print(
                        \\%zero{0d} = fcmp oeq double %fb{0d}, 0.0
                        \\%quot{0d} = fdiv double %fa{0d}, %fb{0d}
                        \\%fp{0d} = select i1 %zero{0d}, double 0.0, double %quot{0d}
                        \\
                    , .{v}),
                    .fl_float_add, .fl_float_sub, .fl_float_mul => try w.print("%fp{0d} = f{1s} double %fa{0d}, %fb{0d}\n", .{ v, @tagName(op)["fl_float_".len..] }),
                    else => {
                        const predicate = if (op == .fl_float_ne) "u" else "o";
                        return w.print("%cmp{0d} = fcmp {1s}{2s} double %fa{0d}, %fb{0d}\n%v{0d} = zext i1 %cmp{0d} to i64\n", .{ v, predicate, @tagName(op)["fl_float_".len..] });
                    },
                }
            },
        }
        try w.print("%v{0d} = bitcast double %fp{0d} to i64\n", .{v});
    }

    fn instruction(e: *Emitter, f: m.Function, inst: m.Inst, tail: bool, call_suffix: Str) !void {
        const w = e.w;
        if (inst.op == .drop) {
            const x = e.names[inst.op.drop];
            if (e.pairs.isSet(x)) return e.dropPair(x, unbox.halves(e.p, f.values[x]).?);
            return w.print("call void @fl_drop(i64 %v{d})\n", .{x});
        }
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
            .copy => |x| try w.print("%v{d} = call i64 @fl_copy(i64 %v{d})\n", .{ v, e.names[x] }),
            // rt.h: read only the low u32 at byte 16, not the array flag
            // or header padding. Keep projections behind their tag guards.
            // No load from a box can be !invariant.load. LLVM 21's
            // InstCombine sinks such a load past calls (tryToSinkInstruction
            // in InstructionCombining.cpp), even one that frees the box.
            .tag => |x| {
                if (e.pairs.isSet(e.names[x])) return w.print("%v{d} = add i64 %v{d}.t, 0\n", .{ v, e.names[x] });
                if (e.raw_lines.isSet(e.names[x])) return w.print("%v{d} = and i64 %raw{d}, 1\n", .{ v, e.names[x] });
                try w.print("%box{d} = inttoptr i64 %v{d} to ptr\n", .{ v, e.names[x] });
                try w.print("%slot{0d} = getelementptr i64, ptr %box{0d}, i64 2\n%tag{0d} = load i32, ptr %slot{0d}, align 4, !tbaa !3, !noundef !10", .{v});
                const variants = e.p.types[f.values[x]].variants.len;
                if (variants != 0) try w.print(", !range !{{i32 0, i32 {d}}}", .{variants});
                try w.print("\n%v{0d} = zext i32 %tag{0d} to i64\n", .{v});
            },
            .field => |x| {
                if (e.pairs.isSet(e.names[x.base])) {
                    if (x.borrowed or !m.managed(f.values[v])) return w.print("%v{d} = add i64 %v{d}.f, 0\n", .{ v, e.names[x.base] });
                    return w.print("%v{d} = call i64 @fl_copy(i64 %v{d}.f)\n", .{ v, e.names[x.base] });
                }
                if (e.raw_lines.isSet(e.names[x.base])) {
                    if (x.borrowed) return w.print("%v{d} = add i64 %v{d}, 0\n", .{ v, e.names[x.base] });
                    return w.print("%v{d} = call i64 @fl_copy(i64 %v{d})\n", .{ v, e.names[x.base] });
                }
                if (!x.borrowed and m.managed(f.values[v])) return w.print("%v{d} = call i64 @fl_field(i64 %v{d}, i64 {d})\n", .{ v, e.names[x.base], x.index });
                try w.print("%box{d} = inttoptr i64 %v{d} to ptr\n", .{ v, e.names[x.base] });
                // fl_list_restore and fl_list_push can rewrite unique fields.
                try w.print("%slot{0d} = getelementptr i64, ptr %box{0d}, i64 {1d}\n%v{0d} = load i64, ptr %slot{0d}, align 8, !noundef !10, !tbaa !4{2s}\n", .{ v, 3 + x.index, if (f.values[v] == m.boolean) ", !range !6" else "" });
            },
            .make => |box| {
                if (e.pairs.isSet(v)) return w.print("%v{0d}.t = add i64 0, {1d}\n%v{0d}.f = add i64 %v{2d}, 0\n", .{ v, box.tag, e.names[box.args[0]] });
                if (box.args.len == 0) {
                    try e.tags.put(e.a, box.tag, {});
                    return w.print("%v{d} = ptrtoint ptr @.box{d} to i64\n", .{ v, box.tag });
                }
                var mask: u64 = 0;
                for (box.args, 0..) |x, i| {
                    if (m.managed(f.values[x])) mask |= @as(u64, 1) << @intCast(i);
                }
                if (box.args.len <= 4) {
                    try w.print("%v{d} = call i64 @fl_make{d}(i64 {d}, i64 {d}, ", .{ v, box.args.len, box.tag, mask });
                    try e.arguments(box.args);
                    return w.writeAll(")\n");
                }
                try e.storeFields(v, box.args);
                try w.print("%v{d} = call i64 @fl_make(i64 {d}, i64 {d}, i64 {d}, ptr %fields)\n", .{ v, box.tag, box.args.len, mask });
            },
            .call => |c| {
                // Worker/wrapper (doi:10.1017/S0956796803004751). Keep the
                // tagged word private: every ordinary use, including an
                // ignored arm's drop, sees only the owned String pointer.
                if (e.raw_lines.isSet(v)) {
                    try e.imports.put(e.a, "fl_read_line_raw", 0);
                    return w.print("%raw{0d} = call i64 @fl_read_line_raw()\n%v{0d} = and i64 %raw{0d}, -2\n", .{v});
                }
                if (c.target == .foreign and std.mem.eql(u8, c.target.foreign, unbox.open)) return w.print(
                    \\%box{0d} = inttoptr i64 %v{1d} to ptr
                    \\%slot{0d} = getelementptr i64, ptr %box{0d}, i64 2
                    \\%tag{0d} = load i32, ptr %slot{0d}, align 4, !tbaa !3, !noundef !10
                    \\%v{0d}.t = zext i32 %tag{0d} to i64
                    \\%fp{0d} = getelementptr i64, ptr %box{0d}, i64 3
                    \\%v{0d}.f = load i64, ptr %fp{0d}, align 8, !noundef !10, !tbaa !4
                    \\call void @fl_take_fields(i64 %v{1d}, i64 1)
                    \\
                , .{ v, e.names[c.args[0]] });
                if (c.target == .foreign and std.mem.eql(u8, c.target.foreign, unbox.close)) {
                    const x = e.names[c.args[0]];
                    const types = unbox.halves(e.p, f.values[v]).?;
                    const first = @intFromBool(m.managed(types[0]));
                    const second = @intFromBool(m.managed(types[1]));
                    return w.print("%first{0d} = icmp eq i64 %v{1d}.t, 0\n%mask{0d} = select i1 %first{0d}, i64 {2d}, i64 {3d}\n%v{0d} = call i64 @fl_make1(i64 %v{1d}.t, i64 %mask{0d}, i64 %v{1d}.f)\n", .{ v, x, first, second });
                }
                if (m.concatMany(inst)) {
                    try e.storeFields(v, c.args);
                    return w.print("%v{d} = call i64 @fl_concat_many(i64 {d}, ptr %fields)\n", .{ v, c.args.len });
                }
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
                    .foreign => |s| blk: {
                        if (std.meta.stringToEnum(Direct, s)) |op| return e.direct(op, v, c.args);
                        // ThinLTO can promote internal symbols. Keep the inline
                        // worker distinct from its runtime counterpart.
                        if (std.mem.eql(u8, s, "fl_bytes_get_or_borrow")) break :blk "fl_bytes_get_or.inline";
                        if (!e.shared_tests.isSet(v)) break :blk s;
                        break :blk if (std.mem.eql(u8, s, "fl_prefix_borrow")) "fl_prefix_borrow.match" else "fl_str_eq_borrow.match";
                    },
                    .builtin => |id| switch (id) {
                        inline else => |builtin| "fl_" ++ @tagName(builtin),
                    },
                };
                if (c.target != .function) try e.imports.put(e.a, name, c.args.len);
                const pair = e.pairs.isSet(v);
                try w.print("%{s}{d} = {s}call {s} @{s}{s}(", .{ if (pair) "pair" else "v", v, if (tail) "musttail " else "", if (pair) "{i64,i64}" else "i64", name, call_suffix });
                try e.arguments(c.args);
                if (pair) {
                    try w.writeAll(")\n");
                    if (!tail) try w.print("%v{0d}.t = extractvalue {{i64,i64}} %pair{0d}, 0\n%v{0d}.f = extractvalue {{i64,i64}} %pair{0d}, 1\n", .{v});
                    return;
                }
                const boolean = f.values[v] == m.boolean or (c.target == .foreign and
                    (std.mem.eql(u8, name, "fl_array_get_tag_borrow") or std.mem.eql(u8, name, "fl_array_get_tag")));
                try w.writeAll(if (boolean) "), !range !6\n" else ")\n");
            },
        }
    }

    // unbox.zig redirects a call only when its result never needs the box. In
    // a paired function, so do the values that reach its returns.
    fn halved(e: *Emitter, a: Allocator, f: m.Function, ids: []const usize) !std.DynamicBitSetUnmanaged {
        var pairs = try std.DynamicBitSetUnmanaged.initEmpty(a, f.values.len);
        for (f.blocks) |b| {
            for (b.insts) |i| if (i.op == .call) switch (i.op.call.target) {
                .function => |id| if (e.p.functions[id].paired) pairs.set(i.out.?),
                .foreign => |s| if (std.mem.eql(u8, s, unbox.open)) pairs.set(i.out.?),
                .builtin => {},
            };
            if (f.paired and b.term == .ret) pairs.set(b.term.ret);
        }
        if (f.paired) {
            var left = ids.len;
            while (left > 0) {
                left -= 1;
                for (@import("ir.zig").edges(f.blocks[ids[left]].term)) |maybe| if (maybe) |x| for (x.args, f.blocks[x.block].params) |arg, param| {
                    if (pairs.isSet(param)) pairs.set(arg);
                };
            }
        }
        return pairs;
    }

    // Only one constructor's field may hold a reference. Releasing a constant
    // does nothing, and LLVM knows the tag below its test.
    fn dropPair(e: *Emitter, x: m.Value, types: [2]m.Ty) !void {
        const first = m.managed(types[0]);
        const second = m.managed(types[1]);
        if (!first and !second) return;
        if (first and second) return e.w.print("call void @fl_drop(i64 %v{d}.f)\n", .{x});
        try e.tags.put(e.a, 0, {});
        const n = e.releases;
        e.releases += 1;
        try e.w.print("%held{0d} = icmp eq i64 %v{1d}.t, {2d}\n%owner{0d} = select i1 %held{0d}, i64 %v{1d}.f, i64 ptrtoint (ptr @.box0 to i64)\ncall void @fl_drop(i64 %owner{0d})\n", .{ n, x, @intFromBool(second) });
    }

    const Incoming = struct { label: Str, args: []const m.Value };

    fn linkage(e: *Emitter, f: m.Function) Str {
        return if (runtimeRoot(f.symbol) or (e.live == null and f.public)) "" else "internal ";
    }

    // Only expand a borrowed test when the miss edge leads to another
    // test of the same width. The final arm may drop its owner before
    // branching. Keep all ownership instructions in their original blocks.
    const StringBranch = struct { text: Str, subject: m.Value, prefix: bool };
    fn stringBranch(b: m.Block) ?StringBranch {
        if (b.term != .branch) return null;
        var end = b.insts.len;
        while (end > 0 and b.insts[end - 1].op == .drop) end -= 1;
        if (end < 2) return null;
        const literal = b.insts[end - 2];
        const test_inst = b.insts[end - 1];
        if (literal.op != .literal or test_inst.op != .call or test_inst.out != b.term.branch.cond) return null;
        const call = test_inst.op.call;
        if (call.target != .foreign or call.args.len != 2 or call.args[1] != literal.out) return null;
        const prefix = std.mem.eql(u8, call.target.foreign, "fl_prefix_borrow");
        if (!prefix and !std.mem.eql(u8, call.target.foreign, "fl_str_eq_borrow")) return null;
        return .{ .text = literal.op.literal, .subject = call.args[0], .prefix = prefix };
    }

    fn function(e: *Emitter, a: Allocator, f: m.Function, id: usize, proofs: []const ranges.Proof, suffix: Str) !void {
        if (suffix.len == 0 and recursion.eligible(f, id)) {
            for (recursion.levels) |level| try e.body(a, f, id, proofs, level.suffix, level.next);
        } else try e.body(a, f, id, proofs, suffix, null);
    }

    fn body(e: *Emitter, a: Allocator, f: m.Function, id: usize, proofs: []const ranges.Proof, suffix: Str, next_level: ?Str) !void {
        e.proofs = proofs;
        const ids = try @import("ir.zig").order(a, f);
        const observations = try @import("ir.zig").observations(a, e.p.functions, f, ids);
        var borrowed = observations.loans;
        e.raw_lines = observations.apart;
        e.pairs = try e.halved(a, f, ids);
        const w = e.w;
        try w.print("define {s}{s} @{s}{s}(", .{ if (suffix.len == 0) e.linkage(f) else "internal ", if (f.paired) "{i64,i64}" else "noundef i64", f.symbol, suffix });
        try e.arguments(f.blocks[0].params);
        var tags: usize = 0;
        var fields: usize = 0;
        e.shared_tests = try .initEmpty(a, f.values.len);
        for (f.blocks) |b| {
            const first = stringBranch(b) orelse continue;
            const miss = b.term.branch.no;
            const next = f.blocks[miss.block];
            const second = stringBranch(next) orelse continue;
            if (first.prefix != second.prefix or first.text.len != second.text.len or std.mem.eql(u8, first.text, second.text)) continue;
            for (next.params, miss.args) |param, arg| {
                if (param == second.subject and arg == first.subject) {
                    e.shared_tests.set(b.term.branch.cond);
                    e.shared_tests.set(next.term.branch.cond);
                }
            }
        }
        for (f.blocks) |b| for (b.insts) |inst| {
            if (inst.op == .tag) tags += 1;
            if (inst.op == .make and inst.op.make.args.len > 4) fields = @max(fields, inst.op.make.args.len);
            if (m.concatMany(inst)) fields = @max(fields, inst.op.call.args.len);
        };
        // Avoid duplicating match trees and their ownership operations in
        // callers. Leave scalar branches and simple projections to LLVM.
        if (next_level != null and suffix.len != 0) {
            try w.writeAll(") alwaysinline {\nb0:\n");
        } else try w.writeAll(if (tags > 1) ") noinline {\nb0:\n" else ") {\nb0:\n");
        // Box and string constructors consume the entries before returning.
        if (fields != 0) try w.print("%fields = alloca i64, i64 {d}\n", .{fields});
        // Owned CFGs are acyclic. Record only emitted edges, so a musttail
        // return contributes neither a phi input nor an orphaned join.
        const incoming = try a.alloc(std.ArrayList(Incoming), f.blocks.len);
        @memset(incoming, .empty);
        blocks: for (ids) |i| {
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
                    const parts: []const Str = if (e.pairs.isSet(v)) &.{ ".t", ".f" } else &.{""};
                    for (parts) |part| {
                        try w.print("%v{d}{s} = phi i64 ", .{ v, part });
                        for (preds, 0..) |pred, k| {
                            if (k != 0) try w.writeByte(',');
                            try w.print("[%v{d}{s}, %{s}]", .{ e.names[pred.args[j]], part, pred.label });
                        }
                        try w.writeByte('\n');
                    }
                }
            }
            const start = e.checks;
            var pos: usize = 0;
            while (pos < b.insts.len) : (pos += 1) {
                var inst = b.insts[pos];
                if (inst.op == .drop and borrowed.isSet(inst.op.drop)) continue;
                if (inst.op == .field) {
                    if (inst.op.field.borrowed) borrowed.set(inst.out.?);
                    inst.op.field.borrowed = borrowed.isSet(inst.out.?);
                }
                if (inst.op == .field and !borrowed.isSet(inst.op.field.base)) {
                    const base = inst.op.field.base;
                    if (handover(f, b.insts[pos..], borrowed)) |run| {
                        pos += run.len;
                        if (e.pairs.isSet(e.names[base])) {
                            try w.print("%v{d} = add i64 %v{d}.f, 0\n", .{ inst.out.?, e.names[base] });
                            continue;
                        }
                        if (e.raw_lines.isSet(e.names[base])) {
                            // The tagged word is its own single field.
                            try w.print("%v{d} = add i64 %v{d}, 0\n", .{ inst.out.?, e.names[base] });
                            continue;
                        }
                        for (b.insts[pos - run.len ..][0..run.len]) |original| {
                            var read = original;
                            read.op.field.borrowed = true;
                            try e.instruction(f, read, false, "");
                        }
                        try w.print("call void @fl_take_fields(i64 %v{d}, i64 {d})\n", .{ e.names[base], run.slots });
                        continue;
                    }
                }
                // LangRef §call: musttail requires matching prototypes and
                // an immediate ret. It guarantees bounded stack even if the
                // optimizer doesn't turn this self-call into a loop.
                const tail = @import("tail.zig").isSelf(f, id, b, inst);
                if (pos + 1 < b.insts.len and try e.quotientTest(f, inst, b.insts[pos + 1])) {
                    pos += 1;
                    continue;
                }
                // In a cloned tree every call is a non-tail self call.
                try e.instruction(f, inst, tail, if (tail) suffix else next_level orelse "");
                if (tail) {
                    if (f.paired) try w.print("ret {{i64,i64}} %pair{d}\n", .{inst.out.?}) else try w.print("ret i64 %v{d}\n", .{inst.out.?});
                    continue :blocks;
                }
            }
            // A guard splits the block. Its last success label, not the
            // original block label, is the predecessor seen by LLVM.
            const label = if (e.checks == start) try std.fmt.allocPrint(a, "b{d}", .{i}) else try std.fmt.allocPrint(a, "ok{d}", .{e.checks - 1});
            switch (b.term) {
                .ret => |v| if (f.paired) {
                    try w.print("%half{0d} = insertvalue {{i64,i64}} undef, i64 %v{1d}.t, 0\n%whole{0d} = insertvalue {{i64,i64}} %half{0d}, i64 %v{1d}.f, 1\nret {{i64,i64}} %whole{0d}\n", .{ i, e.names[v] });
                } else try w.print("ret i64 %v{d}\n", .{e.names[v]}),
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

test "only a copied apply borrows the environment; the final call takes its capture" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    errdefer std.debug.print("{s}\n", .{d.message});
    // Return the box across a call boundary so scalar replacement cannot
    // remove the nested borrow this test exercises.
    const source =
        \\import flint/int
        \\type Pair { Pair(String, Int) }
        \\type Box { Box(Pair) }
        \\fn wrap(p: Pair) -> Box { Box(p) }
        \\fn twice(f: fn(Int) -> Pair) -> Int {
        \\  let first = wrap(f(1))
        \\  let last = f(2)
        \\  case first { Box(Pair(s, n)) -> case last { Pair(t, k) -> case s == t { True -> n + k False -> 0 } } }
        \\}
        \\fn run(s: String) -> Int { twice(fn(n) { Pair(s, n) }) }
        \\pub fn main() -> Nil { assert run(int.to_string(42)) == 3 }
    ;
    const mod = try @import("parser.zig").parse(a, &d, "main", "main.fl", source);
    const numbers = try @import("parser.zig").parse(a, &d, "flint/int", "<flint/int>", "@no_suspend pub fn to_string(value: Int) -> String { case value { 42 -> \"42\" _ -> \"\" } }");
    const modules = try @import("specialize.zig").lower(a, &d, &.{ mod, numbers });
    const core = try @import("sema.zig").lower(a, &d, modules);
    var text = std.Io.Writer.Allocating.init(a);
    var e = Emitter{ .a = a, .w = &text.writer, .p = try @import("ir.zig").own(a, try @import("borrow.zig").run(a, core)) };
    try e.module(.x86_64_linux_gnu);
    const ir = text.written();
    // The lent environment keeps its string, so the new Pair needs a copy.
    try std.testing.expectEqual(1, std.mem.count(u8, ir, "call i64 @fl_copy("));
    const start = std.mem.find(u8, ir, "@fl_main_twice(i64 noundef %v0) ").?;
    const body = ir[start..][0..std.mem.find(u8, ir[start..], "\n}\n").?];
    try std.testing.expectEqual(1, std.mem.count(u8, body, "_.borrow("));
    // One call lends the environment and the next gives it away.
    try std.testing.expect(std.mem.findLast(u8, body, "_(i64 noundef %v0").? > std.mem.find(u8, body, "_.borrow(").?);
    try std.testing.expectEqual(1, std.mem.count(u8, body, "call void @fl_take_fields("));
    // One borrowed Pair and its two scalar projections across both calls.
    try std.testing.expectEqual(1, std.mem.count(u8, body, "call i64 @fl_field("));
    try std.testing.expect(std.mem.find(u8, body, "load i32, ptr %slot") != null);
    const run = try runObject(a, try emit(a, std.testing.io, &d, e.p, Target.host, try reachable(a, e.p), "clang"));
    try std.testing.expect(run.term.success());
}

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
    try std.testing.expectEqual(1, std.mem.count(u8, ir, "call {i64,i1} @llvm.sadd.with.overflow"));
    try std.testing.expectEqual(1, std.mem.count(u8, ir, "call void @llvm.assume(i1 %range)"));
    try std.testing.expect(std.mem.find(u8, ir, "%next = add nuw nsw i64 %total, %x2") != null);
    try std.testing.expectEqual(2, std.mem.count(u8, ir, "define internal noundef i64 @fl_main_count."));
    try std.testing.expect(std.mem.find(u8, ir, "define internal noundef i64 @fl_main_plain(") != null);
    try std.testing.expect(std.mem.find(u8, ir, "define noundef i64 @fl_main(") != null);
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
        \\  show(n)
        \\  show(-9223372036854775808 % -1)
        \\  show(-7 % 3)
        \\
    ++ "  case Pair(n, \"a\x00é\") { Pair(_, s) -> io.println(s) Empty -> Nil }\n" ++
        \\  case Empty { Empty -> io.println("again") _ -> Nil }
        \\  case Empty { Empty -> io.println("again") _ -> Nil }
        \\  (-9223372036854775808 / -1)
        \\}
        \\pub fn empty() -> Pair { Empty }
        \\fn show(n: Int) -> Nil { case n { 7 -> io.println("7") 0 -> io.println("0") -1 -> io.println("-1") _ -> Nil } }
    ;
    const mod = try @import("parser.zig").parse(a, &d, "main", "a\"b.fl", source);
    const core = try @import("sema.zig").lower(a, &d, &.{mod});
    const owned = try @import("ir.zig").own(a, core);
    const object = try emit(a, t.io, &d, owned, .x86_64_linux_gnu, null, "clang");
    const arm = try emit(a, t.io, &d, owned, .aarch64_linux_musl, null, "clang");
    var x86_reader = std.Io.Reader.fixed(object);
    var arm_reader = std.Io.Reader.fixed(arm);
    try t.expectEqual(std.elf.EM.X86_64, (try std.elf.Header.read(&x86_reader)).machine);
    try t.expectEqual(std.elf.EM.AARCH64, (try std.elf.Header.read(&arm_reader)).machine);
    for ([_]Str{ object, arm }) |elf| {
        // LLVM folds both constant tag tests. The public factory still
        // needs the actual box and must share its layout on both targets.
        const empty = std.mem.asBytes(&[3]u64{ std.math.maxInt(u64), 0, 1 });
        try t.expectEqual(1, std.mem.count(u8, elf, empty));
        inline for (.{ 5, 4 }, .{ "again\x00", "a\x00é\x00" }) |word, bytes| {
            const data = comptime std.mem.asBytes(&[4]u64{ std.math.maxInt(u64), 0, 0, word }) ++ bytes;
            try t.expectEqual(1, std.mem.count(u8, elf, data));
        }
        try t.expect(std.mem.find(u8, elf, "fl_literal") == null);
    }
    const host = if (Target.host == .x86_64_linux_gnu) object else try emit(a, t.io, &d, owned, Target.host, null, "clang");
    const run = try runObject(a, host);
    try t.expectEqualStrings("7\n0\n-1\na\x00é\nagain\nagain\n", run.stdout);
    try t.expectEqualStrings("a\"b.fl:14:25: integer overflow\n", run.stderr);
    try t.expect(run.term == .exited and run.term.exited == 70);
}

fn runObject(a: Allocator, host: Str) !std.process.RunResult {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "program.o", .data = host });
    const runtime = try std.Io.Dir.cwd().realPathFileAlloc(t.io, "src/runtime.c", a);
    const link = try std.process.run(a, t.io, .{ .cwd = .{ .dir = tmp.dir }, .argv = &.{ "clang", "-pie", runtime, "program.o", "-o", "program" } });
    if (!link.term.success()) std.debug.print("{s}\n", .{link.stderr});
    try t.expect(link.term.success());
    return std.process.run(a, t.io, .{ .cwd = .{ .dir = tmp.dir }, .argv = &.{"./program"} });
}
