const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Str = []const u8;
const flint = @import("flint");
const arm = flint.Target.aarch64_linux_musl.name();

// openat(2): O_NOFOLLOW protects only the last component. Keep each parent
// open and resolve just one name at a time, including build itself.
fn child(parent: Dir, io: Io, name: Str, iterate: bool) !?Dir {
    return parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = iterate }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => null,
        else => return err,
    };
}

fn remove(dir: Dir, io: Io, name: Str, comptime prefix: Str) !void {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (stat.kind != .file or (prefix.len == 0 and stat.size != 0)) return;
    // init can adopt a directory that already contains a build tree. Check
    // the expected file format before unlinking even a reserved output name.
    const file = dir.openFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer file.close(io);
    var buf: [prefix.len]u8 = undefined;
    const n = try file.readPositionalAll(io, &buf, 0);
    if (!std.mem.eql(u8, buf[0..n], prefix)) return;
    dir.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

pub fn clean(a: std.mem.Allocator, io: Io, name: []const u8) !void {
    const build = try child(.cwd(), io, "build", false) orelse return;
    defer build.close(io);
    // compiler.publish and exports.publish lock this inode after linking.
    // Leave it and private staging directories in place for concurrent builds.
    const lock = build.openFile(io, ".lock", .{ .mode = .read_write, .follow_symlinks = false, .lock = .exclusive }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (lock) |file| file.close(io);
    if (try child(build, io, ".flint-cache", true)) |cache| {
        defer cache.close(io);
        // Flint writes lowercase IDs. LLD writes llvmcache- plus 40 uppercase
        // hex digits and an empty pruning timestamp. Leave staging files alone.
        var it = cache.iterate();
        while (try it.next(io)) |entry| {
            if (entry.name.len == 64 and std.mem.findNone(u8, entry.name, "0123456789abcdef") == null) {
                try remove(cache, io, entry.name, flint.cacheMagic);
            } else if (std.mem.startsWith(u8, entry.name, "llvmcache-") and entry.name.len == 50 and
                std.mem.findNone(u8, entry.name[10..], "0123456789ABCDEF") == null)
            {
                try remove(cache, io, entry.name, std.elf.MAGIC);
            } else if (std.mem.eql(u8, entry.name, "llvmcache.timestamp")) {
                try remove(cache, io, entry.name, "");
            } else if (std.mem.eql(u8, entry.name, "front-app") or std.mem.eql(u8, entry.name, "front-lib") or
                std.mem.eql(u8, entry.name, "front-core") or std.mem.eql(u8, entry.name, "front-arm-core") or
                std.mem.eql(u8, entry.name, "front-ir"))
            {
                try remove(cache, io, entry.name, "FRONT1\n");
            }
        }
        build.deleteDir(io, ".flint-cache") catch |err| switch (err) {
            error.DirNotEmpty, error.FileNotFound => {},
            else => return err,
        };
    }

    // A failed first build can populate the cache without reaching the
    // publication lock. In that case no published files belong to Flint.
    if (lock == null) return;
    try remove(build, io, name, std.elf.MAGIC);
    try remove(build, io, "program.o", std.elf.MAGIC);
    inline for (.{ "lib{s}.a", "lib{s}.so", "{s}.h" }, .{ "!<arch>\n", std.elf.MAGIC, flint.headerStart }) |fmt, prefix| {
        const path = try std.fmt.allocPrint(a, fmt, .{name});
        defer a.free(path);
        try remove(build, io, path, prefix);
    }

    // compiler.publish uses .targets only when the host occupies build/<arm>.
    const targets = if (std.mem.eql(u8, name, arm)) try child(build, io, ".targets", false) orelse return else null;
    defer if (targets) |dir| dir.close(io);
    const target = try child(targets orelse build, io, arm, false) orelse return;
    defer target.close(io);
    const release = try child(target, io, "release", false) orelse return;
    defer release.close(io);
    try remove(release, io, name, std.elf.MAGIC);
    try remove(release, io, "program.o", std.elf.MAGIC);
}
