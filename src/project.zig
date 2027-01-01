const std = @import("std");
const m = @import("model.zig");
const diag = @import("diagnostics.zig");
const parser = @import("parser.zig");
const Allocator = std.mem.Allocator;
const Str = m.Str;
const eql = std.mem.eql;

const Source = struct {
    path: Str,
    text: Str,
    fn less(_: void, x: Source, y: Source) bool {
        return std.mem.lessThan(u8, x.path, y.path);
    }
};

// DESIGN §13: tokens, names and locations borrow a single file's arena.
// Keep the last parse (even a failure) until that file changes. No node
// borrows the short-lived request buffer, including an editor overlay.
pub const Parsed = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    source: ?Source = null,
    module: anyerror!m.Module = error.Unparsed,
    navigation: ?*@import("navigation.zig").Declarations = null,
    message: Str = "",
    code: Str = "",
    reason: Str = "",
    hint: Str = "",
    location: ?m.Loc = null,
    original: ?m.Loc = null,
    original_message: Str = "",
    issues: []const m.Issue = &.{},

    fn parse(self: *Parsed, input: Source) void {
        self.arena.deinit();
        self.* = .{};
        const a = self.arena.allocator();
        var d = m.Diagnostic{ .allocator = a, .max_errors = 64 };
        self.module = self.parseOwned(a, &d, input);
        self.message = d.message;
        self.code = d.code;
        self.reason = d.reason;
        self.hint = d.hint;
        self.location = d.location;
        self.original = d.original;
        self.original_message = d.original_message;
        self.issues = d.issues.items;
    }

    fn parseOwned(self: *Parsed, a: Allocator, d: *m.Diagnostic, input: Source) !m.Module {
        const path = try a.dupe(u8, input.path);
        const text = try a.dupe(u8, input.text);
        self.source = .{ .path = path, .text = text };
        return parseSource(a, d, path, text);
    }
};

pub fn parseSource(a: Allocator, d: *m.Diagnostic, path: Str, text: Str) !m.Module {
    const name = path[4 .. path.len - 3];
    if (std.mem.startsWith(u8, name, "flint/")) return d.fail(.{ .path = path, .line = 1, .column = 1 }, "reserved module prefix flint/", .{});
    if (std.mem.startsWith(u8, name, "c/")) return d.fail(.{ .path = path, .line = 1, .column = 1 }, "reserved module prefix c/", .{});
    if (!validModuleName(name)) return d.fail(.{ .path = path, .line = 1, .column = 1 }, "invalid module name '{s}'", .{name});
    return parser.parse(a, d, name, path, text);
}

// Qualified names split at the first '.', and the empty name and
// 0closures belong to the compiler. Each segment must be an import name.
fn validModuleName(name: Str) bool {
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or !std.ascii.isLower(part[0])) return false;
        for (part) |ch| if (!std.ascii.isLower(ch) and !std.ascii.isDigit(ch) and ch != '_') return false;
    }
    return true;
}

pub fn validSourcePath(path: Str) bool {
    return std.mem.startsWith(u8, path, "src/") and std.mem.endsWith(u8, path, ".fl") and validModuleName(path[4 .. path.len - 3]);
}

pub const Syntax = struct {
    files: []Parsed = &.{},
    parsed: usize = 0,

    pub fn deinit(self: *Syntax) void {
        for (self.files) |*file| file.arena.deinit();
        std.heap.page_allocator.free(self.files);
    }
};

pub const Overlay = struct { path: ?Str = null, text: ?Str = null };

pub fn readManifest(a: Allocator, io: std.Io) !Str {
    return std.Io.Dir.cwd().readFileAlloc(io, "flint.toml", a, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => error.MissingManifest,
        else => err,
    };
}

pub const Snapshot = struct {
    manifest: Str,
    files: []const Source,

    // Directory iteration order isn't stable. Sort before assigning IDs so
    // neither the printer nor the object depends on checkout creation order.
    pub fn read(a: Allocator, io: std.Io) !Snapshot {
        return readWithBuffers(a, io, .empty);
    }

    // Merge all open files in one pass, including new files that haven't
    // been saved yet. Never read a shadowed file or sort per buffer.
    pub fn readWithBuffers(a: Allocator, io: std.Io, buffers: std.StringHashMapUnmanaged(Str)) !Snapshot {
        const cwd = std.Io.Dir.cwd();
        const manifest = buffers.get("flint.toml") orelse try readManifest(a, io);
        var dir = cwd.openDir(io, "src", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return error.MissingSourceDirectory,
            else => return err,
        };
        defer dir.close(io);
        var walker = try dir.walk(a);
        defer walker.deinit();
        var files: std.ArrayList(Source) = .empty;
        var it = buffers.iterator();
        while (it.next()) |entry| {
            const path = entry.key_ptr.*;
            if (eql(u8, path, "flint.toml")) continue;
            try validatePath(path);
            try files.append(a, .{ .path = path, .text = entry.value_ptr.* });
        }
        while (try walker.next(io)) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.path, ".fl")) continue;
            const path = try std.fmt.allocPrint(a, "src/{s}", .{e.path});
            if (buffers.contains(path)) continue;
            try files.append(a, .{ .path = path, .text = try dir.readFileAlloc(io, e.path, a, .limited(std.math.maxInt(u32))) });
        }
        std.mem.sort(Source, files.items, {}, Source.less);
        return .{ .manifest = manifest, .files = files.items };
    }

    pub fn same(s: Snapshot, other: Snapshot) bool {
        if (!eql(u8, s.manifest, other.manifest) or s.files.len != other.files.len) return false;
        for (s.files, other.files) |x, y| if (!eql(u8, x.path, y.path) or !eql(u8, x.text, y.text)) return false;
        return true;
    }

    fn validatePath(path: Str) !void {
        if (!validSourcePath(path)) return error.InvalidPath;
    }

    pub fn withOverlay(s: Snapshot, a: Allocator, edit: Overlay) !Snapshot {
        const path = edit.path orelse return if (edit.text == null) s else error.MissingPath;
        const text = edit.text orelse return error.MissingText;
        try validatePath(path);
        var files: std.ArrayList(Source) = .empty;
        for (s.files) |file| if (!eql(u8, file.path, path)) try files.append(a, file);
        try files.append(a, .{ .path = path, .text = text });
        std.mem.sort(Source, files.items, {}, Source.less);
        return .{ .manifest = s.manifest, .files = files.items };
    }

    pub fn parse(s: Snapshot, a: Allocator, io: std.Io, syntax: *Syntax) !void {
        // Match paths before moving arenas. An inserted module can change
        // every subsequent index without invalidating a single syntax tree.
        var old: std.StringHashMapUnmanaged(usize) = .empty;
        for (syntax.files, 0..) |slot, i| if (slot.source) |source| try old.put(a, source.path, i);
        const next = try std.heap.page_allocator.alloc(Parsed, s.files.len);
        @memset(next, .{});
        for (s.files, next) |file, *slot| if (old.get(file.path)) |index| {
            std.mem.swap(Parsed, slot, &syntax.files[index]);
        };
        syntax.deinit();
        syntax.files = next;
        syntax.parsed = 0;
        // Resolve in source order after joining so diagnostics never depend on scheduling.
        var group: std.Io.Group = .init;
        defer group.cancel(io);
        for (s.files, syntax.files) |file, *slot| {
            if (slot.source) |previous| if (eql(u8, previous.text, file.text)) continue;
            syntax.parsed += 1;
            group.async(io, Parsed.parse, .{ slot, file });
        }
        try group.await(io);
    }

    pub fn resolve(s: Snapshot, a: Allocator, io: std.Io, d: *m.Diagnostic, syntax: *Syntax, libraries: []const CSection) ![]const m.Module {
        try s.parse(a, io, syntax);
        const modules = try a.alloc(m.Module, s.files.len);
        var ids = std.StringHashMap(usize).init(a);
        var first_err: ?anyerror = null;
        for (syntax.files, 0..) |slot, i| {
            modules[i] = slot.module catch |err| {
                if (first_err == null) first_err = err;
                if (slot.issues.len != 0) {
                    for (slot.issues) |issue| try d.recordIssue(try m.Diagnostic.cloneIssue(a, issue));
                } else if (slot.message.len != 0) {
                    try d.recordIssue(try m.Diagnostic.cloneIssue(a, .{
                        .message = slot.message,
                        .code = slot.code,
                        .reason = slot.reason,
                        .hint = slot.hint,
                        .location = slot.location,
                        .original = slot.original,
                        .original_message = slot.original_message,
                    }));
                }
                continue;
            };
            try ids.put(modules[i].name, i);
        }
        if (first_err) |err| {
            if (d.hasIssues()) return d.finishIssues();
            return err;
        }
        // External modules have no source edges. The compiler adds their
        // declarations after resolving the project's own modules.
        inline for (m.embedded_modules ++ .{"io"}) |name| try ids.put("flint/" ++ name, modules.len);
        for (libraries) |lib| {
            try ids.put(try std.mem.concat(a, u8, &.{ "c/", lib.name }), modules.len);
        }
        // The active DFS path distinguishes cycles from shared dependencies.
        const states = try a.alloc(State, modules.len);
        @memset(states, .new);
        var path: std.ArrayList(Str) = .empty;
        for (modules, 0..) |_, i| try visit(d, modules, &ids, states, &path, i);
        return modules;
    }
};

const State = enum { new, visiting, done };
fn suggestModule(a: Allocator, ids: *const std.StringHashMap(usize), name: Str) !Str {
    const std_candidate = try std.fmt.allocPrint(a, "flint/{s}", .{name});
    if (ids.contains(std_candidate)) {
        return std.fmt.allocPrint(a, "Did you mean '{s}'?", .{std_candidate});
    }
    var best = diag.BestMatch.init(name);
    var it = ids.keyIterator();
    while (it.next()) |key| {
        if (eql(u8, key.*, "flint/builtin")) continue;
        best.consider(key.*);
    }
    if (best.result()) |suggestion| {
        return std.fmt.allocPrint(a, "Did you mean '{s}'?", .{suggestion});
    }
    return "";
}

fn visit(d: *m.Diagnostic, modules: []const m.Module, ids: *const std.StringHashMap(usize), states: []State, path: *std.ArrayList(Str), i: usize) !void {
    if (states[i] == .done) return;
    states[i] = .visiting;
    try path.append(d.allocator, modules[i].name);
    defer _ = path.pop();
    for (modules[i].imports) |imp| {
        const id = ids.get(imp.name) orelse {
            const hint = try suggestModule(d.allocator, ids, imp.name);
            return d.failWith(imp.loc, "", hint, "unknown module '{s}'", .{imp.name});
        };
        if (id == modules.len) continue;
        if (states[id] == .visiting) return d.fail(imp.loc, "import cycle: {s} -> {s}", .{ try std.mem.join(d.allocator, " -> ", path.items), imp.name });
        try visit(d, modules, ids, states, path, id);
    }
    states[i] = .done;
}

pub const Provider = enum { system, bundled };

// Field locations let resolution and discovery report errors at the key.
pub const Fields = struct {
    headers: ?m.Loc = null,
    sources: ?m.Loc = null,
    include_dirs: ?m.Loc = null,
    defines: ?m.Loc = null,
    link: ?m.Loc = null,
    pkg_config: ?m.Loc = null,
    min_version: ?m.Loc = null,
    provider: ?m.Loc = null,
};

// [c.name.bundled] replaces the parent's full recipe. Only the module name
// and headers are shared.
pub const Bundle = struct {
    loc: m.Loc,
    sources: []const Str = &.{},
    include_dirs: []const Str = &.{},
    defines: []const Str = &.{},
    link: []const Str = &.{},
    fields: Fields = .{},
};

pub const CSection = struct {
    name: Str,
    loc: m.Loc,
    headers: []const Str = &.{},
    link: []const Str = &.{},
    sources: []const Str = &.{},
    include_dirs: []const Str = &.{},
    defines: []const Str = &.{},
    pkg_config: ?Str = null,
    min_version: ?Str = null,
    provider: ?Provider = null,
    bundled: ?Bundle = null,
    fields: Fields = .{},

    // Manifests that predate C recipes keep their original header lookup,
    // cross-compilation and library support.
    pub fn legacy(s: CSection) bool {
        return s.sources.len == 0 and s.include_dirs.len == 0 and s.defines.len == 0 and s.pkg_config == null and s.min_version == null and s.provider == null and s.bundled == null;
    }

    // The first field that only a C recipe can use, for diagnostics in modes
    // that support legacy manifests only.
    pub fn recipeField(s: CSection) ?struct { name: Str, loc: m.Loc } {
        inline for (.{ "sources", "include_dirs", "defines", "pkg_config", "min_version", "provider" }) |key| {
            if (@field(s.fields, key)) |loc| return .{ .name = key, .loc = loc };
        }
        if (s.bundled) |b| return .{ .name = "[c.name.bundled]", .loc = b.loc };
        return null;
    }
};
// [lint] keeps its raw keys and values; only `flint lint` interprets them.
pub const LintSetting = struct { loc: m.Loc, key: Str, value: Str };
const Manifest = struct { name: Str, libraries: []const CSection, lint: []const LintSetting = &.{} };

const Kind = enum { header, link, source, dir, define };

// These values become individual compiler arguments, never driver flags,
// response files or shell words.
fn validValue(d: *m.Diagnostic, loc: m.Loc, kind: Kind, value: Str) !void {
    if (value.len == 0 or value[0] == '-' or value[0] == '@') return d.fail(loc, "invalid C dependency", .{});
    switch (kind) {
        .header, .link => for (value) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, if (kind == .link) "_+.-" else "_+.-/ ", c) == null) return d.fail(loc, "invalid C dependency '{s}'", .{value}),
        .source, .dir => {
            for (value) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "_+.-/ ", c) == null) return d.fail(loc, "invalid C path '{s}'", .{value});
            if (value[0] == '/') return d.fail(loc, "C path '{s}' must be relative to flint.toml", .{value});
            var parts = std.mem.splitScalar(u8, value, '/');
            while (parts.next()) |part| {
                if (part.len == 0) return d.fail(loc, "invalid C path '{s}'", .{value});
                if (eql(u8, part, "..")) return d.fail(loc, "C path '{s}' leaves the project", .{value});
            }
            if (kind == .source and (!std.mem.endsWith(u8, value, ".c") or eql(u8, std.fs.path.basename(value), ".c"))) return d.fail(loc, "C source '{s}' must name a .c file", .{value});
        },
        .define => {
            const name = value[0 .. std.mem.findScalar(u8, value, '=') orelse value.len];
            if (!validIdentifier(name)) return d.fail(loc, "invalid C macro name in '{s}'", .{value});
            for (value) |c| if (c < 0x20 or c > 0x7e) return d.fail(loc, "invalid C macro definition '{s}'", .{value});
        },
    }
}

pub fn validIdentifier(name: Str) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (c != '_' and !std.ascii.isAlphanumeric(c)) return false;
    return true;
}

// Compare manifest paths without touching the filesystem: "./a.c" and
// "a.c" name the same file. Resolution also compares real paths.
pub fn normalPath(a: Allocator, path: Str) !Str {
    var parts: std.ArrayList(Str) = .empty;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| if (!eql(u8, part, ".")) try parts.append(a, part);
    return if (parts.items.len == 0) "." else std.mem.join(a, "/", parts.items);
}

fn quoted(d: *m.Diagnostic, loc: m.Loc, rest: Str) !struct { value: Str, rest: Str } {
    if (rest.len < 2 or (rest[0] != '"' and rest[0] != '\'')) return d.fail(loc, "expected quoted string", .{});
    const end = std.mem.findScalarPos(u8, rest, 1, rest[0]) orelse return d.fail(loc, "unterminated string", .{});
    return .{ .value = rest[1..end], .rest = rest[end + 1 ..] };
}

fn scalarValue(d: *m.Diagnostic, loc: m.Loc, rest: Str) !Str {
    const q = try quoted(d, loc, rest);
    const tail = std.mem.trimStart(u8, q.rest, " \t");
    if (tail.len != 0 and tail[0] != '#') return d.fail(loc, "unexpected text after value", .{});
    return q.value;
}

// Arrays may span lines, contain comments and end with a trailing comma.
// Strings stay literal: neither quote style processes escapes.
fn strings(d: *m.Diagnostic, loc: *m.Loc, input: Str, lines: *std.mem.SplitIterator(u8, .scalar), kind: Kind) ![]const Str {
    if (input.len == 0 or input[0] != '[') return d.fail(loc.*, "expected array of strings", .{});
    const start = loc.*;
    var rest = input[1..];
    var values: std.ArrayList(Str) = .empty;
    var expect_value = true;
    while (true) {
        rest = std.mem.trimStart(u8, rest, " \t\r");
        if (rest.len == 0 or rest[0] == '#') {
            rest = lines.next() orelse return d.fail(start, "unterminated array", .{});
            loc.line += 1;
            continue;
        }
        switch (rest[0]) {
            ']' => break,
            ',' => {
                if (expect_value) return d.fail(loc.*, "expected quoted string", .{});
                expect_value = true;
                rest = rest[1..];
            },
            '"', '\'' => {
                if (!expect_value) return d.fail(loc.*, "expected ',' or ']'", .{});
                const q = try quoted(d, loc.*, rest);
                try validValue(d, loc.*, kind, q.value);
                try values.append(d.allocator, q.value);
                expect_value = false;
                rest = q.rest;
            },
            else => return if (expect_value) d.fail(loc.*, "expected quoted string", .{}) else d.fail(loc.*, "expected ',' or ']'", .{}),
        }
    }
    const tail = std.mem.trim(u8, rest[1..], " \t\r");
    if (tail.len != 0 and tail[0] != '#') return d.fail(loc.*, "unexpected text after array", .{});
    return values.items;
}

fn checkRecipe(d: *m.Diagnostic, fields: Fields, sources: []const Str, defines: []const Str) !void {
    for (sources, 0..) |source, i| for (sources[0..i]) |earlier| {
        if (eql(u8, try normalPath(d.allocator, source), try normalPath(d.allocator, earlier))) return d.fail(fields.sources.?, "duplicate C source '{s}'", .{source});
    };
    for (defines, 0..) |define, i| for (defines[0..i]) |earlier| {
        const name = define[0 .. std.mem.findScalar(u8, define, '=') orelse define.len];
        if (eql(u8, name, earlier[0 .. std.mem.findScalar(u8, earlier, '=') orelse earlier.len])) return d.fail(fields.defines.?, "duplicate C macro '{s}'", .{name});
    };
}

pub fn validProjectName(value: Str) bool {
    if (value.len == 0 or !std.ascii.isAlphanumeric(value[0])) return false;
    for (value) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return true;
}

pub fn parseManifest(d: *m.Diagnostic, text: Str) !Manifest {
    var name: ?Str = null;
    var version = false;
    var libs: std.ArrayList(CSection) = .empty;
    // Keys after [c.name.bundled] belong to the bundle until the next section.
    var current: ?usize = null;
    var in_bundle = false;
    var in_lint = false;
    var seen_lint = false;
    var lint: std.ArrayList(LintSetting) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var loc = m.Loc{ .path = "flint.toml", .line = 1, .column = 1 };
    while (lines.next()) |raw| : (loc.line += 1) {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            const end = std.mem.findScalar(u8, line, ']') orelse return d.fail(loc, "unterminated section", .{});
            const tail = std.mem.trimStart(u8, line[end + 1 ..], " \t");
            if (eql(u8, line[0 .. end + 1], "[lint]") and (tail.len == 0 or tail[0] == '#')) {
                if (seen_lint) return d.fail(loc, "duplicate [lint]", .{});
                seen_lint = true;
                in_lint = true;
                current = null;
                continue;
            }
            in_lint = false;
            if (!std.mem.startsWith(u8, line, "[c.") or end <= 3 or (tail.len != 0 and tail[0] != '#')) return d.fail(loc, "expected [c.name]", .{});
            const full = line[3..end];
            const bundle = std.mem.endsWith(u8, full, ".bundled");
            const id = if (bundle) full[0 .. full.len - ".bundled".len] else full;
            if (id.len == 0) return d.fail(loc, "expected [c.name]", .{});
            for (id, 0..) |c, i| if (c != '_' and !std.ascii.isAlphabetic(c) and !(i > 0 and std.ascii.isDigit(c))) return d.fail(loc, "invalid C module name", .{});
            if (bundle) {
                const index = for (libs.items, 0..) |lib, i| {
                    if (eql(u8, lib.name, id)) break i;
                } else return d.fail(loc, "[c.{s}.bundled] requires a preceding [c.{s}]", .{ id, id });
                if (libs.items[index].bundled != null) return d.fail(loc, "duplicate [c.{s}.bundled]", .{id});
                libs.items[index].bundled = .{ .loc = loc };
                current = index;
                in_bundle = true;
                continue;
            }
            for (libs.items) |lib| if (eql(u8, lib.name, id)) return d.fail(loc, "duplicate [c.{s}]", .{id});
            current = libs.items.len;
            try libs.append(d.allocator, .{ .name = id, .loc = loc });
            in_bundle = false;
            continue;
        }
        const eq = std.mem.findScalar(u8, line, '=') orelse return d.fail(loc, "expected key = \"value\"", .{});
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const rest = std.mem.trimStart(u8, line[eq + 1 ..], " \t");
        if (in_lint) {
            try lint.append(d.allocator, .{ .loc = loc, .key = key, .value = try scalarValue(d, loc, rest) });
            continue;
        }
        if (current) |index| {
            const lib = &libs.items[index];
            const key_loc = loc;
            if (in_bundle) {
                const b = &lib.bundled.?;
                inline for (.{ .{ "sources", Kind.source }, .{ "include_dirs", Kind.dir }, .{ "defines", Kind.define }, .{ "link", Kind.link } }) |field| {
                    if (eql(u8, key, field[0]) and @field(b.fields, field[0]) == null) {
                        @field(b.fields, field[0]) = key_loc;
                        @field(b, field[0]) = try strings(d, &loc, rest, &lines, field[1]);
                        break;
                    }
                } else return d.fail(loc, "unknown or duplicate key '{s}'", .{key});
                continue;
            }
            inline for (.{ .{ "headers", Kind.header }, .{ "sources", Kind.source }, .{ "include_dirs", Kind.dir }, .{ "defines", Kind.define }, .{ "link", Kind.link } }) |field| {
                if (eql(u8, key, field[0]) and @field(lib.fields, field[0]) == null) {
                    @field(lib.fields, field[0]) = key_loc;
                    @field(lib, field[0]) = try strings(d, &loc, rest, &lines, field[1]);
                    if (field[1] == .header and lib.headers.len == 0) return d.fail(key_loc, "expected at least one C header", .{});
                    break;
                }
            } else if (eql(u8, key, "pkg_config") and lib.fields.pkg_config == null) {
                lib.fields.pkg_config = loc;
                const value = try scalarValue(d, loc, rest);
                try validValue(d, loc, .link, value);
                lib.pkg_config = value;
            } else if (eql(u8, key, "min_version") and lib.fields.min_version == null) {
                lib.fields.min_version = loc;
                const value = try scalarValue(d, loc, rest);
                if (value.len == 0 or !std.ascii.isAlphanumeric(value[0])) return d.fail(loc, "invalid min_version '{s}'", .{value});
                for (value) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "._+~-", c) == null) return d.fail(loc, "invalid min_version '{s}'", .{value});
                lib.min_version = value;
            } else if (eql(u8, key, "provider") and lib.fields.provider == null) {
                lib.fields.provider = loc;
                const value = try scalarValue(d, loc, rest);
                lib.provider = std.meta.stringToEnum(Provider, value) orelse return d.fail(loc, "provider must be \"system\" or \"bundled\"", .{});
            } else return d.fail(loc, "unknown or duplicate key '{s}'", .{key});
            continue;
        }
        const value = try scalarValue(d, loc, rest);
        if (eql(u8, key, "name") and name == null) {
            if (!validProjectName(value)) return d.fail(loc, "invalid project name", .{});
            name = value;
        } else if (eql(u8, key, "version") and !version) {
            version = true;
        } else return d.fail(loc, "unknown or duplicate key '{s}'", .{key});
    }
    for (libs.items) |lib| {
        if (lib.headers.len == 0) return d.fail(lib.loc, "missing headers for [c.{s}]", .{lib.name});
        if (lib.min_version != null and lib.pkg_config == null) return d.fail(lib.fields.min_version.?, "min_version requires pkg_config in [c.{s}]", .{lib.name});
        try checkRecipe(d, lib.fields, lib.sources, lib.defines);
        const b = lib.bundled orelse {
            if (lib.provider != null) return d.fail(lib.fields.provider.?, "provider requires [c.{s}.bundled]", .{lib.name});
            continue;
        };
        if (lib.fields.sources) |at| return d.fail(at, "sources belong in [c.{s}.bundled] for a replaceable module", .{lib.name});
        if (lib.fields.include_dirs) |at| return d.fail(at, "include_dirs belong in [c.{s}.bundled] for a replaceable module", .{lib.name});
        if (b.sources.len == 0 and b.include_dirs.len == 0) return d.fail(b.loc, "[c.{s}.bundled] requires sources or include_dirs", .{lib.name});
        try checkRecipe(d, b.fields, b.sources, b.defines);
    }
    return .{ .name = name orelse return d.fail(loc, "missing project name", .{}), .libraries = libs.items, .lint = lint.items };
}

test "manifest names cannot escape the output directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d = m.Diagnostic{ .allocator = arena.allocator() };
    try std.testing.expectEqualStrings("two-modules", (try parseManifest(&d, "# project\nname='two-modules' # comment\nversion=\"0.1.0\"")).name);
    for ([_]Str{ "name='../other'", "name=''", "name='a'\nname='b'", "name='x' extra" }) |bad| try std.testing.expectError(error.InvalidProgram, parseManifest(&d, bad));
}

test "only configured C modules and their wrappers resolve" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    var syntax: Syntax = .{};
    defer syntax.deinit();
    var s = Snapshot{ .manifest = "name='demo'\n[c.sqlite] # database\nheaders=['sqlite3.h']\nlink=['sqlite3']\n[c.math]\nheaders=['math.h', 'stdint.h',]\nlink=[]", .files = &.{.{ .path = "src/main.fl", .text = "import flint/result\nimport c/math\nimport c/sqlite\npub fn main() -> Int { 0 }" }} };
    try std.testing.expectEqual(1, (try s.resolve(a, std.testing.io, &d, &syntax, (try parseManifest(&d, s.manifest)).libraries)).len);
    s.manifest = "name='demo'";
    try std.testing.expectError(error.InvalidProgram, s.resolve(a, std.testing.io, &d, &syntax, &.{}));
    try std.testing.expect(std.mem.endsWith(u8, d.message, "unknown module 'c/math'"));
    for ([_]Str{ "headers=[]", "link=[]", "headers='math.h'", "headers=['@args']", "headers=['a']\n[c.math]\nheaders=['b']", "headers=['a']\nlink=[]\nlink=[]" }) |bad| {
        try std.testing.expectError(error.InvalidProgram, parseManifest(&d, try std.mem.concat(a, u8, &.{ "name='x'\n[c.math]\n", bad })));
    }
}

test "source paths must name importable modules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const disk = Snapshot{ .manifest = "name='demo'", .files = &.{} };
    for ([_]Str{ "src/main.fl", "src/shop/price_2.fl" }) |path| {
        _ = try disk.withOverlay(a, .{ .path = path, .text = "fn f() { 1 }" });
        _ = try parseSource(a, &d, path, "fn f() { 1 }");
    }
    // An empty name collides with builtins, a dot with qualified names, and
    // 0closures with the compiler's dispatch module.
    for ([_]Str{ "src/.fl", "src/foo.test.fl", "src/0closures.fl", "src/Main.fl", "src/_x.fl", "src/a-b.fl", "src/shop/.fl", "src/../main.fl" }) |path| {
        try std.testing.expectError(error.InvalidPath, disk.withOverlay(a, .{ .path = path, .text = "fn f() { 1 }" }));
        try std.testing.expectError(error.InvalidProgram, parseSource(a, &d, path, "fn f() { 1 }"));
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}:1:1: invalid module name '{s}'", .{ path, path[4 .. path.len - 3] }), d.message);
    }
}

test "an overlay can supply a missing module without changing the disk revision" {
    var syntax: Syntax = .{};
    defer syntax.deinit();
    const disk = Snapshot{ .manifest = "name='demo'", .files = &.{.{ .path = "src/main.fl", .text = "import amount\npub fn main() -> Int { amount.get() }" }} };
    for ([_]bool{ false, true, false }, [_]usize{ 1, 1, 0 }) |editing, count| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var d = m.Diagnostic{ .allocator = a };
        const current = if (editing) try disk.withOverlay(a, .{ .path = "src/amount.fl", .text = "pub fn get() -> Int { 5 }" }) else disk;
        const result = current.resolve(a, std.testing.io, &d, &syntax, &.{});
        if (editing) {
            try std.testing.expectEqual(2, (try result).len);
        } else {
            try std.testing.expectError(error.InvalidProgram, result);
            try std.testing.expect(std.mem.endsWith(u8, d.message, "unknown module 'amount'"));
        }
        try std.testing.expectEqual(count, syntax.parsed);
    }
}

test "C recipes span lines and keep order, repetitions and their bundle" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d = m.Diagnostic{ .allocator = arena.allocator() };
    const manifest = try parseManifest(&d,
        \\name = "demo"
        \\[c.codec]
        \\headers = ["codec.h"]
        \\sources = [
        \\    "native/encode.c", # comment with ] and "quotes"
        \\    'native/decode.c',
        \\]
        \\link = ["m", "z", "m"]
        \\[c.sqlite]
        \\headers = ["sqlite3.h"]
        \\pkg_config = "sqlite3"
        \\min_version = "3.35.0"
        \\provider = "bundled"
        \\[c.sqlite.bundled]
        \\sources = ["vendor/sqlite3.c"]
        \\defines = ["SQLITE_THREADSAFE=1", "SQLITE_OMIT_LOAD_EXTENSION"]
        \\[c.legacy]
        \\headers = ["math.h"]
    );
    const libs = manifest.libraries;
    try std.testing.expectEqual(3, libs.len);
    try std.testing.expectEqualStrings("native/decode.c", libs[0].sources[1]);
    try std.testing.expectEqualStrings("m", libs[0].link[2]);
    try std.testing.expectEqual(8, libs[0].fields.link.?.line);
    try std.testing.expectEqual(Provider.bundled, libs[1].provider.?);
    try std.testing.expectEqualStrings("SQLITE_OMIT_LOAD_EXTENSION", libs[1].bundled.?.defines[1]);
    try std.testing.expectEqual(15, libs[1].bundled.?.fields.sources.?.line);
    try std.testing.expect(!libs[0].legacy() and !libs[1].legacy() and libs[2].legacy());
}
