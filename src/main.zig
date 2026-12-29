const std = @import("std");
const m = @import("model.zig");
const project = @import("project.zig");
const sema = @import("sema.zig");
const ir = @import("ir.zig");
const interpreter = @import("interpreter.zig");
const native = @import("native.zig");
const Allocator = std.mem.Allocator;
const Command = enum { build, run, interpret, core, owned };

pub fn main(init: std.process.Init) u8 {
    var d = m.Diagnostic{ .allocator = init.arena.allocator() };
    return execute(init, &d) catch |err| {
        std.debug.print("{s}\n", .{if (d.message.len != 0) d.message else @errorName(err)});
        return 1;
    };
}

fn now(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).toNanoseconds();
}

fn execute(init: std.process.Init, d: *m.Diagnostic) !u8 {
    const io = init.io;
    const a = d.allocator;
    const start = now(io);
    const args = try init.minimal.args.toSlice(a);
    const cmd = if (args.len > 1) std.meta.stringToEnum(Command, args[1]) else null;
    const timings = cmd == .build and args.len == 3 and std.mem.eql(u8, args[2], "--timings");
    if (cmd == null or (args.len != 2 and !timings)) {
        std.debug.print("usage: flint build [--timings] | run | interpret | core | owned\n", .{});
        return 2;
    }
    const snapshot = try project.Snapshot.read(a, io);
    const name = try project.projectName(d, snapshot.manifest);
    const modules = try snapshot.resolve(a, d);
    const core = try sema.lower(a, d, modules);
    try ir.verify(a, core);
    if (cmd == .interpret) return interpreter.run(std.heap.c_allocator, core);
    const checked = now(io);
    const owned = if (cmd == .core) core else try ir.own(a, core);
    if (cmd != .core) try ir.verify(a, owned);
    if (cmd == .owned or cmd == .core) {
        var buffer: [4096]u8 = undefined;
        var out = std.Io.File.stdout().writerStreaming(io, &buffer);
        try ir.print(owned, &out.interface);
        try out.interface.flush();
        return 0;
    }
    const object = try native.emit(a, owned);
    const generated = now(io);
    const result = try publish(a, io, snapshot, name, object);
    defer result.pin.close(io);
    if (timings) std.debug.print("check_ns={d}\ncodegen_ns={d}\nlink_ns={d}\ntotal_ns={d}\nfunctions={d}\n", .{ checked - start, generated - checked, result.link_ns, now(io) - start, owned.functions.len });
    if (cmd == .run) {
        // Linux resolves this through the open descriptor, even after unlink.
        // Never retry via build/<name>: it might now be someone else's build.
        return std.process.replace(io, .{ .exe = .{ .file = result.pin }, .argv = &.{name} });
    }
    return 0;
}

const Publication = struct { pin: std.Io.File, link_ns: i96 };
fn publish(a: Allocator, io: std.Io, snapshot: project.Snapshot, name: m.Str, object: m.Str) !Publication {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, "build");
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const stage = try std.fmt.allocPrint(a, "build/.flint-{x}", .{&nonce});
    try cwd.createDir(io, stage, .default_dir);
    defer cwd.deleteTree(io, stage) catch {};
    const obj = try std.fs.path.join(a, &.{ stage, "program.o" });
    const runtime = try std.fs.path.join(a, &.{ stage, "runtime.o" });
    const exe = try std.fs.path.join(a, &.{ stage, "exe" });
    const output = try std.fs.path.join(a, &.{ "build", name });
    try cwd.writeFile(io, .{ .sub_path = obj, .data = object });
    try cwd.writeFile(io, .{ .sub_path = runtime, .data = @embedFile("runtime.o") });
    const start = now(io);
    var cc = try std.process.spawn(io, .{ .argv = &.{ "cc", "-pie", obj, runtime, "-o", exe } });
    defer cc.kill(io);
    if (!(try cc.wait(io)).success()) return error.LinkFailed;
    const link_ns = now(io) - start;

    // DESIGN §13: only serialize the final revision check and publication.
    // Pin the private inode *before* renaming. A later publisher can replace
    // the directory entry, but cannot write to our fresh staging inode.
    const lock = try cwd.createFile(io, "build/.lock", .{ .truncate = false, .lock = .exclusive });
    defer lock.close(io);
    if (!snapshot.same(try project.Snapshot.read(a, io))) return error.SourcesChangedDuringBuild;
    const pin = try cwd.openFile(io, exe, .{});
    errdefer pin.close(io);
    try cwd.rename(obj, cwd, "build/program.o", io);
    try cwd.rename(exe, cwd, output, io);
    return .{ .pin = pin, .link_ns = link_ns };
}

test {
    _ = project;
    _ = @import("parser.zig");
    _ = sema;
    _ = ir;
    _ = native;
}
