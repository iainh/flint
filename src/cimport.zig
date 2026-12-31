//! DESIGN §§3, 13: import prototypes, never infer safety or ownership from C.
const std = @import("std");
const m = @import("model.zig");
const project = @import("project.zig");
const Cache = @import("cache.zig").Cache;
const Target = @import("target.zig").Target;
const Allocator = std.mem.Allocator;
const Str = m.Str;
const eql = std.mem.eql;
const probes = @import("c_probes.zig");
const recipes = @import("c_recipe.zig");
pub const Probes = probes.Probes;
pub const Recipe = recipes.Recipe;
pub const Toolchain = recipes.Toolchain;

pub const Library = struct {
    target: Target,
    name: Str,
    recipe: Recipe,
    toolchain: Toolchain,
    functions: []const Function,
    loc: m.Loc,
    key: [32]u8,

    // Recheck the same include search, including absent optional headers,
    // after the linker has finished reading adapter sources (DESIGN §13).
    pub fn validate(lib: Library, a: Allocator, io: std.Io) !void {
        var d = m.Diagnostic{ .allocator = a };
        const current = try dependencyKey(a, io, &d, lib.target, lib.toolchain, lib.recipe);
        if (!eql(u8, &lib.key, &current)) return error.SourcesChangedDuringBuild;
    }
};
pub const Function = struct { name: Str, params: []const Scalar, result: Scalar, loc: m.Loc };
pub const Scalar = enum { void, boolean, i8, u8, i16, u16, i32, u32, i64, u64, f32, f64, pointer, unsupported };

pub fn load(a: Allocator, d: *m.Diagnostic, sections: []const Recipe, toolchain: Toolchain, cache: *Cache) ![]const Library {
    const libs = try a.alloc(Library, sections.len);
    for (sections, libs) |section, *lib| {
        lib.* = try declarations(a, d, cache, toolchain, section);
    }
    return libs;
}

fn clang(a: Allocator, io: std.Io, d: *m.Diagnostic, target: Target, toolchain: Toolchain, section: Recipe, flags: []const Str) !std.process.RunResult {
    var argv: std.ArrayList(Str) = .empty;
    if (!section.legacy) {
        // The adapter starts with the same preamble and compile arguments.
        try argv.appendSlice(a, try toolchain.compile(a, target, &section));
        try argv.appendSlice(a, &.{ "-x", "c" });
        try argv.appendSlice(a, flags);
        try argv.append(a, "-");
        toolchain.log(argv.items);
        const run = recipes.runInput(a, io, argv.items, section.preamble) catch |err| return d.fail(section.loc, "cannot run {s}: {s}", .{ argv.items[0], @errorName(err) });
        if (!run.term.success()) return d.fail(section.loc, "clang failed importing c/{s}: {s}", .{ section.name, std.mem.trimEnd(u8, run.stderr, "\r\n") });
        return run;
    }
    switch (target) {
        // Adapters compile with -I. (foreign.zig), as does musl_cc. Read
        // prototypes with the same search, or a project header could shadow
        // a system header only when compiling the adapter (DESIGN §13).
        .x86_64_linux_gnu, .aarch64_linux_gnu => {
            try argv.appendSlice(a, toolchain.clang);
            try argv.appendSlice(a, &.{ target.clangArg(), "-I." });
        },
        .aarch64_linux_musl => {
            try argv.appendSlice(a, &@import("target.zig").musl_cc);
            // Zig 0.17.1: -c skips linking. Direct dependencies to /dev/null
            // so -v doesn't hash a fresh .o.d filename on every invocation.
            // https://clang.llvm.org/docs/ClangCommandLineReference.html#dependency-file-generation
            try argv.appendSlice(a, &.{ "-c", "-MD", "-MF", "/dev/null" });
        },
    }
    try argv.append(a, "-std=c17");
    if (target != .aarch64_linux_musl) try argv.appendSlice(a, try toolchain.userFlags(a));
    try argv.appendSlice(a, &.{ "-x", "c" });
    for (section.headers) |header| try argv.appendSlice(a, &.{ "-include", header });
    try argv.appendSlice(a, flags);
    try argv.append(a, "/dev/null");
    toolchain.log(argv.items);
    const run = std.process.run(a, io, .{ .argv = argv.items }) catch |err| return d.fail(section.loc, "cannot run {s}: {s}", .{ argv.items[0], @errorName(err) });
    if (!run.term.success()) return d.fail(section.loc, "clang failed importing c/{s}: {s}", .{ section.name, std.mem.trimEnd(u8, run.stderr, "\r\n") });
    return run;
}

// A header edit need not touch any .fl file. Watch uses the same probes as
// a cold CLI invocation, including headers that did not exist last time.
pub fn dependencyKey(tmp: Allocator, io: std.Io, d: *m.Diagnostic, target: Target, toolchain: Toolchain, section: Recipe) ![32]u8 {
    return transcriptKey(try clang(tmp, io, d, target, toolchain, section, preprocess));
}

const preprocess = &.{ "-E", "-v", "-frewrite-includes" };

fn transcriptKey(pp: std.process.RunResult) [32]u8 {
    // Clang's -v reports the driver version, cc1 flags, target and search
    // order. Replaying -E also rechecks negative probes (__has_include and
    // shadowing). Rewrite includes rather than expanding tokens: keep macro
    // definitions and whitespace, since even columns are cached facts.
    // https://clang.llvm.org/docs/CommandGuide/clang.html
    var hash = std.crypto.hash.Blake3.init(.{});
    hash.update("flint-c-import-v2\x00");
    hash.update(pp.stderr);
    hash.update("\x00");
    hash.update(pp.stdout);
    var key: [32]u8 = undefined;
    hash.final(&key);
    return key;
}

fn declarations(a: Allocator, d: *m.Diagnostic, cache: *Cache, toolchain: Toolchain, section: Recipe) !Library {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    // Only the editor has a memory-only cache. Watch, command-line checks
    // and post-link validation always run the full Clang search.
    // The shortcut models only the legacy -include search with the system driver.
    const shortcut = cache.root == null and section.legacy and !toolchain.declarationsOverridden();
    const driver = if (shortcut) probes.recipe(tmp, cache.io, cache.target, section.headers) catch null else null;
    const slot = if (driver) |id| &cache.c_probes.slots[id[0] % cache.c_probes.slots.len] else null;
    if (slot) |s| if (s.*) |*entry| {
        if (entry.valid(tmp, cache.io, driver.?)) return importKey(a, tmp, d, cache, toolchain, section, entry.key, false);
        entry.deinit();
        s.* = null;
    };
    const pp = try clang(tmp, cache.io, d, cache.target, toolchain, section, preprocess);
    const key = transcriptKey(pp);
    var pending = if (driver) |id| probes.capture(tmp, cache.io, id, section.headers, pp, key) catch null else null;
    errdefer if (pending) |*entry| entry.deinit();
    // Capture between two matching Clang searches. Never associate a
    // changed header's bytes with an earlier successful transcript.
    const lib = try importKey(a, tmp, d, cache, toolchain, section, key, pending != null);
    if (slot) |s| s.* = pending;
    return lib;
}

fn importKey(a: Allocator, tmp: Allocator, d: *m.Diagnostic, cache: *Cache, toolchain: Toolchain, section: Recipe, key: [32]u8, verify: bool) !Library {
    var lib = Library{ .target = cache.target, .name = section.name, .recipe = section, .toolchain = toolchain, .loc = section.loc, .key = key, .functions = &.{} };
    if (cache.get(a, &key)) |bytes| {
        if (verify) try lib.validate(tmp, cache.io);
        lib.functions = try std.json.parseFromSliceLeaky([]const Function, a, bytes, .{});
        return lib;
    }
    const run = try clang(tmp, cache.io, d, cache.target, toolchain, section, &.{ "-fsyntax-only", "-Xclang", "-ast-dump=json" });
    const tree = std.json.parseFromSliceLeaky(Tree, tmp, run.stdout, .{ .ignore_unknown_fields = true }) catch |err| return d.fail(section.loc, "cannot read clang AST: {s}", .{@errorName(err)});
    lib.functions = try extract(a, tmp, tree, section.headers[0], cache.target);
    // Clang ran twice. Never store a newer AST under an older revision.
    try lib.validate(tmp, cache.io);
    cache.put(&key, try std.json.Stringify.valueAlloc(tmp, lib.functions, .{}));
    return lib;
}

// Only inspect top-level declarations and direct ParmVarDecl children.
// Clang elides unchanged files and line numbers in JSON source locations:
// https://github.com/llvm/llvm-project/blob/main/clang/lib/AST/JSONNodeDumper.cpp
const Position = struct { file: ?Str = null, line: ?u32 = null, col: u32 = 1 };
const CType = struct { qualType: Str = "", desugaredQualType: ?Str = null };
const Tree = struct { inner: []const struct {
    kind: Str,
    name: Str = "",
    loc: struct { file: ?Str = null, line: ?u32 = null, col: u32 = 1, expansionLoc: ?Position = null } = .{},
    type: CType = .{},
    storageClass: Str = "",
    variadic: bool = false,
    isImplicit: bool = false,
    inner: []const struct { kind: Str, type: CType = .{} } = &.{},
} };

fn extract(a: Allocator, tmp: Allocator, tree: Tree, header: Str, target: Target) ![]const Function {
    var aliases = std.StringHashMap(Scalar).init(tmp);
    // AAPCS64 §10.1.1 maps plain char to an unsigned byte, unlike AMD64.
    try aliases.put("char", switch (target) {
        .x86_64_linux_gnu => .i8,
        .aarch64_linux_gnu, .aarch64_linux_musl => .u8,
    });
    var ids = std.StringHashMap(usize).init(tmp);
    var functions: std.ArrayList(Function) = .empty;
    var loc = m.Loc{ .path = header, .line = 1, .column = 1 };
    for (tree.inner) |decl| {
        const pos = decl.loc.expansionLoc orelse Position{ .file = decl.loc.file, .line = decl.loc.line, .col = decl.loc.col };
        if (pos.file) |file| loc.path = try a.dupe(u8, file);
        loc.line = pos.line orelse loc.line;
        loc.column = pos.col;
        if (eql(u8, decl.kind, "TypedefDecl")) {
            try aliases.put(decl.name, scalar(&aliases, decl.type.desugaredQualType orelse decl.type.qualType));
            continue;
        }
        if (!eql(u8, decl.kind, "FunctionDecl") or decl.isImplicit or eql(u8, decl.storageClass, "static")) continue;
        // typedef int Fn(int); Fn add; spells only the typedef in qualType.
        const signature = decl.type.desugaredQualType orelse decl.type.qualType;
        const end = std.mem.findScalar(u8, signature, '(') orelse continue;
        var result = scalar(&aliases, signature[0..end]);
        // C17 f() has no prototype. Reject callbacks and nonstandard
        // calling conventions rather than approximating them with words.
        if (decl.variadic or std.mem.startsWith(u8, signature[end..], "()") or std.mem.findScalar(u8, signature[end + 1 ..], '(') != null) result = .unsupported;
        var params: std.ArrayList(Scalar) = .empty;
        for (decl.inner) |child| {
            if (!eql(u8, child.kind, "ParmVarDecl")) continue;
            const param = scalar(&aliases, child.type.desugaredQualType orelse child.type.qualType);
            if (param == .unsupported) result = .unsupported;
            try params.append(a, param);
        }
        const entry = try ids.getOrPut(decl.name);
        if (!entry.found_existing) {
            entry.value_ptr.* = functions.items.len;
            try functions.append(a, .{ .name = try a.dupe(u8, decl.name), .params = params.items, .result = result, .loc = loc });
        } else if (functions.items[entry.value_ptr.*].result == .unsupported) {
            const f = &functions.items[entry.value_ptr.*];
            f.result = result;
            f.params = params.items;
            f.loc = loc;
        }
    }
    return functions.items;
}

// Both targets use LP64. Clang canonicalizes
// signed int to int, and preserves typedef spellings in function results.
fn scalar(aliases: *const std.StringHashMap(Scalar), spelling: Str) Scalar {
    var s = std.mem.trim(u8, spelling, " ");
    while (std.mem.startsWith(u8, s, "const ") or std.mem.startsWith(u8, s, "volatile ")) s = s[std.mem.findScalar(u8, s, ' ').? + 1 ..];
    if (std.mem.endsWith(u8, s, "*")) return .pointer;
    const scalars = std.StaticStringMap(Scalar).initComptime(.{
        .{ "void", .void }, .{ "_Bool", .boolean },      .{ "bool", .boolean },  .{ "signed char", .i8 }, .{ "unsigned char", .u8 },
        .{ "short", .i16 }, .{ "unsigned short", .u16 }, .{ "int", .i32 },        .{ "unsigned int", .u32 },
        .{ "long", .i64 },  .{ "unsigned long", .u64 },  .{ "long long", .i64 },  .{ "unsigned long long", .u64 },
        .{ "float", .f32 }, .{ "double", .f64 },
    });
    return scalars.get(s) orelse aliases.get(s) orelse .unsupported;
}

test "musl imports use target headers, survive target switches and reuse disk entries" {
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const api =
        \\#include <features.h>
        \\#if defined(__aarch64__) && !defined(__GLIBC__) && !__has_include(<sqlite3.h>)
        \\char arm(char input);
        \\#elif defined(__GLIBC__)
        \\char host(char input);
        \\#else
        \\#error unexpected target headers
        \\#endif
    ;
    try dir.dir.writeFile(t.io, .{ .sub_path = "api.h", .data = api });
    const path = try dir.dir.realPathFileAlloc(t.io, "api.h", a);
    const section = try Recipe.fromLegacy(a, project.CSection{ .name = "api", .headers = &.{path}, .loc = .{ .path = "flint.toml", .line = 2, .column = 1 } });
    var cache = Cache.init(t.io, true);
    cache.root = dir.dir;
    defer cache.deinit();
    const host = (try load(a, &d, &.{section}, .{}, &cache))[0];
    try t.expectEqualStrings("host", host.functions[0].name);
    try t.expectEqual(if (Target.host == .aarch64_linux_gnu) Scalar.u8 else Scalar.i8, host.functions[0].result);
    cache.target = .aarch64_linux_musl;
    const arm = (try load(a, &d, &.{section}, .{}, &cache))[0];
    try t.expectEqualStrings("arm", arm.functions[0].name);
    try t.expectEqualSlices(Scalar, &.{.u8}, arm.functions[0].params);
    try host.validate(a, t.io);
    var warm = Cache.init(t.io, true);
    warm.root = dir.dir;
    warm.target = .aarch64_linux_musl;
    defer warm.deinit();
    const hit = (try load(a, &d, &.{section}, .{}, &warm))[0];
    try t.expectEqual(Scalar.u8, hit.functions[0].result);
    try t.expectEqual(0, warm.bytes_written);
    try hit.validate(a, t.io);
}

test "Clang imports SQLite scalar results, handles and variadic exclusions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    var cache = Cache.init(std.testing.io, false);
    defer cache.deinit();
    const manifest = try project.parseManifest(&d, "name='test'\n[c.sqlite]\nheaders=['sqlite3.h']\nlink=['sqlite3']");
    const libs = try load(a, &d, &.{try Recipe.fromLegacy(a, manifest.libraries[0])}, .{}, &cache);
    try std.testing.expectEqualStrings("sqlite3", libs[0].recipe.link[0]);
    var functions = std.StringHashMap(Function).init(a);
    for (libs[0].functions) |f| try functions.put(f.name, f);
    const version = functions.get("sqlite3_libversion_number").?;
    try std.testing.expectEqual(Scalar.i32, version.result);
    try std.testing.expectEqual(0, version.params.len);
    try std.testing.expect(std.mem.endsWith(u8, version.loc.path, "sqlite3.h") and version.loc.line > 1);
    try std.testing.expectEqualSlices(Scalar, &.{ .pointer, .pointer }, functions.get("sqlite3_open").?.params);
    try std.testing.expectEqual(Scalar.i64, functions.get("sqlite3_last_insert_rowid").?.result);
    try std.testing.expectEqual(Scalar.unsupported, functions.get("sqlite3_config").?.result);
}

test "C cache rechecks transitive headers and negative include probes without editor writes" {
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const api =
        \\#include "width.h"
        \\#if __has_include("optional.h")
        \\#include "optional.h"
        \\#endif
        \\Width measure(unsigned char input);
    ;
    try dir.dir.writeFile(t.io, .{ .sub_path = "api.h", .data = api });
    try dir.dir.writeFile(t.io, .{ .sub_path = "width.h", .data = "typedef int Width;" });
    const path = try dir.dir.realPathFileAlloc(t.io, "api.h", a);
    const section = try Recipe.fromLegacy(a, project.CSection{ .name = "api", .headers = &.{path}, .loc = .{ .path = "flint.toml", .line = 2, .column = 1 } });
    var cold = Cache.init(t.io, true);
    cold.root = dir.dir;
    defer cold.deinit();
    const first = (try declarations(a, &d, &cold, .{}, section)).functions;
    try t.expectEqual(Scalar.i32, first[0].result);
    try t.expect(cold.bytes_written > 0);
    var warm = Cache.init(t.io, true);
    warm.root = dir.dir;
    defer warm.deinit();
    const hit = (try declarations(a, &d, &warm, .{}, section)).functions;
    try t.expectEqualSlices(Scalar, &.{.u8}, hit[0].params);
    try t.expectEqual(0, warm.bytes_written);
    try dir.dir.writeFile(t.io, .{ .sub_path = "api.h", .data = try std.mem.replaceOwned(u8, a, api, "Width measure", "Width   measure") });
    const shifted = (try declarations(a, &d, &warm, .{}, section)).functions;
    try t.expectEqual(hit[0].loc.column + 2, shifted[0].loc.column);
    const written = warm.bytes_written;
    try dir.dir.writeFile(t.io, .{ .sub_path = "width.h", .data = "typedef long Width;" });
    var editor = Cache.init(t.io, false);
    defer editor.deinit();
    const edited = (try declarations(a, &d, &editor, .{}, section)).functions;
    try t.expectEqual(Scalar.i64, edited[0].result);
    try t.expectEqual(0, editor.bytes_written);
    _ = try declarations(a, &d, &warm, .{}, section);
    try t.expect(warm.bytes_written > written);
    try dir.dir.writeFile(t.io, .{ .sub_path = "optional.h", .data = "void reset(void);" });
    const added = (try declarations(a, &d, &editor, .{}, section)).functions;
    try t.expectEqual(2, added.len);
    try t.expectEqualStrings("reset", added[0].name);
    try t.expectEqual(Scalar.void, added[0].result);
    try dir.dir.deleteFile(t.io, "optional.h");
    try t.expectEqual(1, (try declarations(a, &d, &editor, .{}, section)).functions.len);
    try dir.dir.deleteFile(t.io, "width.h");
    try t.expectError(error.InvalidProgram, declarations(a, &d, &editor, .{}, section));
}

test "editor Clang probes recheck quoted shadows, absent nested paths and same-size edits" {
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    var cache = Cache.init(t.io, false);
    defer cache.deinit();
    const api =
        \\#include "stdarg.h"
        \\#if __has_include("local/enable.h")
        \\void enabled(void);
        \\#endif
        \\int before(void);
    ;
    try dir.dir.createDir(t.io, "local", .default_dir);
    try dir.dir.writeFile(t.io, .{ .sub_path = "api.h", .data = api });
    const path = try dir.dir.realPathFileAlloc(t.io, "api.h", a);
    const section = try Recipe.fromLegacy(a, project.CSection{ .name = "api", .headers = &.{path}, .loc = .{ .path = "flint.toml", .line = 1, .column = 1 } });
    const first = try declarations(a, &d, &cache, .{}, section);
    try t.expectEqualStrings("before", first.functions[0].name);
    try dir.dir.writeFile(t.io, .{ .sub_path = "stdarg.h", .data = "int shadow(void);" });
    const shadow = try declarations(a, &d, &cache, .{}, section);
    try t.expectEqualStrings("shadow", shadow.functions[0].name);
    if (probes.recipe(a, t.io, Target.host, section.headers)) |id| {
        const slot = cache.c_probes.slots[id[0] % cache.c_probes.slots.len];
        try t.expect(slot != null and slot.?.valid(a, t.io, id));
        try t.expect(!slot.?.valid(a, t.io, try probes.recipe(a, t.io, Target.host, &.{ path, "other.h" })));
    } else |_| {} // Custom drivers always replay Clang.
    try dir.dir.writeFile(t.io, .{ .sub_path = "stdarg.h", .data = "int edited(void);" });
    try t.expectEqualStrings("edited", (try declarations(a, &d, &cache, .{}, section)).functions[0].name);
    try dir.dir.writeFile(t.io, .{ .sub_path = "local/enable.h", .data = "" });
    try t.expectEqualStrings("enabled", (try declarations(a, &d, &cache, .{}, section)).functions[1].name);
    try dir.dir.deleteFile(t.io, "stdarg.h");
    try t.expectEqualStrings("enabled", (try declarations(a, &d, &cache, .{}, section)).functions[0].name);
    try t.expectEqual(0, cache.bytes_written);
}
