//! DESIGN §13: a cached object says nothing about the current executable.
//! Match the link recipe, system inputs and *published* bytes independently.
//! Like the Core cache, this assumes a trusted project build directory.
const std = @import("std");
const Cache = @import("cache.zig").Cache;
const Snapshot = @import("project.zig").Snapshot;
const Hash = std.crypto.hash.Blake3;
const Str = []const u8;
const File = std.Io.File;
const cwd = std.Io.Dir.cwd();

fn field(h: *Hash, bytes: Str) void {
    h.update(std.mem.asBytes(&bytes.len));
    h.update(bytes);
}

// Tool installations are versioned by filesystem identity and change time.
// Unlike mtime, ctime also changes when a file's timestamps are restored.
fn stamp(h: *Hash, io: std.Io, path: Str) !void {
    const s = try cwd.statFile(io, path, .{});
    field(h, path);
    h.update(std.mem.asBytes(&s.inode));
    h.update(std.mem.asBytes(&s.ctime.nanoseconds));
}

fn systemTool(a: std.mem.Allocator, io: std.Io, path: Str, tool: Str) !Str {
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        const candidate = try std.fs.path.join(a, &.{ dir, tool });
        cwd.access(io, candidate, .{ .execute = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        // A wrapper can read arbitrary files or change flags between builds.
        if (!std.mem.eql(u8, dir, "/usr/bin") and !std.mem.eql(u8, dir, "/bin")) return error.CustomDriver;
        return cwd.realPathFileAlloc(io, candidate, a);
    }
    return error.UnknownTool;
}

pub const Link = struct {
    a: std.mem.Allocator,
    cache: *Cache,
    key: Str,
    inputs: [32]u8,
    outputs: []const Str,

    pub fn init(a: std.mem.Allocator, cache: *Cache, snapshot: Snapshot, parts: []const Str, outputs: []const Str, library: bool) !Link {
        const io = cache.io;
        var h = Hash.init(.{});
        // GCC's Environment Variables manual: these override the built-in
        // searches, or add dependencies that the system depfiles can't model.
        for ([_][:0]const u8{ "LIBRARY_PATH", "GCC_EXEC_PREFIX", "COMPILER_PATH", "LD_PRELOAD", "LD_LIBRARY_PATH", "LD_AUDIT", "LD_RUN_PATH", "CPATH", "C_INCLUDE_PATH", "DEPENDENCIES_OUTPUT", "GCC_SPECS", "SOURCE_DATE_EPOCH", "LDEMULATION", "GNUTARGET" }) |name|
            if (std.c.getenv(name)) |_| return error.CustomEnvironment;
        const path = std.mem.span(std.c.getenv("PATH") orelse return error.UnknownTool);
        field(&h, path);
        // Only enable depfiles for the known GNU driver layout. Other
        // distributions and alternative linkers keep their original commands.
        const cc = try systemTool(a, io, path, "cc");
        const triple = comptime @import("target.zig").Target.host.name();
        const prefix = "/usr/bin/" ++ triple ++ "-gcc-";
        if (!std.mem.startsWith(u8, cc, prefix)) return error.CustomDriver;
        const version = cc[prefix.len..];
        if (try std.fmt.parseInt(u16, version, 10) < 12) return error.CustomDriver;
        const ld = try systemTool(a, io, path, "ld");
        if (!std.mem.eql(u8, ld, "/usr/bin/" ++ triple ++ "-ld.bfd")) return error.CustomDriver;
        try stamp(&h, io, cc);
        try stamp(&h, io, ld);
        try stamp(&h, io, "/proc/self/exe");
        const gcc = try std.fs.path.join(a, &.{ "/usr/libexec/gcc/" ++ triple, version });
        for ([_]Str{ "collect2", "liblto_plugin.so", "cc1" }) |tool| try stamp(&h, io, try std.fs.path.join(a, &.{ gcc, tool }));
        if (library) for ([_]Str{ "ar", "objcopy", "as" }) |tool| try stamp(&h, io, try systemTool(a, io, path, tool));
        for ([_]Str{ gcc, "/usr/lib", "/usr/lib/" ++ triple, "/usr/local/lib", "/usr/include", "/usr/local/include" }) |dir| try stamp(&h, io, dir);
        field(&h, snapshot.manifest);
        for (snapshot.files) |file| {
            field(&h, file.path);
            field(&h, file.text);
        }
        for (parts) |part| field(&h, part);
        for (outputs) |output| field(&h, output);
        var inputs: [32]u8 = undefined;
        h.final(&inputs);
        return .{ .a = a, .cache = cache, .key = if (library) "library-link-v1" else "executable-link-v1", .inputs = inputs, .outputs = outputs };
    }

    fn digest(self: Link, deps: Str, first: File, paths: []const Str) ![32]u8 {
        const io = self.cache.io;
        var h = Hash.init(.{});
        // GNU ld --dependency-file and GCC -MD list actual startup objects,
        // linker scripts, libraries and adapter headers. Track their search
        // directories too, so installing an alternative invalidates the hit.
        var lines = std.mem.tokenizeScalar(u8, deps, '\n');
        while (lines.next()) |path| {
            try stamp(&h, io, path);
            try stamp(&h, io, std.fs.path.dirname(path) orelse return error.BadDependency);
        }
        for (paths, 0..) |path, i| {
            const file = if (i == 0) first else try cwd.openFile(io, path, .{ .follow_symlinks = false });
            defer if (i != 0) file.close(io);
            const s = try file.stat(io);
            if (s.kind != .file) return error.InvalidOutput;
            h.update(std.mem.asBytes(&s.inode));
            h.update(std.mem.asBytes(&s.permissions));
            h.update(std.mem.asBytes(&s.size));
            var buffer: [16384]u8 = undefined;
            var offset: u64 = 0;
            while (offset < s.size) {
                const n = try file.readPositionalAll(io, buffer[0..@min(buffer.len, s.size - offset)], offset);
                if (n == 0) return error.InvalidOutput;
                h.update(buffer[0..n]);
                offset += n;
            }
        }
        var result: [32]u8 = undefined;
        h.final(&result);
        return result;
    }

    pub fn reuse(self: Link, snapshot: Snapshot, optional_header: bool) !File {
        const io = self.cache.io;
        const entry = self.cache.get(self.a, self.key) orelse return error.Miss;
        // A source edit can miss before taking the lock or reading any old
        // outputs. The cache checksum binds both digests to the depfile list.
        if (entry.len <= 64 or !std.mem.eql(u8, &self.inputs, entry[0..32])) return error.Miss;
        const lock = try cwd.openFile(io, "build/.lock", .{ .lock = .exclusive, .mode = .read_write });
        defer lock.close(io);
        // Opening a FIFO for reading could block waiting for a writer.
        var outputs = self.outputs;
        for (outputs, 0..) |path, i| {
            const s = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |err| {
                // A late --header request must miss a two-file digest. Once
                // generated, the header participates even without the flag.
                if (err != error.FileNotFound or !optional_header or i != 2) return err;
                outputs = outputs[0..2];
                break;
            };
            if (s.kind != .file) return error.InvalidOutput;
        }
        // Pin before hashing. run must exec the verified inode even when a
        // concurrent publisher replaces its name immediately after unlock.
        const pin = try cwd.openFile(io, self.outputs[0], .{ .follow_symlinks = false });
        errdefer pin.close(io);
        const current = try self.digest(entry[64..], pin, outputs);
        if (!std.mem.eql(u8, &current, entry[32..64])) return error.Miss;
        if (!snapshot.same(try Snapshot.read(self.a, io))) return error.SourcesChangedDuringBuild;
        return pin;
    }

    pub fn remember(self: Link, staged: []const Str, depfiles: []const Str) !void {
        const io = self.cache.io;
        var entry: std.ArrayList(u8) = .empty;
        try entry.resize(self.a, 64);
        entry.items[0..32].* = self.inputs;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (depfiles) |depfile| {
            const data = try cwd.readFileAlloc(io, depfile, self.a, .limited(1024 * 1024));
            // Only the first Make rule matters. Relative inputs are the
            // private staging files whose contents went into the key.
            var words = std.mem.tokenizeAny(u8, data[0 .. std.mem.find(u8, data, "\n\n") orelse data.len], " \t\n\\");
            _ = words.next() orelse return error.BadDependency;
            const before = entry.items.len;
            while (words.next()) |path| {
                if (std.mem.startsWith(u8, path, "build/.flint-")) continue;
                if (!std.fs.path.isAbsolute(path)) return error.BadDependency;
                if ((try seen.getOrPut(self.a, path)).found_existing) continue;
                try entry.appendSlice(self.a, path);
                try entry.append(self.a, '\n');
            }
            if (entry.items.len == before) return error.BadDependency;
        }
        const first = try cwd.openFile(io, staged[0], .{});
        defer first.close(io);
        entry.items[32..64].* = try self.digest(entry.items[64..], first, staged);
        self.cache.put(self.key, entry.items);
    }
};
