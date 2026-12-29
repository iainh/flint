const std = @import("std");
const m = @import("model.zig");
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

pub const Snapshot = struct {
    manifest: Str,
    files: []const Source,

    // Directory iteration order isn't stable. Sort before assigning IDs so
    // neither the printer nor the object depends on checkout creation order.
    pub fn read(a: Allocator, io: std.Io) !Snapshot {
        const cwd = std.Io.Dir.cwd();
        const manifest = try cwd.readFileAlloc(io, "flint.toml", a, .limited(1024 * 1024));
        var dir = try cwd.openDir(io, "src", .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(a);
        defer walker.deinit();
        var files: std.ArrayList(Source) = .empty;
        while (try walker.next(io)) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.path, ".fl")) continue;
            try files.append(a, .{ .path = try std.fmt.allocPrint(a, "src/{s}", .{e.path}), .text = try dir.readFileAlloc(io, e.path, a, .limited(std.math.maxInt(u32))) });
        }
        std.mem.sort(Source, files.items, {}, Source.less);
        return .{ .manifest = manifest, .files = files.items };
    }

    pub fn same(s: Snapshot, other: Snapshot) bool {
        if (!eql(u8, s.manifest, other.manifest) or s.files.len != other.files.len) return false;
        for (s.files, other.files) |x, y| if (!eql(u8, x.path, y.path) or !eql(u8, x.text, y.text)) return false;
        return true;
    }

    pub fn resolve(s: Snapshot, a: Allocator, d: *m.Diagnostic) ![]const m.Module {
        const modules = try a.alloc(m.Module, s.files.len);
        var ids = std.StringHashMap(usize).init(a);
        for (s.files, 0..) |file, i| {
            const name = file.path[4 .. file.path.len - 3];
            if (std.mem.startsWith(u8, name, "flint/")) return d.fail(.{ .path = file.path, .line = 1, .column = 1 }, "reserved module prefix flint/", .{});
            modules[i] = try parser.parse(a, d, name, file.path, file.text);
            try ids.put(name, i);
        }
        if (!ids.contains("main")) return d.fail(.{ .path = "src/main.fl", .line = 1, .column = 1 }, "missing main module", .{});
        // The active DFS path distinguishes cycles from shared dependencies.
        const states = try a.alloc(State, modules.len);
        @memset(states, .new);
        var path: std.ArrayList(Str) = .empty;
        for (modules, 0..) |_, i| try visit(d, modules, &ids, states, &path, i);
        return modules;
    }
};

const State = enum { new, visiting, done };
fn visit(d: *m.Diagnostic, modules: []const m.Module, ids: *const std.StringHashMap(usize), states: []State, path: *std.ArrayList(Str), i: usize) !void {
    if (states[i] == .done) return;
    states[i] = .visiting;
    try path.append(d.allocator, modules[i].name);
    defer _ = path.pop();
    for (modules[i].imports) |imp| {
        if (eql(u8, imp.name, "flint/io") or eql(u8, imp.name, "flint/int") or eql(u8, imp.name, "flint/string")) continue;
        const id = ids.get(imp.name) orelse return d.fail(imp.loc, "unknown module '{s}'", .{imp.name});
        if (states[id] == .visiting) return d.fail(imp.loc, "import cycle: {s} -> {s}", .{ try std.mem.join(d.allocator, " -> ", path.items), imp.name });
        try visit(d, modules, ids, states, path, id);
    }
    states[i] = .done;
}

// The 0.1 manifest is the flat string subset in DESIGN §3. Reject unsupported
// keys rather than silently ignoring a dependency or build option.
pub fn projectName(d: *m.Diagnostic, text: Str) !Str {
    var name: ?Str = null;
    var version = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var loc = m.Loc{ .path = "flint.toml", .line = 1, .column = 1 };
    while (lines.next()) |raw| : (loc.line += 1) {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.findScalar(u8, line, '=') orelse return d.fail(loc, "expected key = \"value\"", .{});
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const rest = std.mem.trimStart(u8, line[eq + 1 ..], " \t");
        if (rest.len < 2 or (rest[0] != '"' and rest[0] != '\'')) return d.fail(loc, "expected quoted string", .{});
        const end = std.mem.findScalarPos(u8, rest, 1, rest[0]) orelse return d.fail(loc, "unterminated string", .{});
        const tail = std.mem.trimStart(u8, rest[end + 1 ..], " \t");
        if (tail.len != 0 and tail[0] != '#') return d.fail(loc, "unexpected text after value", .{});
        const value = rest[1..end];
        if (eql(u8, key, "name") and name == null) {
            if (value.len == 0 or !std.ascii.isAlphanumeric(value[0])) return d.fail(loc, "invalid project name", .{});
            for (value) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return d.fail(loc, "invalid project name", .{});
            name = value;
        } else if (eql(u8, key, "version") and !version) {
            version = true;
        } else return d.fail(loc, "unknown or duplicate key '{s}'", .{key});
    }
    return name orelse return d.fail(loc, "missing project name", .{});
}

test "manifest names cannot escape the output directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d = m.Diagnostic{ .allocator = arena.allocator() };
    try std.testing.expectEqualStrings("two-modules", try projectName(&d, "# project\nname='two-modules' # comment\nversion=\"0.1.0\""));
    for ([_]Str{ "name='../other'", "name=''", "name='a'\nname='b'", "name='x' extra" }) |bad| try std.testing.expectError(error.InvalidProgram, projectName(&d, bad));
}
