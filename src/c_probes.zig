//! Editor-only shortcut for the host Clang driver. Never persist a shortcut:
//! the portable cache key is still Clang's complete preprocessor transcript.
const std = @import("std");
const Target = @import("target.zig").Target;
const Str = []const u8;
const Id = [32]u8;
const Allocator = std.mem.Allocator;
const cwd = std.Io.Dir.cwd();
const starts = std.mem.startsWith;
const eql = std.mem.eql;

// Bound retained state independently of the number of manifest edits.
pub const Probes = struct {
    slots: [8]?Entry = @splat(null),

    pub fn deinit(self: *Probes) void {
        for (&self.slots) |*slot| if (slot.*) |*entry| entry.deinit();
    }
};

// As in link_cache, don't assume a wrapper's flags or dependencies are
// determined by its argv. Decline non-system drivers and flag overrides.
pub fn recipe(a: Allocator, io: std.Io, target: Target, headers: []const Str) !Id {
    if (target != Target.host) return error.CustomDriver;
    for ([_][:0]const u8{ "CCC_OVERRIDE_OPTIONS", "CLANG_CONFIG_FILE_SYSTEM_DIR", "CLANG_CONFIG_FILE_USER_DIR", "LD_PRELOAD", "LD_LIBRARY_PATH", "LD_AUDIT", "CPATH", "C_INCLUDE_PATH", "GCC_EXEC_PREFIX", "COMPILER_PATH" }) |name|
        if (std.c.getenv(name) != null) return error.CustomEnvironment;
    var h = std.crypto.hash.Blake3.init(.{});
    for (headers) |header| {
        h.update(header);
        h.update("\x00");
    }
    const path = std.mem.span(std.c.getenv("PATH") orelse return error.CustomDriver);
    h.update(path);
    h.update("\x00");
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        const candidate = try std.fs.path.join(a, &.{ dir, "clang" });
        cwd.access(io, candidate, .{ .execute = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (!eql(u8, dir, "/usr/bin") and !eql(u8, dir, "/bin")) return error.CustomDriver;
        const real = try cwd.realPathFileAlloc(io, candidate, a);
        if (!starts(u8, real, "/usr/lib/llvm-") or !std.mem.endsWith(u8, real, "/bin/clang")) return error.CustomDriver;
        // Decline configured drivers even if a default config appeared
        // since the last -v. The driver also searches beside its executable.
        const home = std.mem.span(std.c.getenv("HOME") orelse return error.CustomEnvironment);
        for ([_]Str{ "/etc/clang", try std.fs.path.join(a, &.{ home, ".config/clang" }) }) |config|
            if (try Stamp.read(io, config) != null) return error.CustomDriver;
        const bin = try cwd.statFile(io, std.fs.path.dirname(real).?, .{});
        h.update(std.mem.asBytes(&bin.ctime.nanoseconds));
        h.update(real);
        const stat = try cwd.statFile(io, real, .{});
        h.update(std.mem.asBytes(&stat.inode));
        h.update(std.mem.asBytes(&stat.ctime.nanoseconds));
        var id: Id = undefined;
        h.final(&id);
        return id;
    }
    return error.CustomDriver;
}

const Stamp = struct {
    inode: std.Io.File.INode,
    changed: i96,
    size: u64,

    fn read(io: std.Io, path: Str) !?Stamp {
        const s = cwd.statFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        if (s.kind != .file and s.kind != .directory) return error.Unsupported;
        return .{ .inode = s.inode, .changed = s.ctime.nanoseconds, .size = s.size };
    }
};

const Input = struct { path: Str, stamp: ?Stamp, contents: ?Str };

pub const Entry = struct {
    arena: std.heap.ArenaAllocator,
    inputs: []const Input,
    driver: Id,
    key: Id,

    pub fn deinit(self: *Entry) void {
        self.arena.deinit();
    }

    pub fn valid(self: *const Entry, a: Allocator, io: std.Io, driver: Id) bool {
        if (!eql(u8, &driver, &self.driver)) return false;
        for (self.inputs) |input| {
            if (!std.meta.eql(input.stamp, Stamp.read(io, input.path) catch return false)) return false;
            // A same-size rewrite can fit in one filesystem clock tick.
            if (input.contents) |expected| {
                const buf = a.alloc(u8, expected.len + 1) catch return false;
                if (!eql(u8, expected, cwd.readFile(io, input.path, buf) catch return false)) return false;
            }
        }
        return true;
    }
};

const Search = struct {
    a: Allocator,
    dirs: std.ArrayList(Str) = .empty,
    paths: std.StringHashMapUnmanaged(?Str) = .empty,

    fn add(self: *Search, path: Str) !void {
        if (self.paths.count() >= 512) return error.TooLarge;
        _ = try self.paths.getOrPutValue(self.a, path, null);
    }

    // Record every candidate, even ones in nonexistent directories or
    // skipped branches. A missing file may appear without its parent changing
    // (nested paths and dangling symlinks), so test the path itself.
    fn candidates(self: *Search, local: ?Str, name: Str) !void {
        if (name.len == 0 or name.len > 1024 or std.mem.findScalar(u8, name, '\\') != null) return error.Unsupported;
        if (std.fs.path.isAbsolute(name)) return self.add(name);
        if (local) |dir| try self.add(try std.fs.path.join(self.a, &.{ dir, name }));
        for (self.dirs.items) |dir| try self.add(try std.fs.path.join(self.a, &.{ dir, name }));
    }

    fn literal(self: *Search, dir: Str, arg: Str) !void {
        const text = std.mem.trimStart(u8, arg, " \t");
        if (text.len == 0 or (text[0] != '"' and text[0] != '<')) return error.Unsupported;
        const quote = text[0] == '"';
        const end = std.mem.findScalarPos(u8, text, 1, if (quote) '"' else '>') orelse return error.Unsupported;
        try self.candidates(if (quote) dir else null, text[1..end]);
    }

    // This is a whitelist, not a C preprocessor. Refuse computed includes,
    // token pasting, alternate directive spellings and split identifiers.
    fn scan(self: *Search, path: Str, bytes: Str) !void {
        const dir = std.fs.path.dirname(path) orelse ".";
        for ([_]Str{ "??", "%:", "##", "_Pragma", "__has_embed", "__TIMESTAMP__", "__TIME__", "__DATE__" }) |token|
            if (std.mem.find(u8, bytes, token) != null) return error.Unsupported;
        var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
        while (lines.next()) |line| {
            const trimmed = std.mem.trimEnd(u8, line, " \t\x0b\x0c");
            if (std.mem.endsWith(u8, trimmed, "\\") and !std.mem.endsWith(u8, trimmed, " \\")) return error.Unsupported;
            var hashes = std.mem.splitScalar(u8, line, '#');
            _ = hashes.next();
            while (hashes.next()) |part| {
                const directive = std.mem.trimStart(u8, part, " \t");
                if (starts(u8, directive, "include_next")) {
                    try self.literal(dir, directive[12..]);
                } else if (starts(u8, directive, "include")) {
                    try self.literal(dir, directive[7..]);
                } else if (directive.len == 0 or !std.ascii.isAlphanumeric(directive[0]) or
                    starts(u8, directive, "import") or starts(u8, directive, "embed") or
                    (starts(u8, directive, "pragma") and !eql(u8, directive, "pragma once"))) return error.Unsupported;
            }
            var rest = line;
            while (std.mem.find(u8, rest, "__has_include")) |i| {
                const condition = std.mem.trimStart(u8, line, " \t");
                if (!starts(u8, condition, "#if ") and !starts(u8, condition, "#elif ")) return error.Unsupported;
                rest = rest[i + "__has_include".len ..];
                if (starts(u8, rest, "_next")) rest = rest[5..];
                rest = std.mem.trimStart(u8, rest, " \t");
                if (!starts(u8, rest, "(")) return error.Unsupported;
                rest = rest[1..];
                try self.literal(dir, rest);
            }
        }
    }
};

pub fn capture(a: Allocator, io: std.Io, driver: Id, headers: []const Str, pp: std.process.RunResult, key: Id) !Entry {
    var search = Search{ .a = a };
    var lines = std.mem.tokenizeScalar(u8, pp.stderr, '\n');
    var inside = false;
    while (lines.next()) |line| {
        const ignored = "ignoring nonexistent directory \"";
        if (starts(u8, line, "Configuration file:") or starts(u8, line, "ignoring duplicate directory")) return error.Unsupported;
        if (starts(u8, line, ignored) and std.mem.endsWith(u8, line, "\"")) try search.dirs.append(a, line[ignored.len .. line.len - 1]);
        if (eql(u8, line, "End of search list.")) break;
        if (inside) {
            // -I. lists the working directory, which Clang reports as ".".
            if (!starts(u8, line, " /") and !eql(u8, line, " .")) return error.Unsupported;
            try search.dirs.append(a, line[1..]);
        }
        if (eql(u8, line, "#include <...> search starts here:")) inside = true;
    } else return error.Unsupported;
    if (!inside or search.dirs.items.len > 32) return error.Unsupported;
    for (headers) |header| try search.candidates(".", header);
    for (search.dirs.items) |dir| try search.add(dir);
    try search.add(".");
    try search.add(comptime "/usr/lib/gcc/" ++ Target.host.name());
    var total: usize = 0;
    lines = std.mem.tokenizeScalar(u8, pp.stdout, '\n');
    while (lines.next()) |line| {
        if (!starts(u8, line, "# 1 \"")) continue;
        const end = std.mem.findScalarPos(u8, line, 5, '"') orelse return error.Unsupported;
        // Only flag 1 enters a header. Returns to <built-in> and the
        // /dev/null translation unit aren't filesystem dependencies.
        if (!starts(u8, line[end + 1 ..], " 1")) continue;
        const path = line[5..end];
        const contents = search.paths.get(path) orelse return error.Unsupported;
        if (contents != null) continue;
        if ((try cwd.statFile(io, path, .{})).kind != .file) return error.Unsupported;
        const bytes = try cwd.readFileAlloc(io, path, a, .limited(2 * 1024 * 1024 - total));
        total += bytes.len;
        search.paths.getPtr(path).?.* = bytes;
        try search.scan(path, bytes);
    }
    if (total == 0) return error.Unsupported;
    var arena = std.heap.ArenaAllocator.init(if (@import("builtin").is_test) std.testing.allocator else std.heap.smp_allocator);
    errdefer arena.deinit();
    const keep = arena.allocator();
    const inputs = try keep.alloc(Input, search.paths.count());
    var it = search.paths.iterator();
    for (inputs) |*input| {
        const item = it.next().?;
        input.* = .{
            .path = try keep.dupe(u8, item.key_ptr.*),
            .stamp = try Stamp.read(io, item.key_ptr.*),
            .contents = if (item.value_ptr.*) |bytes| try keep.dupe(u8, bytes) else null,
        };
    }
    return .{ .arena = arena, .inputs = inputs, .driver = driver, .key = key };
}

test "computed, pasted and alternate include probes require Clang" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var search = Search{ .a = arena.allocator() };
    for ([_]Str{
        "#include HEADER",
        "#if __has_include(OPTIONAL)",
        "#define PROBE __has_include(\"file.h\")",
        "#define PROBE __has_ ## include",
        "%:include <file.h>",
        "#inc\\\nlude <file.h>",
        "#/**/include <file.h>",
    }) |source| try std.testing.expectError(error.Unsupported, search.scan("api.h", source));
}
