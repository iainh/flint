const std = @import("std");
const m = @import("model.zig");
const project = @import("project.zig");
const foreign = @import("foreign.zig");
const cimport = @import("cimport.zig");
const sema = @import("sema.zig");
const ir = @import("ir.zig");
const interpreter = @import("interpreter.zig");
const native = @import("native.zig");
// Zig derives symbols from filenames. LLVM reserves the `llvm.` prefix
// for intrinsics, so naming the file llvm.zig breaks optimized Zig builds.
const llvm = @import("llvm_backend.zig");
const exports = @import("exports.zig");
const Allocator = std.mem.Allocator;
const Cache = @import("cache.zig").Cache;
pub const Snapshot = project.Snapshot;
pub const headerRevision = cimport.revision;
pub const Overlay = project.Overlay;
pub const Action = enum { build, run, interpret, core, owned, check };
pub const Report = struct {
    ok: bool = true,
    diagnostic: m.Str = "",
    status: u8 = 0,
    parsed: usize = 0,
    functions: usize = 0,
    checked: []const m.Str = &.{},
    generated: []const m.Str = &.{},
    check_ns: i96 = 0,
    codegen_ns: i96 = 0,
    link_ns: i96 = 0,
    total_ns: i96 = 0,
    bytes_written: u64 = 0,
};

fn now(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).toNanoseconds();
}

/// A session owns reusable state for one project. Each request gets a fresh
/// arena. Its report stays valid until that arena is destroyed. Editor sessions
/// have neither a disk cache nor permission to publish (DESIGN §13).
pub const Session = struct {
    io: std.Io,
    cache: Cache,
    syntax: project.Syntax = .{},
    editor: bool,
    library: bool = false,
    header: bool = false,
    release: bool = false,

    pub fn init(io: std.Io, editor: bool) Session {
        return .{ .io = io, .editor = editor, .cache = Cache.init(io, !editor) };
    }
    pub fn deinit(self: *Session) void {
        self.syntax.deinit();
        self.cache.deinit();
    }

    pub fn compile(self: *Session, a: Allocator, snapshot: Snapshot, cmd: Action, edit: Overlay) !Report {
        if (self.editor != (cmd == .check) or (!self.editor and (edit.path != null or edit.text != null))) return error.InvalidSession;
        self.cache.begin(a);
        self.syntax.parsed = 0;
        const start = now(self.io);
        var d = m.Diagnostic{ .allocator = a };
        var report: Report = .{};
        self.execute(&d, snapshot, cmd, edit, &report, start) catch |err| {
            report.ok = false;
            report.status = 1;
            report.diagnostic = if (d.message.len != 0) d.message else @errorName(err);
        };
        report.parsed = self.syntax.parsed;
        report.bytes_written += self.cache.bytes_written;
        report.checked = try symbols(a, self.cache.checks.items);
        report.generated = try symbols(a, self.cache.generations.items);
        report.total_ns = now(self.io) - start;
        return report;
    }

    fn symbols(a: Allocator, events: anytype) ![]const m.Str {
        const names = try a.alloc(m.Str, events.len);
        for (events, names) |event, *name| name.* = event.symbol;
        return names;
    }

    fn execute(self: *Session, d: *m.Diagnostic, disk: Snapshot, cmd: Action, edit: Overlay, report: *Report, start: i96) !void {
        const io = self.io;
        const a = d.allocator;
        const snapshot = try disk.withOverlay(a, edit);
        const name = try project.projectName(d, snapshot.manifest);
        const sources = try snapshot.resolve(a, io, d, &self.syntax);
        const libs = try cimport.load(a, io, d, snapshot.manifest, self.editor);
        const bindings = try foreign.resolve(a, d, sources, libs);
        // Check promises before specializing: a particular caller can have
        // fewer captures or effects than the public contract permits.
        try @import("contracts.zig").check(a, d, bindings.modules);
        const modules = try @import("specialize.zig").lower(a, d, bindings.modules);
        const core = try sema.check(a, d, modules, &self.cache, self.library);
        try ir.verify(a, core);
        const api = if (self.library) try exports.generate(d, modules, core) else null;
        const checked = now(io);
        report.check_ns = checked - start;
        report.functions = core.functions.len;
        if (cmd == .check) return;
        if (cmd == .interpret) {
            report.status = try interpreter.run(std.heap.c_allocator, core);
            return;
        }
        const owned = if (cmd == .core) core else try ir.own(a, core);
        if (cmd != .core) try ir.verify(a, owned);
        if (cmd == .owned or cmd == .core) {
            var buffer: [4096]u8 = undefined;
            var out = std.Io.File.stdout().writerStreaming(io, &buffer);
            try ir.print(owned, &out.interface);
            try out.interface.flush();
            return;
        }
        // DESIGN §13: LLVM can inline across function boundaries. Rebuild
        // the entire module rather than reusing development fragments whose
        // cache keys deliberately ignore the bodies of their callees.
        const object = if (self.release) blk: {
            const bytes = try llvm.emit(a, io, d, owned);
            for (owned.functions) |f| self.cache.generated(f.symbol, "whole-module LLVM optimization");
            break :blk bytes;
        } else try native.emitCached(a, owned, &self.cache);
        report.codegen_ns = now(io) - checked;
        if (api) |generated| {
            const before = now(io);
            report.bytes_written = try exports.publish(a, io, snapshot, name, object, generated, self.header, bindings);
            report.link_ns = now(io) - before;
            return;
        }
        const result = try publish(a, io, snapshot, name, object, bindings);
        defer result.pin.close(io);
        report.link_ns = result.link_ns;
        report.bytes_written = object.len + @embedFile("runtime.o").len + result.size;
        if (cmd == .run) {
            // Linux resolves this through the open descriptor, even after unlink.
            // Never retry via build/<name>: it might now be someone else's build.
            return std.process.replace(io, .{ .exe = .{ .file = result.pin }, .argv = &.{name} });
        }
    }
};

const Publication = struct { pin: std.Io.File, link_ns: i96, size: u64 };
fn publish(a: Allocator, io: std.Io, snapshot: project.Snapshot, name: m.Str, object: m.Str, bindings: foreign.Bindings) !Publication {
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
    var argv: std.ArrayList(m.Str) = .empty;
    try argv.appendSlice(a, &.{ if (bindings.imports.len == 0) "cc" else "clang", "-pie", obj, runtime, "-o", exe });
    try bindings.sources(a, io, stage, &argv);
    try bindings.libraries(a, &argv);
    var cc = try std.process.spawn(io, .{ .argv = argv.items });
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
    const size = (try pin.stat(io)).size;
    try cwd.rename(obj, cwd, "build/program.o", io);
    try cwd.rename(exe, cwd, output, io);
    return .{ .pin = pin, .link_ns = link_ns, .size = size };
}

test {
    _ = @import("contracts.zig");
    _ = @import("specialize.zig");
    _ = cimport;
    _ = Cache;
    _ = project;
    _ = @import("parser.zig");
    _ = sema;
    _ = ir;
    _ = native;
    _ = llvm;
}
