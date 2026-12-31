const std = @import("std");
const m = @import("model.zig");
const project = @import("project.zig");
const foreign = @import("foreign.zig");
const cimport = @import("cimport.zig");
const specialize = @import("specialize.zig");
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
pub const Target = @import("target.zig").Target;
pub const diagnostics = @import("diagnostics.zig");
pub const coverage = struct {
    pub const Pat = sema.Pat;
    pub const Row = sema.Row;
    pub const findWitnesses = sema.findWitnesses;
};
pub const navigation = @import("navigation.zig");
pub const format = @import("format.zig").format;
pub const parseSource = project.parseSource;
pub const validSourcePath = project.validSourcePath;
pub const Snapshot = project.Snapshot;
pub const validProjectName = project.validProjectName;
pub const readManifest = project.readManifest;
pub const parseManifest = project.parseManifest;
pub const Diagnostic = m.Diagnostic;
pub const Warning = m.Warning;
pub const headerStart = exports.header_start;
pub const cacheMagic = @import("cache.zig").magic;
pub const headerRevision = cimport.revision;
pub const Overlay = project.Overlay;
pub const Action = enum { build, run, interpret, core, owned, check };
pub const Report = struct {
    ok: bool = true,
    diagnostic: m.Str = "",
    code: m.Str = "",
    reason: m.Str = "",
    hint: m.Str = "",
    warnings: []const m.Warning = &.{},
    location: ?m.Loc = null,
    original: ?m.Loc = null,
    original_message: m.Str = "",
    status: u8 = 0,
    parsed: usize = 0,
    functions: usize = 0,
    checked: []const m.Str = &.{},
    generated: []const m.Str = &.{},
    parse_ns: i96 = 0,
    import_ns: i96 = 0,
    contracts_ns: i96 = 0,
    specialize_ns: i96 = 0,
    sema_ns: i96 = 0,
    check_ns: i96 = 0,
    ownership_ns: i96 = 0,
    codegen_ns: i96 = 0,
    link_ns: i96 = 0,
    publish_ns: i96 = 0,
    retry: bool = false,
    total_ns: i96 = 0,
    bytes_written: u64 = 0,
};

fn now(io: std.Io) i96 {
    return std.Io.Timestamp.now(io, .awake).toNanoseconds();
}

const Timer = struct {
    io: std.Io,
    since: i96,
    phase: *i96,

    fn next(t: *Timer, phase: *i96) void {
        const end = now(t.io);
        t.phase.* = end - t.since;
        t.since = end;
        t.phase = phase;
    }
};

/// A session owns reusable state for one project. Each request gets a fresh
/// arena. Its report stays valid until that arena is destroyed. Editor sessions
/// have neither a disk cache nor permission to publish (DESIGN §13).
pub const Session = struct {
    io: std.Io,
    cache: Cache,
    // Called on the coordinator only, never while parser workers are active.
    cancellation: ?struct { context: *anyopaque, poll: *const fn (*anyopaque) bool } = null,
    syntax: project.Syntax = .{},
    embedded: foreign.Embedded = .{},
    frontend: specialize.Editor = .{},
    editor: bool,
    cache_checks: bool = true,
    library: bool = false,
    header: bool = false,
    release: bool = false,
    run_args: []const m.Str = &.{},
    // `run` replaces this process and never returns a report on success.
    on_warning: ?struct { context: *anyopaque, emit: *const fn (*anyopaque, Warning, Snapshot) void } = null,

    pub fn init(io: std.Io, editor: bool) Session {
        var cache = Cache.init(io, !editor);
        if (editor) cache.editor_core = .{};
        return .{ .io = io, .editor = editor, .cache = cache };
    }
    pub fn deinit(self: *Session) void {
        self.frontend.clear();
        self.embedded.arena.deinit();
        self.syntax.deinit();
        self.cache.deinit();
    }

    fn checkpoint(self: *Session) !void {
        if (self.cancellation) |c| if (c.poll(c.context)) return error.Superseded;
    }

    pub fn compile(self: *Session, a: Allocator, snapshot: Snapshot, cmd: Action, edit: Overlay) !Report {
        if (self.editor != (cmd == .check) or (!self.editor and (edit.path != null or edit.text != null))) return error.InvalidSession;
        if (self.cache.target != Target.host and (self.cache.target != .aarch64_linux_musl or cmd != .build or !self.release or self.library)) return error.InvalidTargetMode;
        self.cache.begin(a);
        self.syntax.parsed = 0;
        const start = now(self.io);
        var d = m.Diagnostic{ .allocator = a };
        var report: Report = .{};
        self.execute(&d, snapshot, cmd, edit, &report, start) catch |err| {
            if (err == error.Superseded) return err;
            if (err == error.SourcesChangedDuringBuild) report.retry = true;
            report.ok = false;
            report.status = 1;
            report.diagnostic = if (d.message.len != 0) d.message else @errorName(err);
            report.code = d.code;
            report.reason = if (d.reason.len != 0) d.reason else report.diagnostic;
            report.hint = d.hint;
            report.location = d.location;
            report.original = d.original;
            report.original_message = d.original_message;
        };
        report.warnings = d.warnings.items;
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
        // Keep the elapsed time of a failed phase too. check_ns retains
        // its original meaning: the entire frontend, including imports.
        var timer = Timer{ .io = io, .phase = &report.parse_ns, .since = start };
        defer {
            timer.phase.* = now(io) - timer.since;
            if (report.check_ns == 0) report.check_ns = now(io) - start;
        }
        const snapshot = try disk.withOverlay(a, edit);
        const manifest = try project.parseManifest(d, snapshot.manifest);
        const target = self.cache.target;
        if (target == .aarch64_linux_musl) for (manifest.libraries) |lib| {
            if (lib.link.len != 0) return d.fail(lib.loc, "external libraries are not supported for {s}", .{target.name()});
        };
        const name = manifest.name;
        const sources = try snapshot.resolve(a, io, d, &self.syntax, manifest.libraries);
        try self.checkpoint();
        timer.next(&report.import_ns);
        const libs = try cimport.load(a, d, manifest.libraries, &self.cache);
        var bindings = try foreign.resolve(a, d, sources, libs, &self.embedded);
        bindings.modules = try @import("declarations.zig").resolve(a, d, bindings.modules);
        if (self.on_warning) |cb| for (d.warnings.items) |warning| cb.emit(cb.context, warning, snapshot);
        // A shared library can be unloaded while the process-wide workers
        // are asleep in its code. Require a lifetime owner before embedding.
        if (bindings.tasks and self.library) return d.fail(.{ .path = "flint.toml", .line = 1, .column = 1 }, "flint/task requires an executable", .{});
        timer.next(&report.contracts_ns);
        try self.checkpoint();
        // Check promises on the original declarations: a particular caller can have
        // fewer captures or effects than the public contract permits.
        // Imported C signatures and library permit policy are not determined
        // by the source graph. Keep those requests on the full path.
        const incremental = self.editor and self.cache_checks and !self.library and libs.len == 0;
        const reuse = if (incremental) try self.frontend.unchanged(a, bindings.modules, snapshot.files) else null;
        if (bindings.tasks) try @import("task_rights.zig").check(a, d, bindings.modules);
        if (!self.library) try @import("contracts.zig").checkChanged(a, d, bindings.modules, null, reuse);
        try self.checkpoint();
        timer.next(&report.specialize_ns);
        const modules = if (incremental)
            try self.frontend.lowerChanged(a, d, bindings.modules, snapshot.files, reuse)
        else
            try specialize.lowerResolved(a, d, bindings.modules);
        // Only the export ABI comes from specialization. Check the original
        // bodies and effect annotations, not the generated instances.
        if (self.library) try @import("contracts.zig").check(a, d, bindings.modules, modules);
        try self.checkpoint();
        timer.next(&report.sema_ns);
        const core = try sema.check(a, d, modules, if (self.cache_checks) &self.cache else null, self.library);
        try self.checkpoint();
        // ir.own verifies both its input and output. Only paths that skip
        // ownership need a separate core verifier (DESIGN §13).
        if (cmd == .check or cmd == .interpret or cmd == .core) try ir.verify(a, core);
        const api = if (self.library) try exports.generate(d, name, modules, core) else null;
        report.functions = core.functions.len;
        if (cmd == .check) return;
        timer.next(&report.ownership_ns);
        report.check_ns = timer.since - start;
        if (cmd == .interpret) {
            report.status = try interpreter.run(std.heap.c_allocator, core);
            return;
        }
        const owned = if (cmd == .core) core else try ir.own(a, core);
        timer.next(&report.codegen_ns);
        if (cmd == .owned or cmd == .core) {
            var buffer: [4096]u8 = undefined;
            var out = std.Io.File.stdout().writerStreaming(io, &buffer);
            try ir.print(owned, &out.interface);
            try out.interface.flush();
            return;
        }
        // C adapters and library clients can call public functions outside
        // the Flint call graph. Only standalone executables are closed here.
        const object = if (self.release) blk: {
            const live = if (self.library or bindings.imports.len != 0) null else try llvm.reachable(a, owned);
            const bytes = try llvm.emit(a, io, d, owned, target, live);
            for (owned.functions, 0..) |f, i| {
                if (live) |set| if (!set.contains(i)) continue;
                self.cache.generated(f.symbol, "LLVM release optimization");
            }
            break :blk bytes;
        } else try native.emitCached(a, owned, &self.cache);
        timer.next(&report.publish_ns);
        errdefer report.retry = true;
        const Link = @import("link_cache.zig").Link;
        const eligible = !self.release and bindings.imports.len == 0 and !bindings.sqlite and !bindings.raylib;
        if (api) |generated| {
            // Without --header, publication depends on whether another build
            // installed a generated header. Keep that decision under the lock.
            const outputs = [_]m.Str{ try std.fmt.allocPrint(a, "build/lib{s}.a", .{name}), try std.fmt.allocPrint(a, "build/lib{s}.so", .{name}), try std.fmt.allocPrint(a, "build/{s}.h", .{name}) };
            const link = if (eligible) Link.init(a, &self.cache, snapshot, &.{ object, generated.adapters, generated.header }, &outputs, true) catch null else null;
            if (link) |l| if (l.reuse(snapshot, !self.header) catch null) |pin| {
                pin.close(io);
                return;
            };
            report.bytes_written = try exports.publish(a, io, d, snapshot, &outputs, object, generated, self.header, bindings, link, &report.link_ns);
            return;
        }
        const outputs = [_]m.Str{ try std.fs.path.join(a, &.{ "build", name }), "build/program.o" };
        const link = if (eligible) Link.init(a, &self.cache, snapshot, &.{object}, &outputs, false) catch null else null;
        const result = try publish(a, io, snapshot, name, object, bindings, target, self.release, link, &report.link_ns);
        defer result.pin.close(io);
        report.bytes_written = result.size;
        if (cmd == .run) {
            // execve(2): argv[0] names the program. Pass the remaining strings
            // directly, without shell parsing or including Flint's options.
            const argv = try a.alloc(m.Str, 1 + self.run_args.len);
            argv[0] = name;
            @memcpy(argv[1..], self.run_args);
            // Linux resolves this through the open descriptor, even after unlink.
            // Never retry via build/<name>: it might now be someone else's build.
            return std.process.replace(io, .{ .exe = .{ .file = result.pin }, .argv = argv });
        }
    }
};

const Publication = struct { pin: std.Io.File, size: u64 };
fn publish(a: Allocator, io: std.Io, snapshot: project.Snapshot, name: m.Str, object: m.Str, bindings: foreign.Bindings, target: Target, release: bool, link: ?@import("link_cache.zig").Link, link_ns: *i96) !Publication {
    if (link) |l| if (l.reuse(snapshot, false) catch null) |pin| return .{ .pin = pin, .size = 0 };
    const cwd = std.Io.Dir.cwd();
    // DESIGN §§13–14: keep the object, runtime and linker on the same ABI.
    // Cross builds must never replace the executable used by host `run`.
    const dir: m.Str = switch (target) {
        .x86_64_linux_gnu, .aarch64_linux_gnu => "build",
        .aarch64_linux_musl => blk: {
            // If build/<target> names the host executable, reserve a directory
            // no project name can claim. Decide before either build exists.
            const base = if (std.mem.eql(u8, name, target.name())) "build/.targets" else "build";
            break :blk try std.fs.path.join(a, &.{ base, target.name(), "release" });
        },
    };
    try cwd.createDirPath(io, dir);
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const stage = try std.fmt.allocPrint(a, "{s}/.flint-{x}", .{ dir, &nonce });
    try cwd.createDir(io, stage, .default_dir);
    defer cwd.deleteTree(io, stage) catch {};
    const obj = try std.fs.path.join(a, &.{ stage, "program.o" });
    const runtime = try std.fs.path.join(a, &.{ stage, "runtime.o" });
    const exe = try std.fs.path.join(a, &.{ stage, "exe" });
    const output = try std.fs.path.join(a, &.{ dir, name });
    const runtime_bytes: m.Str = switch (target) {
        .x86_64_linux_gnu, .aarch64_linux_gnu => @embedFile("runtime.o"),
        .aarch64_linux_musl => @embedFile("runtime-aarch64.o"),
    };
    try cwd.writeFile(io, .{ .sub_path = obj, .data = object });
    try cwd.writeFile(io, .{ .sub_path = runtime, .data = runtime_bytes });
    var argv: std.ArrayList(m.Str) = .empty;
    switch (target) {
        .x86_64_linux_gnu, .aarch64_linux_gnu => try argv.appendSlice(a, &.{ if (bindings.imports.len == 0) "cc" else "clang", "-pie" }),
        // Zig supplies musl startup files and libc. A static link needs no
        // target loader or sysroot on the machine running QEMU.
        .aarch64_linux_musl => {
            try argv.appendSlice(a, &@import("target.zig").musl_cc);
            try argv.appendSlice(a, &.{ "-static", "-std=c17" });
        },
    }
    // Drop unused partition exports only at the final executable link.
    if (release and target == Target.host) try argv.append(a, "-Wl,--gc-sections");
    try argv.appendSlice(a, &.{ obj, runtime, "-o", exe });
    const tasks: m.Str = if (!bindings.tasks) "" else switch (target) {
        .x86_64_linux_gnu, .aarch64_linux_gnu => @embedFile("runtime-tasks.o"),
        .aarch64_linux_musl => @embedFile("runtime-aarch64-tasks.o"),
    };
    if (bindings.tasks) {
        const path = try std.fs.path.join(a, &.{ stage, "tasks.o" });
        try cwd.writeFile(io, .{ .sub_path = path, .data = tasks });
        try argv.appendSlice(a, &.{ path, "-pthread" });
    }
    const cc: []const m.Str = switch (target) {
        .x86_64_linux_gnu, .aarch64_linux_gnu => &.{"clang"},
        .aarch64_linux_musl => &(@import("target.zig").musl_cc ++ [_]m.Str{"-std=c17"}),
    };
    const modules_size = try bindings.sources(a, io, stage, &argv, target, cc, link_ns);
    try bindings.libraries(a, &argv);
    const deps = try std.fs.path.join(a, &.{ stage, "link.d" });
    if (link != null) try argv.append(a, try std.fmt.allocPrint(a, "-Wl,--dependency-file,{s}", .{deps}));
    try exports.runLinkTool(io, argv.items, link_ns);

    // DESIGN §13: only serialize the final revision check and publication.
    // Pin the private inode *before* renaming. A later publisher can replace
    // the directory entry, but cannot write to our fresh staging inode.
    const lock = try cwd.createFile(io, "build/.lock", .{ .truncate = false, .lock = .exclusive });
    defer lock.close(io);
    for (bindings.imports) |imp| try imp.lib.validate(a, io);
    if (!snapshot.same(try project.Snapshot.read(a, io))) return error.SourcesChangedDuringBuild;
    const pin = try cwd.openFile(io, exe, .{});
    errdefer pin.close(io);
    const size = (try pin.stat(io)).size;
    if (link) |l| l.remember(&.{ exe, obj }, &.{deps}) catch {};
    try cwd.rename(obj, cwd, try std.fs.path.join(a, &.{ dir, "program.o" }), io);
    try cwd.rename(exe, cwd, output, io);
    return .{ .pin = pin, .size = size + object.len + runtime_bytes.len + tasks.len + modules_size };
}

test {
    _ = diagnostics;
    _ = @import("contracts.zig");
    _ = @import("task_rights.zig");
    _ = @import("specialize.zig");
    _ = cimport;
    _ = Cache;
    _ = project;
    _ = @import("parser.zig");
    _ = sema;
    _ = navigation;
    _ = ir;
    _ = native;
    _ = llvm;
}
