const std = @import("std");
const flint = @import("flint");
const vcs = @import("vcs.zig");
const Dir = std.Io.Dir;
const Str = []const u8;

const main_source =
    \\import flint/io
    \\
    \\pub fn main() -> Nil {
    \\  io.println("Hello, world!")
    \\}
    \\
;

const api_source =
    \\@export(c, "flint_add")
    \\pub fn add(a: Int, b: Int) -> Int {
    \\  a + b
    \\}
    \\
;

fn kind(dir: Dir, io: std.Io, path: Str) !?std.Io.File.Kind {
    const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return stat.kind;
}

pub fn create(a: std.mem.Allocator, io: std.Io, path: Str, new: bool, name: ?Str, library: ?bool, mode: vcs.Mode) !void {
    if (path.len == 0) return error.BadPathName;
    // Resolve `.` for naming without requiring the destination to exist.
    const resolved = if (name == null and !std.fs.path.isAbsolute(path)) blk: {
        const here = try std.process.currentPathAlloc(io, a);
        defer a.free(here);
        break :blk try std.fs.path.resolveAlloc(a, &.{ here, path });
    } else if (name == null) try std.fs.path.resolveAlloc(a, &.{path}) else null;
    defer if (resolved) |p| a.free(p);
    const project = name orelse std.fs.path.basename(resolved.?);
    if (!flint.validProjectName(project)) return error.InvalidProjectName;

    const cwd = Dir.cwd();
    if (new) {
        // Only parents may already exist. Reserve the leaf in one mkdir.
        if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
        cwd.createDir(io, path, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => return error.DirectoryExists,
            else => return err,
        };
    } else try cwd.createDirPath(io, path);
    var dir = try cwd.openDir(io, path, .{});
    defer dir.close(io);
    if (try kind(dir, io, "flint.toml") != null) return error.ProjectExists;

    // Match the compiler's regular-file scan and never write through a src symlink.
    var src = try dir.createDirPathOpen(io, "src", .{ .open_options = .{ .follow_symlinks = false } });
    defer src.close(io);
    const main = try kind(src, io, "main.fl");
    const api = try kind(src, io, "api.fl");
    if (library == null and main == .file and api == .file) return error.AmbiguousTarget;
    const lib = library orelse (api == .file);
    const target = if (lib) api else main;
    if (target != null and target != .file) return error.InvalidSource;
    if (target == null) try src.writeFile(io, .{
        .sub_path = if (lib) "api.fl" else "main.fl",
        .data = if (lib) api_source else main_source,
        .flags = .{ .exclusive = true },
    });

    // Leave init retryable if Git setup fails. Exclusive creation also protects
    // files added by another process since the initial directory scan.
    try vcs.setup(a, io, dir, mode);
    const manifest = try std.fmt.allocPrint(a, "name = \"{s}\"\nversion = \"0.1.0\"\n", .{project});
    defer a.free(manifest);
    try dir.writeFile(io, .{ .sub_path = "flint.toml", .data = manifest, .flags = .{ .exclusive = true } });
}
