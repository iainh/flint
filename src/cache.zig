//! DESIGN §13: callers encode query dependencies and validate them on reuse.
//! This layer owns opaque bytes. A key must identify the same computation
//! across processes; a resident hit does not consult the filesystem.
const std = @import("std");
const builtin = @import("builtin");
const Target = @import("target.zig").Target;
const Allocator = std.mem.Allocator;
const Hash = std.crypto.hash.Blake3;
const Id = [32]u8;
const storage = if (builtin.is_test) std.testing.allocator else std.heap.smp_allocator;
const directory = "build/.flint-cache/";
pub const magic = "FLINT\x01";
const header = magic.len + @sizeOf(Id);
const max_bytes = 32 * 1024 * 1024;
// Allow large projects with many small functions to fit under the byte cap.
const max_entries = 32768;

// Bump the compiler namespace when the meaning of a cached calculation changes.
fn prefixHash(target: Target) Hash {
    var h = Hash.init(.{});
    h.update(magic ++ "flint-0.6\x00");
    h.update(target.abiId());
    h.update("\x00" ++ builtin.zig_version_string ++ "\x00");
    h.update(@embedFile("rt.h") ++ "\x00");
    return h;
}

fn identify(cache: *const Cache, key: []const u8) Id {
    var h = if (cache.target == Target.host) cache.host_prefix else prefixHash(cache.target);
    h.update(key);
    var id: Id = undefined;
    h.final(&id);
    return id;
}

// Bind the value to its filename so swapping two complete records also
// causes a miss. This detects corruption, not malicious project inputs.
fn checksum(id: Id, data: []const u8) Id {
    var h = Hash.init(.{});
    h.update(&id);
    h.update(data);
    var result: Id = undefined;
    h.final(&result);
    return result;
}

pub const Event = struct { symbol: []const u8, reason: []const u8 };

pub const Cache = struct {
    host_prefix: Hash,
    io: std.Io,
    root: ?std.Io.Dir,
    // ROADMAP §0.6: select before starting workers, for both memory and disk.
    target: Target = Target.host,
    mutex: std.Io.Mutex = .init,
    resident: std.AutoHashMapUnmanaged(Id, []const u8) = .empty,
    size: usize = 0,
    c_probes: @import("cimport.zig").Probes = .{},
    editor_core: ?@import("resident_core.zig").Snapshot = null,

    arena: ?Allocator = null,
    checks: std.ArrayList(Event) = .empty,
    generations: std.ArrayList(Event) = .empty,
    bytes_written: usize = 0,

    pub fn init(io: std.Io, disk: bool) Cache {
        return .{ .host_prefix = prefixHash(Target.host), .io = io, .root = if (disk) .cwd() else null };
    }

    pub fn deinit(self: *Cache) void {
        self.c_probes.deinit();
        if (self.editor_core) |*snapshot| snapshot.arena.deinit();
        self.clear();
        self.resident.deinit(storage);
    }

    // Only the event lists and their strings live in the build arena.
    // Call begin before starting workers and inspect events after joining.
    pub fn begin(self: *Cache, a: Allocator) void {
        self.arena = a;
        self.checks = .empty;
        self.generations = .empty;
        self.bytes_written = 0;
    }

    pub fn checked(self: *Cache, symbol: []const u8, reason: []const u8) void {
        self.record(&self.checks, symbol, reason);
    }

    pub fn generated(self: *Cache, symbol: []const u8, reason: []const u8) void {
        self.record(&self.generations, symbol, reason);
    }

    fn record(self: *Cache, events: *std.ArrayList(Event), symbol: []const u8, reason: []const u8) void {
        const a = self.arena orelse return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        events.append(a, .{
            .symbol = a.dupe(u8, symbol) catch return,
            .reason = a.dupe(u8, reason) catch return,
        }) catch return;
    }

    fn clear(self: *Cache) void {
        var it = self.resident.valueIterator();
        while (it.next()) |data| storage.free(data.*);
        self.resident.clearRetainingCapacity();
        self.size = 0;
    }

    // Evict in batches. Limit the map too, since empty results cost no
    // payload bytes. Never lend an entry to a caller across eviction.
    fn remember(self: *Cache, id: Id, data: []const u8) void {
        if (self.resident.fetchRemove(id)) |old| {
            self.size -= old.value.len;
            storage.free(old.value);
        }
        if (self.resident.count() == max_entries or self.size + data.len > max_bytes) self.clear();
        self.resident.ensureUnusedCapacity(storage, 1) catch return;
        const copy = storage.dupe(u8, data) catch return;
        self.resident.putAssumeCapacity(id, copy);
        self.size += copy.len;
    }

    pub fn get(self: *Cache, a: Allocator, key: []const u8) ?[]const u8 {
        const id = identify(self, key);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.resident.get(id)) |data| return a.dupe(u8, data) catch null;
        const root = self.root orelse return null;
        const path = directory.* ++ std.fmt.bytesToHex(id, .lower);
        const bytes = root.readFileAlloc(self.io, &path, storage, .limited(header + max_bytes + 1)) catch return null;
        defer storage.free(bytes);
        if (bytes.len < header or bytes.len > header + max_bytes or !std.mem.startsWith(u8, bytes, magic)) return null;
        const data = bytes[header..];
        if (!std.mem.eql(u8, bytes[magic.len..header], &checksum(id, data))) return null;
        self.remember(id, data);
        return a.dupe(u8, data) catch null;
    }

    pub fn put(self: *Cache, key: []const u8, data: []const u8) void {
        if (data.len > max_bytes) return;
        const id = identify(self, key);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.remember(id, data);
        const root = self.root orelse return;
        const path = directory.* ++ std.fmt.bytesToHex(id, .lower);
        // Zig std.Io.File.Atomic.replace renames a sibling temporary file.
        // An open reader keeps the old inode until it closes its descriptor.
        var file = root.createFileAtomic(self.io, &path, .{ .replace = true, .make_path = true }) catch return;
        defer file.deinit(self.io);
        const prefix = magic.* ++ checksum(id, data);
        file.file.writeStreamingAll(self.io, &prefix) catch return;
        file.file.writeStreamingAll(self.io, data) catch return;
        file.replace(self.io) catch return;
        self.bytes_written += prefix.len + data.len;
    }
};

test "resident results outlive build arenas and returned copies survive replacements" {
    const t = std.testing;
    var editor = Cache.init(t.io, false);
    defer editor.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    editor.begin(a);
    const symbol = try a.dupe(u8, "tax");
    editor.put("\x00key", symbol);
    editor.checked(symbol, "body");
    editor.generated("total", symbol);
    symbol[0] = 'X';
    try t.expectEqualStrings("tax", editor.checks.items[0].symbol);
    try t.expectEqualStrings("tax", editor.generations.items[0].reason);
    try t.expectEqual(0, editor.bytes_written);
    _ = arena.reset(.free_all);
    editor.begin(a);
    try t.expectEqual(0, editor.checks.items.len + editor.generations.items.len);
    const result = editor.get(t.allocator, "\x00key").?;
    defer t.allocator.free(result);
    editor.put("\x00key", "");
    try t.expectEqualStrings("", editor.get(a, "\x00key").?);
    try t.expectEqualStrings("tax", result);
}

test "disk readers see complete replacements and reject damaged or misplaced records" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var writer = Cache.init(t.io, true);
    writer.root = tmp.dir;
    defer writer.deinit();
    var reader = Cache.init(t.io, true);
    reader.root = tmp.dir;
    defer reader.deinit();
    const key = "a/\x00\xff";
    const path = directory.* ++ std.fmt.bytesToHex(identify(&writer, key), .lower);
    writer.put(key, "old");
    try t.expectEqual(header + 3, writer.bytes_written);
    writer.target = .aarch64_linux_musl;
    try t.expect(writer.get(t.allocator, key) == null);
    writer.put(key, "arm");
    writer.target = Target.host;
    const open = try tmp.dir.openFile(t.io, &path, .{});
    defer open.close(t.io);
    writer.put(key, "new\x00");
    var buf: [header + 4]u8 = undefined;
    try t.expectEqual(header + 3, try open.readPositionalAll(t.io, &buf, 0));
    try t.expectEqualStrings("old", buf[header..][0..3]);
    const result = reader.get(t.allocator, key).?;
    defer t.allocator.free(result);
    try t.expectEqualStrings("new\x00", result);

    // Use a fresh instance so resident hits cannot hide disk damage.
    var cold = Cache.init(t.io, true);
    cold.root = tmp.dir;
    defer cold.deinit();
    const other = directory.* ++ std.fmt.bytesToHex(identify(&cold, "b"), .lower);
    try tmp.dir.writeFile(t.io, .{ .sub_path = &other, .data = buf[0 .. header + 3] });
    try t.expect(cold.get(t.allocator, "b") == null);
    for ([_]usize{ magic.len - 1, header }) |i| {
        buf[i] ^= 1;
        try tmp.dir.writeFile(t.io, .{ .sub_path = &path, .data = buf[0 .. header + 3] });
        try t.expect(cold.get(t.allocator, key) == null);
        buf[i] ^= 1;
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = &path, .data = "short" });
    try t.expect(cold.get(t.allocator, key) == null);
    try tmp.dir.deleteFile(t.io, &path);
    try t.expect(cold.get(t.allocator, key) == null);
}
