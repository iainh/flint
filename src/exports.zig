//! DESIGN §§3 and 13: derive each prototype and its adapter together from
//! the checked signature. Export names aren't part of the cached native ABI.
const std = @import("std");
const m = @import("model.zig");
const Snapshot = @import("project.zig").Snapshot;
const Str = m.Str;
const Sources = struct { header: Str, adapters: Str };

fn identifier(name: Str) bool {
    if (name.len == 0 or !std.ascii.isAlphabetic(name[0]) or std.mem.startsWith(u8, name, "fl_")) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    // C11 N1570 §§6.4.1, 7.1.3: keywords and file-scope reserved names.
    var words = std.mem.tokenizeScalar(u8, "auto break case char const continue default do double else enum extern float for goto if inline int long register restrict return short signed sizeof static struct switch typedef union unsigned void volatile while main bool true false int64_t", ' ');
    while (words.next()) |word| if (std.mem.eql(u8, name, word)) return false;
    // ld -r would bind runtime calls and data references to the adapter.
    // Read the trusted ELF64 object built alongside this compiler: optimizers
    // can introduce dependencies absent from runtime.c (e.g. bcmp for memcmp).
    // ELF gABI ch. 4: a symbol table's sh_link selects its string table.
    const elf = std.elf;
    const object: Str = @embedFile("library-runtime.o");
    const hdr = std.mem.bytesAsValue(elf.Elf64_Ehdr, object[0..@sizeOf(elf.Elf64_Ehdr)]);
    const sections = std.mem.bytesAsSlice(elf.Elf64_Shdr, object[hdr.e_shoff..][0 .. hdr.e_shnum * @sizeOf(elf.Elf64_Shdr)]);
    for (sections) |section| {
        if (section.sh_type != elf.SHT_SYMTAB) continue;
        const strings = object[sections[section.sh_link].sh_offset..];
        const symbols = std.mem.bytesAsSlice(elf.Elf64_Sym, object[section.sh_offset..][0..section.sh_size]);
        for (symbols) |sym| {
            if (sym.st_shndx == elf.SHN_UNDEF and std.mem.eql(u8, name, std.mem.sliceTo(strings[sym.st_name..], 0))) return false;
        }
    }
    return true;
}

pub fn generate(d: *m.Diagnostic, modules: []const m.Module, core: m.Program) !Sources {
    const a = d.allocator;
    var names: std.StringHashMapUnmanaged(void) = .empty;
    var header = std.Io.Writer.Allocating.init(a);
    var adapters = std.Io.Writer.Allocating.init(a);
    const h = &header.writer;
    const c = &adapters.writer;
    try h.writeAll("#pragma once\n#include <stdint.h>\n\n");
    try c.writeAll("#include <stdint.h>\n");
    var i: usize = 0;
    for (modules) |mod| for (mod.functions) |decl| {
        defer i += 1;
        const name = decl.export_name orelse continue;
        if (!decl.public) return d.fail(decl.loc, "C exports must be public", .{});
        if (!identifier(name)) return d.fail(decl.loc, "invalid or reserved C export name '{s}'", .{name});
        if ((try names.getOrPut(a, name)).found_existing) return d.fail(decl.loc, "duplicate C export '{s}'", .{name});
        const f = core.functions[i];
        // The internal spelling can include a module path from the filesystem.
        for (f.symbol) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return d.fail(decl.loc, "invalid module name for C export", .{});
        const result: Str = switch (f.result) {
            m.int => "int64_t",
            m.boolean => "_Bool",
            m.nil => "void",
            else => return d.fail(decl.loc, "C exports must return Int, Bool or Nil", .{}),
        };
        // rt.h and native.zig pass every value as one Word. AMD64 psABI
        // §3.2.3 only guarantees the low byte of a _Bool argument. Let cc
        // widen it, place stack arguments and discard the Nil result.
        const start = header.written().len;
        try h.print("{s} {s}(", .{ result, name });
        try c.print("extern int64_t {s}(", .{f.symbol});
        const args = f.blocks[0].params;
        if (args.len == 0) {
            try h.writeAll("void");
            try c.writeAll("void");
        }
        for (args, decl.params, 0..) |v, param, j| {
            const ty: Str = switch (f.values[v]) {
                m.int => "int64_t",
                m.boolean => "_Bool",
                else => return d.fail(param.loc, "C export parameters must be Int or Bool", .{}),
            };
            const sep: Str = if (j == 0) "" else ", ";
            try h.print("{s}{s} a{d}", .{ sep, ty, j });
            try c.print("{s}int64_t", .{sep});
        }
        try h.writeByte(')');
        try c.print(");\n{s} {{ {s}{s}(", .{ header.written()[start..], if (f.result == m.nil) "" else "return ", f.symbol });
        for (0..args.len) |j| try c.print("{s}a{d}", .{ if (j == 0) "" else ", ", j });
        try c.writeAll("); }\n");
        try h.writeAll(";\n");
    };
    if (names.count() == 0) return d.fail(.{ .path = "flint.toml", .line = 1, .column = 1 }, "library needs at least one @export(c, \"name\")", .{});
    return .{ .header = header.written(), .adapters = adapters.written() };
}

// Account for each external tool even on failure. Staging, waiting for
// the publication lock and rechecking inputs belong to publish_ns only.
pub fn runLinkTool(io: std.Io, argv: []const Str, link_ns: *i96) !void {
    const start = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    defer link_ns.* += std.Io.Timestamp.now(io, .awake).toNanoseconds() - start;
    var child = try std.process.spawn(io, .{ .argv = argv });
    defer child.kill(io);
    if (!(try child.wait(io)).success()) return error.LinkFailed;
}

pub fn publish(a: std.mem.Allocator, io: std.Io, snapshot: Snapshot, name: Str, object: Str, api: Sources, header: bool, bindings: @import("foreign.zig").Bindings, link_ns: *i96) !u64 {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, "build");
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const stage = try std.fmt.allocPrint(a, "build/.flint-{x}", .{&nonce});
    try cwd.createDir(io, stage, .default_dir);
    defer cwd.deleteTree(io, stage) catch {};
    const obj = try std.fs.path.join(a, &.{ stage, "program.o" });
    const runtime = try std.fs.path.join(a, &.{ stage, "runtime.o" });
    const adapters = try std.fs.path.join(a, &.{ stage, "adapters.c" });
    const combined = try std.fs.path.join(a, &.{ stage, "library.o" });
    const archive = try std.fs.path.join(a, &.{ stage, "library.a" });
    const shared = try std.fs.path.join(a, &.{ stage, "library.so" });
    const include = try std.fs.path.join(a, &.{ stage, "library.h" });
    try cwd.writeFile(io, .{ .sub_path = obj, .data = object });
    try cwd.writeFile(io, .{ .sub_path = runtime, .data = @embedFile("library-runtime.o") });
    try cwd.writeFile(io, .{ .sub_path = adapters, .data = api.adapters });
    if (header) try cwd.writeFile(io, .{ .sub_path = include, .data = api.header });
    // GNU ld -r resolves references before objcopy -L makes Flint's runtime
    // and functions local, even when two static archives share module names.
    var argv: std.ArrayList(Str) = .empty;
    try argv.appendSlice(a, &.{ if (bindings.imports.len == 0) "cc" else "clang", "-std=c17", "-fPIC", "-r", adapters, obj, runtime, "-o", combined });
    try bindings.sources(a, io, stage, &argv);
    try runLinkTool(io, argv.items, link_ns);
    try runLinkTool(io, &.{ "objcopy", "-w", "-L", "fl_*", combined }, link_ns);
    try runLinkTool(io, &.{ "ar", "rcs", archive, combined }, link_ns);
    argv.clearRetainingCapacity();
    try argv.appendSlice(a, &.{ "cc", "-shared", "-Wl,-z,defs", combined, "-o", shared });
    try bindings.libraries(a, &argv);
    try runLinkTool(io, argv.items, link_ns);
    const lock = try cwd.createFile(io, "build/.lock", .{ .truncate = false, .lock = .exclusive });
    defer lock.close(io);
    for (bindings.imports) |imp| try imp.lib.validate(a, io);
    if (!snapshot.same(try Snapshot.read(a, io))) return error.SourcesChangedDuringBuild;
    var size: u64 = object.len + @embedFile("library-runtime.o").len + api.adapters.len + (try cwd.statFile(io, combined, .{})).size;
    for ([_]Str{ archive, shared, include }, [_]Str{ "lib", "lib", "" }, [_]Str{ ".a", ".so", ".h" }) |file, prefix, ext| {
        if (!header and std.mem.eql(u8, ext, ".h")) continue;
        const output = try std.fmt.allocPrint(a, "build/{s}{s}{s}", .{ prefix, name, ext });
        size += (try cwd.statFile(io, file, .{})).size;
        try cwd.rename(file, cwd, output, io);
    }
    return size;
}
