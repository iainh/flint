const std = @import("std");
const m = @import("model.zig");
const project = @import("project.zig");
const foreign = @import("foreign.zig");
const cimport = @import("cimport.zig");
pub const c_recipe = @import("c_recipe.zig");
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
pub const lint = @import("lint.zig");
pub const format = @import("format.zig").format;
pub const parseSource = project.parseSource;
pub const validSourcePath = project.validSourcePath;
pub const Snapshot = project.Snapshot;
pub const validProjectName = project.validProjectName;
pub const readManifest = project.readManifest;
pub const parseManifest = project.parseManifest;
pub const Diagnostic = m.Diagnostic;
pub const Issue = m.Issue;
pub const Loc = m.Loc;
pub const SecondaryLabel = m.SecondaryLabel;
pub const Warning = m.Warning;
pub const headerStart = exports.header_start;
pub const cacheMagic = @import("cache.zig").magic;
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
    labels: []const m.SecondaryLabel = &.{},
    issues: []const m.Issue = &.{},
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
    max_errors: usize = 10,
    run_args: []const m.Str = &.{},
    // `run` replaces this process and never returns a report on success.
    on_warning: ?struct { context: *anyopaque, emit: *const fn (*anyopaque, Warning, Snapshot) void } = null,
    c_options: c_recipe.Options = .{},
    verbose: bool = false,
    // Check requests also collect lint findings here (flint lint, editors).
    lint: ?*lint.Collector = null,
    // The environment's toolchain is read once per session.
    c_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    c_toolchain: ?c_recipe.Toolchain = null,
    // Headers each C source read in its last compile, for watch revisions.
    c_deps_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    c_deps: std.StringHashMapUnmanaged([]const m.Str) = .empty,

    pub fn init(io: std.Io, editor: bool) Session {
        var cache = Cache.init(io, !editor);
        if (editor) cache.editor_core = .{};
        return .{ .io = io, .editor = editor, .cache = cache };
    }
    pub fn deinit(self: *Session) void {
        self.c_deps_arena.deinit();
        self.c_state.deinit();
        self.frontend.clear();
        self.embedded.arena.deinit();
        self.syntax.deinit();
        self.cache.deinit();
    }

    /// Cross builds and C libraries keep their fixed commands; only native
    /// executables and checks read CLANG, CC, CPPFLAGS, CFLAGS, LDFLAGS and
    /// PKG_CONFIG.
    pub fn toolchain(self: *Session, d: *m.Diagnostic) !c_recipe.Toolchain {
        if (self.library or self.cache.target != Target.host) return .{ .verbose = self.verbose };
        if (self.c_toolchain == null) self.c_toolchain = try c_recipe.Toolchain.fromEnv(self.c_state.allocator(), d);
        var t = self.c_toolchain.?;
        t.verbose = self.verbose;
        return t;
    }

    /// Select and resolve one recipe per [c.name] section. Modes without
    /// export or target rules for C recipes reject them before discovery.
    pub fn recipes(self: *Session, a: Allocator, d: *m.Diagnostic, sections: []const project.CSection) ![]c_recipe.Recipe {
        const target = self.cache.target;
        if (self.library or target != Target.host) for (sections) |s| if (s.recipeField()) |f| {
            if (self.library) return d.fail(f.loc, "[c.{s}] {s} is not supported with --lib", .{ s.name, f.name });
            return d.fail(f.loc, "[c.{s}] {s} is not supported for {s}", .{ s.name, f.name, target.name() });
        };
        return c_recipe.resolve(a, self.io, d, sections, try self.toolchain(d), self.c_options);
    }

    /// Import every section's declarations with its selected recipe.
    pub fn loadC(self: *Session, a: Allocator, d: *m.Diagnostic, sections: []const project.CSection) ![]const cimport.Library {
        const t = try self.toolchain(d);
        const selected = try self.recipes(a, d, sections);
        if (selected.len != 0 and t.declarationsOverridden()) try c_recipe.checkAbi(a, self.io, d, t, self.cache.target);
        return cimport.load(a, d, selected, t, &self.cache);
    }

    fn depsKey(a: Allocator, path: m.Str, args: []const m.Str) !m.Str {
        var h = std.crypto.hash.Blake3.init(.{});
        for (args) |arg| {
            h.update(arg);
            h.update("\x00");
        }
        var key: [32]u8 = undefined;
        h.final(&key);
        return std.fmt.allocPrint(a, "{s}\x00{x}", .{ path, &key });
    }

    fn rememberDeps(self: *Session, key: m.Str, deps: []const m.Str) !void {
        if (self.c_deps.count() >= 1024) {
            self.c_deps = .empty;
            _ = self.c_deps_arena.reset(.free_all);
        }
        const keep = self.c_deps_arena.allocator();
        const copy = try keep.alloc(m.Str, deps.len);
        for (copy, deps) |*out, dep| out.* = try keep.dupe(u8, dep);
        const entry = try self.c_deps.getOrPut(keep, key);
        if (!entry.found_existing) entry.key_ptr.* = try keep.dupe(u8, key);
        entry.value_ptr.* = copy;
    }

    // A source compiled by the last build reuses that compile's dependency
    // list. Otherwise ask Clang, treating missing headers as dependencies.
    fn unitDigest(self: *Session, a: Allocator, t: c_recipe.Toolchain, recipe: *const c_recipe.Recipe, path: m.Str) ![32]u8 {
        const args = try t.compile(a, self.cache.target, recipe);
        const key = try depsKey(a, path, args);
        const deps = self.c_deps.get(key) orelse blk: {
            const run = try std.process.run(a, self.io, .{ .argv = try std.mem.concat(a, m.Str, &.{ args, &.{ "-M", "-MG", "-MT", "flint", path } }) });
            const deps = if (run.term.success()) try c_recipe.parseDeps(a, run.stdout) else try a.dupe(m.Str, &.{path});
            try self.rememberDeps(key, deps);
            break :blk deps;
        };
        return c_recipe.inputsDigest(a, self.io, deps, try c_recipe.searchDirs(a, args));
    }

    /// Everything outside the .fl snapshot that a C dependency reads:
    /// discovery results, header search transcripts and selected sources
    /// with their headers. Projects without C sections run no probes.
    pub fn cRevision(self: *Session, a: Allocator, manifest: m.Str) ![32]u8 {
        var d = m.Diagnostic{ .allocator = a };
        const sections = (try project.parseManifest(&d, manifest)).libraries;
        var h = std.crypto.hash.Blake3.init(.{});
        if (sections.len != 0) {
            const verbose = self.verbose;
            self.verbose = false;
            defer self.verbose = verbose;
            const t = try self.toolchain(&d);
            for (try self.recipes(a, &d, sections)) |*r| {
                r.hash(&h);
                h.update(&try cimport.dependencyKey(a, self.io, &d, self.cache.target, t, r.*));
                for (r.sources) |source| h.update(&try self.unitDigest(a, t, r, source.path));
            }
        }
        var key: [32]u8 = undefined;
        h.final(&key);
        return key;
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
        var d = m.Diagnostic{ .allocator = a, .max_errors = self.max_errors };
        var report: Report = .{};
        self.execute(&d, snapshot, cmd, edit, &report, start) catch |err| {
            if (err == error.Superseded) return err;
            if (err == error.SourcesChangedDuringBuild) report.retry = true;
            if (d.hasIssues() or d.message.len != 0) _ = d.finishIssues() catch {};
            report.ok = false;
            report.status = 1;
            report.diagnostic = if (d.message.len != 0) d.message else @errorName(err);
            report.code = d.code;
            report.reason = if (d.reason.len != 0) d.reason else report.diagnostic;
            report.hint = d.hint;
            report.location = d.location;
            report.original = d.original;
            report.original_message = d.original_message;
            report.labels = d.labels;
            report.issues = d.issues.items;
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
        if (self.lint) |l| {
            l.reset();
            const files = try a.alloc(lint.File, snapshot.files.len);
            for (snapshot.files, files) |f, *out| out.* = .{ .path = f.path, .text = f.text };
            l.files = files;
        }
        const manifest = try project.parseManifest(d, snapshot.manifest);
        const target = self.cache.target;
        if (target == .aarch64_linux_musl) for (manifest.libraries) |lib| {
            if (lib.link.len != 0) return d.fail(lib.loc, "external libraries are not supported for {s}", .{target.name()});
        };
        const name = manifest.name;
        const sources = try snapshot.resolve(a, io, d, &self.syntax, manifest.libraries);
        if (self.lint) |l| try l.collectSyntax(a, sources);
        try self.checkpoint();
        timer.next(&report.import_ns);
        const tools = try self.toolchain(d);
        tools.describe();
        const libs = try self.loadC(a, d, manifest.libraries);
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
        // Lint reuses a module's facts only from a generation that collected them.
        const reuse = if (incremental and (self.lint == null or self.frontend.linted)) try self.frontend.unchanged(a, bindings.modules, snapshot.files) else null;
        try @import("task_rights.zig").check(a, d, bindings.modules);
        if (!self.library) try @import("contracts.zig").checkChanged(a, d, bindings.modules, null, reuse);
        try self.checkpoint();
        timer.next(&report.specialize_ns);
        const modules = if (incremental)
            try self.frontend.lowerChanged(a, d, bindings.modules, snapshot.files, reuse, if (self.lint) |l| &l.facts else null)
        else if (self.lint) |l|
            try specialize.lowerLint(a, d, bindings.modules, &l.facts)
        else
            try specialize.lowerResolved(a, d, bindings.modules);
        // Only the export ABI comes from specialization. Check the original
        // bodies and effect annotations, not the generated instances.
        if (self.library) try @import("contracts.zig").check(a, d, bindings.modules, modules);
        try self.checkpoint();
        timer.next(&report.sema_ns);
        // DESIGN §17: carry abnormal exits from nested task groups outward.
        const core = try @import("task_cancel.zig").check(a, try sema.check(a, d, modules, if (self.cache_checks) &self.cache else null, self.library));
        try self.checkpoint();
        // ir.own verifies both its input and output. Only paths that skip
        // ownership need a separate core verifier (DESIGN §13).
        if (cmd == .check or cmd == .interpret or cmd == .core) try ir.verify(a, core);
        const api = if (self.library) try exports.generate(d, name, modules, core) else null;
        report.functions = core.functions.len;
        if (self.lint) |l| l.checked = true;
        if (cmd == .check) return;
        timer.next(&report.ownership_ns);
        report.check_ns = timer.since - start;
        if (cmd == .interpret) {
            report.status = try interpreter.run(std.heap.c_allocator, core);
            return;
        }
        const owned = if (cmd == .core) core else if (self.release) optimized: {
            // borrow.run and ir.own copy every function that they return.
            var opened = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer opened.deinit();
            var lent = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer lent.deinit();
            const b = opened.allocator();
            const direct = try @import("joins.zig").open(b, try @import("callees.zig").run(b, core));
            const readers = try @import("borrow.zig").run(lent.allocator(), direct);
            _ = opened.reset(.free_all);
            break :optimized try ir.own(a, readers);
        } else try ir.own(a, core);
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
            const paired = try @import("unbox.zig").run(a, owned);
            const live = if (self.library or bindings.imports.len != 0) null else try llvm.reachable(a, paired);
            const bytes = try llvm.emit(a, io, d, paired, target, live, tools.clang[0]);
            for (paired.functions, 0..) |f, i| {
                if (live) |set| if (!set.contains(i)) continue;
                self.cache.generated(f.symbol, "LLVM release optimization");
            }
            break :blk bytes;
        } else try native.emitCached(a, owned, &self.cache);
        timer.next(&report.publish_ns);
        // A C compile error, the only diagnostic past this point, needs an
        // edit rather than another attempt.
        errdefer if (d.message.len == 0) {
            report.retry = true;
        };
        const Link = @import("link_cache.zig").Link;
        // The link cache models only the system driver's own inputs.
        const eligible = !self.release and bindings.imports.len == 0 and !tools.customized();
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
        const result = try publish(a, io, d, self, snapshot, name, object, bindings, target, self.release, link, &report.link_ns);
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

// One compiled C source and everything it read, rechecked before publication.
const Unit = struct { deps: []const m.Str, dirs: []const m.Str, digest: [32]u8 };

// Compile each selected C file separately in the private stage. Objects
// are named by section and position, so equal basenames never collide.
fn compileSources(a: Allocator, io: std.Io, d: *m.Diagnostic, session: *Session, stage: m.Str, bindings: foreign.Bindings, target: Target, argv: *std.ArrayList(m.Str), link_ns: *i96) ![]const Unit {
    var units: std.ArrayList(Unit) = .empty;
    for (bindings.imports, 0..) |imp, i| {
        const recipe = &imp.lib.recipe;
        if (recipe.legacy) continue;
        const t = imp.lib.toolchain;
        const base = try t.compile(a, target, recipe);
        for (recipe.sources, 0..) |source, j| {
            const stem = std.fs.path.stem(source.path);
            const object = try std.fmt.allocPrint(a, "{s}/s{d}-{d}-{s}.o", .{ stage, i, j, stem });
            const depfile = try std.fmt.allocPrint(a, "{s}/s{d}-{d}.d", .{ stage, i, j });
            const command = try std.mem.concat(a, m.Str, &.{ base, &.{ "-MD", "-MF", depfile, "-MT", "flint", "-c", source.path, "-o", object } });
            // Take the filesystem's own clock: an input modified at or after
            // this point may have been read either before or after the edit.
            const stamp = try std.fmt.allocPrint(a, "{s}/s{d}-{d}.stamp", .{ stage, i, j });
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = stamp, .data = "" });
            const started = (try std.Io.Dir.cwd().statFile(io, stamp, .{})).mtime.nanoseconds;
            t.log(command);
            const start = now(io);
            const run = std.process.run(a, io, .{ .argv = command }) catch |err| return d.fail(source.loc, "cannot run {s}: {s}", .{ command[0], @errorName(err) });
            link_ns.* += now(io) - start;
            if (!run.term.success()) return d.fail(source.loc, "cannot compile {s} for [c.{s}]:\n{s}", .{ source.path, recipe.name, std.mem.trimEnd(u8, run.stderr, "\r\n") });
            if (run.stderr.len != 0) std.debug.print("{s}", .{run.stderr});
            const deps = try c_recipe.parseDeps(a, try std.Io.Dir.cwd().readFileAlloc(io, depfile, a, .limited(16 * 1024 * 1024)));
            for (deps) |dep| {
                const changed = (std.Io.Dir.cwd().statFile(io, dep, .{}) catch return error.SourcesChangedDuringBuild).mtime.nanoseconds;
                if (changed >= started) return error.SourcesChangedDuringBuild;
            }
            const dirs = try c_recipe.searchDirs(a, base);
            try session.rememberDeps(try Session.depsKey(a, source.path, base), deps);
            try units.append(a, .{ .deps = deps, .dirs = dirs, .digest = try c_recipe.inputsDigest(a, io, deps, dirs) });
            try argv.append(a, object);
        }
    }
    return units.items;
}

// Discovery and C inputs can change without touching the snapshot: a new
// .pc file, an edited header or a header that appeared earlier in a search.
fn validateC(a: Allocator, io: std.Io, session: *Session, manifest: m.Str, bindings: foreign.Bindings, units: []const Unit) !void {
    for (units) |unit| {
        if (!std.mem.eql(u8, &unit.digest, &try c_recipe.inputsDigest(a, io, unit.deps, unit.dirs))) return error.SourcesChangedDuringBuild;
    }
    for (bindings.imports) |imp| {
        if (imp.lib.recipe.legacy) continue;
        var d = m.Diagnostic{ .allocator = a };
        const verbose = session.verbose;
        session.verbose = false;
        defer session.verbose = verbose;
        const fresh = session.recipes(a, &d, (project.parseManifest(&d, manifest) catch return error.SourcesChangedDuringBuild).libraries) catch return error.SourcesChangedDuringBuild;
        for (bindings.imports, fresh) |old, new| {
            var x = std.crypto.hash.Blake3.init(.{});
            var y = std.crypto.hash.Blake3.init(.{});
            old.lib.recipe.hash(&x);
            new.hash(&y);
            var before: [32]u8 = undefined;
            var after: [32]u8 = undefined;
            x.final(&before);
            y.final(&after);
            if (!std.mem.eql(u8, &before, &after)) return error.SourcesChangedDuringBuild;
        }
        return;
    }
}

fn publish(a: Allocator, io: std.Io, d: *m.Diagnostic, session: *Session, snapshot: project.Snapshot, name: m.Str, object: m.Str, bindings: foreign.Bindings, target: Target, release: bool, link: ?@import("link_cache.zig").Link, link_ns: *i96) !Publication {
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
    const tools = try session.toolchain(d);
    switch (target) {
        .x86_64_linux_gnu, .aarch64_linux_gnu => {
            try argv.appendSlice(a, try tools.linker(a, if (bindings.imports.len == 0) "cc" else "clang"));
            try argv.append(a, "-pie");
            try argv.appendSlice(a, tools.ldflags);
        },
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
    const units = try compileSources(a, io, d, session, stage, bindings, target, &argv, link_ns);
    try bindings.libraries(a, &argv);
    const deps = try std.fs.path.join(a, &.{ stage, "link.d" });
    if (link != null) try argv.append(a, try std.fmt.allocPrint(a, "-Wl,--dependency-file,{s}", .{deps}));
    tools.log(argv.items);
    try exports.runLinkTool(io, argv.items, link_ns);

    // DESIGN §13: only serialize the final revision check and publication.
    // Pin the private inode *before* renaming. A later publisher can replace
    // the directory entry, but cannot write to our fresh staging inode.
    const lock = try cwd.createFile(io, "build/.lock", .{ .truncate = false, .lock = .exclusive });
    defer lock.close(io);
    for (bindings.imports) |imp| try imp.lib.validate(a, io);
    if (!snapshot.same(try project.Snapshot.read(a, io))) return error.SourcesChangedDuringBuild;
    try validateC(a, io, session, snapshot.manifest, bindings, units);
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
    _ = @import("task_cancel.zig");
    _ = @import("specialize.zig");
    _ = cimport;
    _ = c_recipe;
    _ = Cache;
    _ = project;
    _ = @import("parser.zig");
    _ = sema;
    _ = navigation;
    _ = lint;
    _ = ir;
    _ = native;
    _ = llvm;
}
