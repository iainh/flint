const std = @import("std");
const Io = std.Io;

pub const Mode = enum { auto, git, none };

pub fn setup(a: std.mem.Allocator, io: Io, dir: Io.Dir, mode: Mode) !void {
    try ignoreBuild(io, dir);
    if (mode == .none) return;

    if (mode == .auto and try insideWorkTree(a, io, dir)) return;

    const result = std.process.run(a, io, .{ .cwd = .{ .dir = dir }, .argv = &.{ "git", "init", "--quiet" } }) catch |err| switch (err) {
        error.FileNotFound => return error.GitNotFound,
        else => return err,
    };
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    if (!result.term.success()) return error.GitInitFailed;
}

// gitrepository-layout(5): .git can be a directory or a gitfile. Respect
// even a broken worktree link: rev-parse exits 128 for that and for no repo.
fn insideWorkTree(a: std.mem.Allocator, io: Io, dir: Io.Dir) !bool {
    const root = try dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var path: ?[]const u8 = root;
    while (path) |parent| : (path = std.fs.path.dirname(parent)) {
        const marker = try std.fs.path.join(a, &.{ parent, ".git" });
        defer a.free(marker);
        _ = dir.statFile(io, marker, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        return true;
    }
    return false;
}

fn ignoreBuild(io: Io, dir: Io.Dir) !void {
    // gitignore(5): Git does not follow .gitignore symlinks. Create exclusively
    // so a link installed after the failed open cannot redirect the write.
    const file = dir.openFile(io, ".gitignore", .{ .mode = .read_write, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => try dir.createFile(io, ".gitignore", .{ .exclusive = true, .read = true }),
        error.SymLinkLoop => return error.UnsafeGitIgnore,
        else => return err,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.nlink != 1) return error.UnsafeGitIgnore;

    // gitignore(5): the last matching pattern wins, even if an earlier rule
    // already ignored /build/. Only skip a complete rule at the end.
    const rule = "/build/";
    var buf: ["\n".len + rule.len + "\r\n".len]u8 = undefined;
    const offset = stat.size -| buf.len;
    const tail = buf[0..try file.readPositionalAll(io, &buf, offset)];
    const last = std.mem.trimEnd(u8, tail, "\r\n");
    if ((offset == 0 and std.mem.eql(u8, last, rule)) or std.mem.endsWith(u8, last, "\n" ++ rule)) return;
    const separated = tail.len == 0 or tail[tail.len - 1] == '\n';
    try file.writePositionalAll(io, if (separated) rule ++ "\n" else "\n" ++ rule ++ "\n", stat.size);
}
