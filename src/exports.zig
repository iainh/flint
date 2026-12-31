//! DESIGN §§3 and 13: derive each prototype and its adapter together from
//! the checked signature. Export names aren't part of the cached native ABI.
const std = @import("std");
const m = @import("model.zig");
const Target = @import("target.zig").Target;
const Snapshot = @import("project.zig").Snapshot;
const Str = m.Str;
// The adapters define these C names. Every other symbol stays private.
const Global = struct { name: Str, loc: m.Loc };
const Sources = struct { header: Str, adapters: Str, managed: bool, globals: []const Global };
pub const header_start = "#pragma once\n#include <stdint.h>\n\n";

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
    return !imports(@embedFile("library-runtime.o"), name);
}

fn imports(object: Str, name: Str) bool {
    const elf = std.elf;
    const hdr = std.mem.bytesAsValue(elf.Elf64_Ehdr, object[0..@sizeOf(elf.Elf64_Ehdr)]);
    const first = std.mem.bytesAsValue(elf.Elf64_Shdr, object[hdr.e_shoff..][0..@sizeOf(elf.Elf64_Shdr)]);
    // gABI: a count of 0 means the first section header holds the real one.
    const count: usize = if (hdr.e_shnum == 0) @intCast(first.sh_size) else hdr.e_shnum;
    const sections = std.mem.bytesAsSlice(elf.Elf64_Shdr, object[hdr.e_shoff..][0 .. count * @sizeOf(elf.Elf64_Shdr)]);
    for (sections) |section| {
        if (section.sh_type != elf.SHT_SYMTAB) continue;
        const strings = object[sections[section.sh_link].sh_offset..];
        const symbols = std.mem.bytesAsSlice(elf.Elf64_Sym, object[section.sh_offset..][0..section.sh_size]);
        for (symbols) |sym| {
            if (sym.st_shndx == elf.SHN_UNDEF and std.mem.eql(u8, name, std.mem.sliceTo(strings[sym.st_name..], 0))) return true;
        }
    }
    return false;
}

// DESIGN §18: the C owner can retain a record, never a Flint stack loan.
// Restrict this first ABI to a single nominal record of scalar fields. In
// particular, a specialized closure or a SQLite handle can also look like
// a one-variant box. Neither is a user-defined record we can hand to C,
// and a C owner would outlive the provider of a @scoped handle.
fn contextRecord(modules: []const m.Module, t: m.Type) bool {
    if (t.variants.len != 1 or t.variants[0].len == 0) return false;
    if (std.mem.startsWith(u8, t.name, "0closures.") or std.mem.startsWith(u8, t.name, "flint/")) return false;
    for (modules) |mod| for (mod.types) |decl| {
        if (!decl.scoped or !std.mem.startsWith(u8, t.name, mod.name) or !std.mem.startsWith(u8, t.name[mod.name.len..], ".")) continue;
        const rest = t.name[mod.name.len + 1 ..];
        // Generic instances append a suffix that cannot occur in a name.
        if (std.mem.startsWith(u8, rest, decl.name) and (rest.len == decl.name.len or !std.ascii.isAlphanumeric(rest[decl.name.len]) and rest[decl.name.len] != '_')) return false;
    };
    for (t.variants[0]) |field| if (field != m.int and field != m.boolean) return false;
    return true;
}

pub fn generate(d: *m.Diagnostic, project: Str, modules: []const m.Module, core: m.Program) !Sources {
    const a = d.allocator;
    var names: std.StringHashMapUnmanaged(void) = .empty;
    var globals: std.ArrayList(Global) = .empty;
    var header = std.Io.Writer.Allocating.init(a);
    var adapters = std.Io.Writer.Allocating.init(a);
    const h = &header.writer;
    const c = &adapters.writer;
    try h.writeAll(header_start);
    try c.writeAll("#include <stdint.h>\n");
    var context: ?m.Ty = null;
    var factory = false;
    var reader = false;
    var i: usize = 0;
    for (modules) |mod| for (mod.functions) |decl| {
        defer i += 1;
        const name = decl.export_name orelse continue;
        if (!decl.public) return d.fail(decl.loc, "C exports must be public", .{});
        if (!identifier(name)) return d.fail(decl.loc, "invalid or reserved C export name '{s}'", .{name});
        inline for (m.runtime_modules) |part| {
            for (modules) |other| {
                if (std.mem.eql(u8, other.path, "<flint/" ++ part ++ ">") and imports(@import("foreign.zig").runtimeObject(part, Target.host), name))
                    return d.fail(decl.loc, "reserved C export name '{s}' used by flint/{s}", .{ name, part });
            }
        }
        if ((try names.getOrPut(a, name)).found_existing) return d.fail(decl.loc, "duplicate C export '{s}'", .{name});
        try globals.append(a, .{ .name = name, .loc = decl.loc });
        const f = core.functions[i];
        // The internal spelling can include a module path from the filesystem.
        for (f.symbol) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return d.fail(decl.loc, "invalid module name for C export", .{});
        const args = f.blocks[0].params;
        const input = if (args.len == 1) f.values[args[0]] else m.nil;
        const creates = input == m.int and contextRecord(modules, core.types[f.result]);
        const reads = f.result == m.int and contextRecord(modules, core.types[input]);
        if (creates or reads) {
            const record = if (creates) f.result else input;
            if (context != null and context.? != record) return d.fail(decl.loc, "managed C exports must use the same context type", .{});
            if (decl.native_only) return d.fail(decl.loc, "managed C exports must be worker-safe", .{});
            if (decl.params[0].borrowed != reads or decl.params[0].noescape) return d.fail(decl.loc, "C context readers require @borrow and factories require an owned Int", .{});
            if (context == null) {
                // A project named fl would put the generated entry points
                // in the runtime's fl_ namespace.
                if (!identifier(project) or std.mem.eql(u8, project, "fl")) return d.fail(decl.loc, "managed C exports require a non-reserved C project name", .{});
                // The generated names share C's ordinary identifier namespace
                // with user exports, including those seen earlier in the file.
                for ([_]Str{ "runtime", "context", "runtime_new", "runtime_close", "runtime_active", "runtime_free", "context_drop", "ok", "busy", "closing", "wrong_runtime", "wrong_thread", "failed" }) |suffix| {
                    const reserved = try std.fmt.allocPrint(a, "{s}_{s}", .{ project, suffix });
                    if ((try names.getOrPut(a, reserved)).found_existing) return d.fail(decl.loc, "reserved managed C name '{s}'", .{reserved});
                    try globals.append(a, .{ .name = reserved, .loc = decl.loc });
                }
                context = record;
                const start = header.written().len;
                try h.print(
                    \\typedef struct {0s}_runtime {0s}_runtime;
                    \\typedef struct {0s}_context {0s}_context;
                    \\enum {{ {0s}_ok, {0s}_busy, {0s}_closing, {0s}_wrong_runtime, {0s}_wrong_thread, {0s}_failed }};
                    \\// Keep the runtime and code live through every dispatch, including refusals.
                    \\// Close admission, stop dispatch, drain adapters and drop contexts before free.
                    \\{0s}_runtime *{0s}_runtime_new(unsigned permits);
                    \\void {0s}_runtime_close({0s}_runtime *);
                    \\unsigned {0s}_runtime_active({0s}_runtime *);
                    \\int {0s}_runtime_free({0s}_runtime *);
                    \\// Drop once on the creating thread. A closed runtime still accepts cleanup.
                    \\int {0s}_context_drop({0s}_runtime *, {0s}_context *);
                    \\// Checked calls write the output only on success. Readers borrow the context.
                    \\
                , .{project});
                try c.writeAll(@embedFile("host.h") ++ "\n");
                try c.writeAll(header.written()[start..]);
                try c.print(
                    \\{0s}_runtime *{0s}_runtime_new(unsigned n) {{ return ({0s}_runtime *)fl_host_new(n); }}
                    \\void {0s}_runtime_close({0s}_runtime *r) {{ fl_host_close((FlHost *)r); }}
                    \\unsigned {0s}_runtime_active({0s}_runtime *r) {{ return fl_host_active((FlHost *)r); }}
                    \\int {0s}_runtime_free({0s}_runtime *r) {{ return fl_host_free((FlHost *)r); }}
                    \\int {0s}_context_drop({0s}_runtime *r, {0s}_context *v) {{ return fl_host_drop((FlHost *)r, (FlContext *)v); }}
                    \\
                , .{project});
            }
            const start = header.written().len;
            try c.print("extern int64_t {s}(int64_t);\n", .{f.symbol});
            if (creates) {
                factory = true;
                try h.print("int {0s}({1s}_runtime *r, int64_t value, {1s}_context **out)", .{ name, project });
                // Use a local rather than aliasing the caller's pointer-to-pointer.
                try c.print("{s} {{ FlContext *v; int rc = fl_host_create((FlHost *)r, value, out ? &v : 0, {s}); if (!rc) *out = ({s}_context *)v; return rc; }}\n", .{ header.written()[start..], f.symbol, project });
            } else {
                reader = true;
                try h.print("int {0s}({1s}_runtime *r, {1s}_context *v, int64_t *out)", .{ name, project });
                try c.print("{s} {{ return fl_host_call((FlHost *)r, (FlContext *)v, out, {s}); }}\n", .{ header.written()[start..], f.symbol });
            }
            try h.writeAll(";\n");
            continue;
        }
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
    if (context != null) {
        const loc = m.Loc{ .path = "flint.toml", .line = 1, .column = 1 };
        if (!factory or !reader) return d.fail(loc, "managed C exports need both a context factory and a reader", .{});
        var it = names.keyIterator();
        while (it.next()) |name| {
            if (std.mem.eql(u8, name.*, "FlHost") or std.mem.eql(u8, name.*, "FlContext") or std.mem.startsWith(u8, name.*, "FL_HOST_") or imports(@embedFile("host.o"), name.*))
                return d.fail(loc, "reserved host runtime symbol '{s}'", .{name.*});
        }
    }
    return .{ .header = header.written(), .adapters = adapters.written(), .managed = context != null, .globals = globals.items };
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

pub fn publish(a: std.mem.Allocator, io: std.Io, d: *m.Diagnostic, snapshot: Snapshot, outputs: *const [3]Str, object: Str, api: Sources, header: bool, bindings: @import("foreign.zig").Bindings, link: ?@import("link_cache.zig").Link, link_ns: *i96) !u64 {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, "build");
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const stage = try std.fmt.allocPrint(a, "build/.flint-{x}", .{&nonce});
    try cwd.createDir(io, stage, .default_dir);
    var keep_backups = false;
    defer if (!keep_backups) cwd.deleteTree(io, stage) catch {};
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
    // Link everything except the adapters first. An export may not share a
    // name with any symbol that object still imports, such as mkstemp in
    // sqlite.c or an imported C function: ld -r would bind it to the export.
    const internal = try std.fs.path.join(a, &.{ stage, "internal.o" });
    var argv: std.ArrayList(Str) = .empty;
    try argv.appendSlice(a, &.{ if (bindings.imports.len == 0) "cc" else "clang", "-std=c17", "-fPIC", "-r", obj, runtime, "-o", internal });
    if (api.managed) {
        const host = try std.fs.path.join(a, &.{ stage, "host.o" });
        try cwd.writeFile(io, .{ .sub_path = host, .data = @embedFile("host.o") });
        try argv.append(a, host);
    }
    const modules_size = try bindings.sources(a, io, stage, &argv, Target.host, &.{ "clang", "-std=c17", "-fPIC" }, link_ns);
    try runLinkTool(io, argv.items, link_ns);
    const object_bytes = try cwd.readFileAlloc(io, internal, a, .unlimited);
    for (api.globals) |global| {
        if (imports(object_bytes, global.name)) return d.fail(global.loc, "reserved C export name '{s}' used by the library's runtime or C code", .{global.name});
    }
    const headers = try std.fs.path.join(a, &.{ stage, "headers.d" });
    argv.clearRetainingCapacity();
    try argv.appendSlice(a, &.{ "cc", "-std=c17", "-fPIC", "-r", adapters, internal, "-o", combined });
    if (link != null) try argv.appendSlice(a, &.{ "-MD", "-MF", headers });
    try runLinkTool(io, argv.items, link_ns);
    // Keep only the C API global. ThinLTO promotes partition-shared data
    // such as .lit0 to hidden globals, which another library also defines.
    argv.clearRetainingCapacity();
    try argv.append(a, "objcopy");
    for (api.globals) |global| try argv.append(a, try std.fmt.allocPrint(a, "--keep-global-symbol={s}", .{global.name}));
    try argv.append(a, combined);
    try runLinkTool(io, argv.items, link_ns);
    try runLinkTool(io, &.{ "ar", "rcs", archive, combined }, link_ns);
    argv.clearRetainingCapacity();
    try argv.appendSlice(a, &.{ "cc", "-shared", "-Wl,-z,defs", combined, "-o", shared });
    if (api.managed) try argv.append(a, "-pthread");
    try bindings.libraries(a, &argv);
    const deps = try std.fs.path.join(a, &.{ stage, "link.d" });
    if (link != null) try argv.append(a, try std.fmt.allocPrint(a, "-Wl,--dependency-file,{s}", .{deps}));
    try runLinkTool(io, argv.items, link_ns);
    const lock = try cwd.createFile(io, "build/.lock", .{ .truncate = false, .lock = .exclusive });
    defer lock.close(io);
    for (bindings.imports) |imp| try imp.lib.validate(a, io);
    if (!snapshot.same(try Snapshot.read(a, io))) return error.SourcesChangedDuringBuild;
    var size: u64 = object.len + @embedFile("library-runtime.o").len + modules_size + api.adapters.len + (try cwd.statFile(io, combined, .{})).size;
    if (api.managed) size += @embedFile("host.o").len;
    // Decide under the publication lock: another builder may have just
    // published the first header. Recognize the preamble used since 0.3.
    const header_path = outputs[2];
    const emit_header = header or blk: {
        const stat = cwd.statFile(io, header_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => break :blk false,
            else => return err,
        };
        var prefix: [header_start.len]u8 = undefined;
        break :blk stat.kind == .file and std.mem.eql(u8, try cwd.readFile(io, header_path, &prefix), header_start);
    };
    if (emit_header) {
        try cwd.writeFile(io, .{ .sub_path = include, .data = api.header });
        size += api.header.len;
    }

    // rename(2) replaces one name atomically, not the entire set. Keep
    // the old inodes reachable via link(2) until the last rename succeeds.
    // Readers never see a missing library while a replacement is staged.
    var replaced: [2]struct { path: Str, backup: ?Str } = undefined;
    var count: usize = 0;
    errdefer while (count > 0) {
        count -= 1;
        const old = replaced[count];
        const restore = if (old.backup) |backup| cwd.rename(backup, cwd, old.path, io) else cwd.deleteFile(io, old.path);
        restore catch |err| {
            keep_backups = true;
            std.debug.print("cannot restore {s}: {s}; kept staging directory {s}\n", .{ old.path, @errorName(err), stage });
        };
    };
    if (link) |l| l.remember(if (emit_header) &.{ archive, shared, include } else &.{ archive, shared }, &.{ deps, headers }) catch {};
    for ([_]Str{ archive, shared }, outputs[0..2]) |file, output| {
        size += (try cwd.statFile(io, file, .{})).size;
        const backup = try std.fmt.allocPrint(a, "{s}.old", .{file});
        replaced[count] = .{ .path = output, .backup = backup };
        cwd.hardLink(output, cwd, backup, io, .{}) catch |err| switch (err) {
            error.FileNotFound => replaced[count].backup = null,
            else => return err,
        };
        try cwd.rename(file, cwd, output, io);
        count += 1;
    }
    if (emit_header) try cwd.rename(include, cwd, header_path, io);
    return size;
}
