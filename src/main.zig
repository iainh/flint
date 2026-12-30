const std = @import("std");
const flint = @import("flint");
const Str = []const u8;
const eql = std.mem.eql;

pub fn main(init: std.process.Init) u8 {
    return dispatch(init) catch |err| {
        std.debug.print("{s}\n", .{diagnostic(err)});
        return 1;
    };
}

fn diagnostic(err: anyerror) Str {
    return switch (err) {
        error.MissingManifest => "No flint.toml in this directory. Run 'flint init' to start a project.",
        error.MissingSourceDirectory => "Missing src/ directory. Add src/main.fl or src/api.fl.",
        error.InvalidProjectName => "Invalid project name. Use --name with ASCII letters, digits, '_' or '-', starting with a letter or digit.",
        error.DirectoryExists => "Destination already exists. Use 'flint init' in an existing directory.",
        error.ProjectExists => "This directory already contains flint.toml.",
        error.AmbiguousTarget => "Found both src/main.fl and src/api.fl. Choose --bin or --lib.",
        error.InvalidSource => "The source path must be a regular file.",
        error.UnsafeGitIgnore => "Refusing to modify a linked or non-regular .gitignore.",
        error.GitNotFound => "Git was not found. Install Git or retry with 'flint init --vcs none' in this directory.",
        error.GitInitFailed => "Git initialization failed. Retry with 'flint init' after correcting the Git configuration.",
        else => @errorName(err),
    };
}

const overview =
    \\usage: flint <command> [options]
    \\
    \\  new        Create a project in a new directory
    \\  init       Initialize a project using existing sources
    \\  fmt        Format project sources or check their formatting
    \\  check      Check the project without building it
    \\  build      Build an executable or C library
    \\  run        Build and run the program
    \\  clean      Remove generated project files
    \\  watch      Rebuild after source changes
    \\  editor     Check unsaved edits over standard input
    \\  lsp        Run the language server over standard input and output
    \\  interpret  Evaluate the checked program
    \\  core       Print Core IR
    \\  owned      Print Owned IR
    \\
    \\Use 'flint <command> --help' for usage or 'flint --version' for the compiler version.
    \\
;

fn help(command: Str) Str {
    const options = " [--bin|--lib] [--name <name>] [--vcs git|none]\n";
    if (eql(u8, command, "new")) return "usage: flint new <path>" ++ options;
    if (eql(u8, command, "init")) return "usage: flint init [path]" ++ options;
    if (eql(u8, command, "fmt")) return "usage: flint fmt [--check]\n";
    if (eql(u8, command, "build")) return comptime "usage: flint build [--release] [--target " ++ flint.Target.host.name() ++ "|aarch64-linux-musl] [--lib [--header]] [--timings]\n";
    if (eql(u8, command, "run")) return "usage: flint run [--release] [-- args...]\n";
    if (eql(u8, command, "watch")) return "usage: flint watch [--stdio] [--lib [--header]]\n";
    inline for (.{ "editor", "check" }) |name| if (eql(u8, command, name)) return "usage: flint " ++ name ++ " [--lib]\n";
    inline for (.{ "clean", "interpret", "core", "owned", "lsp" }) |name| if (eql(u8, command, name)) return "usage: flint " ++ name ++ "\n";
    return overview;
}

fn usage(command: Str) u8 {
    std.debug.print("{s}", .{help(command)});
    return 2;
}

fn unexpected(command: Str, arg: Str) u8 {
    std.debug.print("{s}unexpected argument '{s}'\n", .{ help(command), arg });
    return 2;
}

fn printWarning(warning: flint.Warning) void {
    const loc = warning.loc;
    std.debug.print("{s}:{d}:{d}: warning: {s}\n", .{ loc.path, loc.line, loc.column, warning.message });
}

fn dispatch(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) return usage("");
    const command = args[1];
    if (args.len == 2 and eql(u8, command, "--version")) {
        try std.Io.File.stdout().writeStreamingAll(init.io, "flint 0.19.6\n");
        return 0;
    }
    if (args.len <= 3 and eql(u8, args[args.len - 1], "--help")) {
        const text = help(command);
        if (args.len == 3 and eql(u8, text, overview)) return usage("");
        try std.Io.File.stdout().writeStreamingAll(init.io, text);
        return 0;
    }
    if (eql(u8, command, "lsp")) {
        if (args.len != 2) return unexpected(command, args[2]);
        return @import("lsp.zig").serve(init.io);
    }
    const new = eql(u8, command, "new");
    if (new or eql(u8, command, "init")) {
        var path: ?Str = null;
        var name: ?Str = null;
        var library: ?bool = null;
        var vcs: @import("vcs.zig").Mode = .auto;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (eql(u8, arg, "--bin") or eql(u8, arg, "--lib")) {
                if (library != null) return usage(command);
                library = eql(u8, arg, "--lib");
            } else if (eql(u8, arg, "--name") or eql(u8, arg, "--vcs")) {
                i += 1;
                if (i == args.len or std.mem.startsWith(u8, args[i], "-")) return usage(command);
                if (eql(u8, arg, "--name") and name == null) {
                    name = args[i];
                } else if (eql(u8, arg, "--vcs") and vcs == .auto) {
                    vcs = if (eql(u8, args[i], "git")) .git else if (eql(u8, args[i], "none")) .none else return usage(command);
                } else return usage(command);
            } else if (path == null and arg.len > 0 and arg[0] != '-') {
                path = arg;
            } else return usage(command);
        }
        const dest = path orelse if (new) return usage(command) else ".";
        @import("scaffold.zig").create(a, init.io, dest, new, name, library, vcs) catch |err| {
            std.debug.print("flint {s}: {s}: {s}\n", .{ command, dest, diagnostic(err) });
            return 1;
        };
        std.debug.print("{s} Flint project in {s}\n", .{ if (new) "Created" else "Initialized", dest });
        return 0;
    }
    if (eql(u8, command, "fmt")) {
        if (args.len > 3 or (args.len == 3 and !eql(u8, args[2], "--check"))) return usage(command);
        return formatProject(a, init.io, args.len == 3);
    }
    if (eql(u8, command, "clean")) {
        if (args.len != 2) return usage(command);
        // Cleaning must still work when src/ is missing or cannot parse.
        const text = try flint.readManifest(a, init.io);
        var d = flint.Diagnostic{ .allocator = a };
        const manifest = flint.parseManifest(&d, text) catch |err| {
            std.debug.print("{s}\n", .{if (d.message.len > 0) d.message else diagnostic(err)});
            return 1;
        };
        try @import("clean.zig").clean(a, init.io, manifest.name);
        return 0;
    }
    const editor = eql(u8, command, "editor");
    const check = eql(u8, command, "check");
    var session = flint.Session.init(init.io, editor or check);
    defer session.deinit();
    // Unlike the editor, a one-shot check has no next request to reuse typed bodies.
    session.cache_checks = !check;
    if (editor or eql(u8, command, "watch")) {
        // Session.execute (compiler.zig) validates exports even for .check,
        // but only a watch build can publish a header via exports.publish.
        var stdio = editor;
        for (args[2..]) |arg| {
            if (eql(u8, arg, "--stdio") and !stdio) {
                stdio = true;
            } else if (eql(u8, arg, "--lib") and !session.library) {
                session.library = true;
            } else if (eql(u8, arg, "--header") and !editor and !session.header) {
                session.header = true;
            } else return unexpected(command, arg);
        }
        if (session.header and !session.library) return usage(command);
        if (stdio) try serve(&session) else try watch(&session);
        return 0;
    }
    const cmd = std.meta.stringToEnum(flint.Action, command) orelse return usage(command);
    var timings = false;
    var target: ?flint.Target = null;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (cmd == .run and eql(u8, arg, "--")) {
            session.run_args = args[i + 1 ..];
            break;
        }
        if (eql(u8, arg, "--release") and !session.release and (cmd == .build or cmd == .run)) {
            session.release = true;
            continue;
        }
        if ((cmd == .build or cmd == .check) and eql(u8, arg, "--lib") and !session.library) {
            session.library = true;
            continue;
        }
        if (cmd != .build) return unexpected(command, arg);
        if (eql(u8, arg, "--target") and target == null) {
            i += 1;
            if (i == args.len) return usage(command);
            inline for (.{ flint.Target.host, flint.Target.aarch64_linux_musl }) |candidate| {
                if (eql(u8, args[i], candidate.name())) target = candidate;
            }
            if (target == null) {
                std.debug.print("unsupported --target '{s}'\n", .{args[i]});
                return usage(command);
            }
        } else if (eql(u8, arg, "--header") and !session.header) {
            session.header = true;
        } else if (eql(u8, arg, "--timings") and !timings) {
            timings = true;
        } else return unexpected(command, arg);
    }
    if (session.header and !session.library) return usage(command);
    if (target) |selected| {
        if (selected == .aarch64_linux_musl and (!session.release or session.library)) {
            std.debug.print("--target aarch64-linux-musl requires --release and does not support --lib\n", .{});
            return usage(command);
        }
        session.cache.target = selected;
    }
    session.on_warning = printWarning;
    const result = try session.compile(a, try flint.Snapshot.read(a, init.io), cmd, .{});
    if (!result.ok) std.debug.print("{s}\n", .{result.diagnostic});
    if (timings) {
        inline for (@typeInfo(flint.Report).@"struct".field_names) |field| {
            if (comptime std.mem.endsWith(u8, field, "_ns")) std.debug.print(field ++ "={d}\n", .{@field(result, field)});
        }
        std.debug.print("functions={d}\nparsed={d}\nbytes_written={d}\n", .{ result.functions, result.parsed, result.bytes_written });
        std.debug.print("checked={s}\ngenerated={s}\n", .{ try std.mem.join(a, ",", result.checked), try std.mem.join(a, ",", result.generated) });
        for (session.cache.checks.items) |e| std.debug.print("check.{s}={s}\n", .{ e.symbol, e.reason });
        for (session.cache.generations.items) |e| std.debug.print("generate.{s}={s}\n", .{ e.symbol, e.reason });
    }
    return result.status;
}

fn formatProject(a: std.mem.Allocator, io: std.Io, check: bool) !u8 {
    const cwd = std.Io.Dir.cwd();
    // Snapshot skips links below src, but follows the root directory itself.
    const src = cwd.openDir(io, "src", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.MissingSourceDirectory,
        else => return err,
    };
    src.close(io);
    const disk = try flint.Snapshot.read(a, io);
    var d = flint.Diagnostic{ .allocator = a };
    _ = flint.parseManifest(&d, disk.manifest) catch |err| {
        std.debug.print("{s}\n", .{if (d.message.len > 0) d.message else diagnostic(err)});
        return 1;
    };
    // Finish syntax validation for the entire snapshot before the first write.
    var edits: std.ArrayList(struct { path: Str, text: Str }) = .empty;
    for (disk.files) |file| {
        const text = flint.format(a, &d, file.path, file.text) catch |err| {
            std.debug.print("{s}\n", .{if (d.message.len > 0) d.message else diagnostic(err)});
            return 1;
        };
        if (!eql(u8, text, file.text)) try edits.append(a, .{ .path = file.path, .text = text });
    }
    for (edits.items) |edit| {
        if (!check) {
            const stat = try cwd.statFile(io, edit.path, .{ .follow_symlinks = false });
            if (stat.kind != .file) return error.InvalidSource;
            var tmp = try cwd.createFileAtomic(io, edit.path, .{ .replace = true, .permissions = .fromMode(0o600) });
            defer tmp.deinit(io);
            try tmp.file.writeStreamingAll(io, edit.text);
            // Creation applies the process umask, which may remove group access.
            try tmp.file.setPermissions(io, .fromMode(stat.permissions.toMode() & 0o777));
            try tmp.replace(io);
        }
        try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(a, "{s}\n", .{edit.path}));
    }
    return @intFromBool(check and edits.items.len != 0);
}

fn request(session: *flint.Session, a: std.mem.Allocator, line: Str) !flint.Report {
    const disk = try flint.Snapshot.read(a, session.io);
    if (!session.editor) return session.compile(a, disk, .build, .{});
    const overlay = try std.json.parseFromSliceLeaky(flint.Overlay, a, line, .{});
    return session.compile(a, disk, .check, overlay);
}

// Newline framing lets an editor pipeline checks without ever creating a
// source file on disk. One bad revision must not tear down the session.
fn serve(session: *flint.Session) !void {
    var in_buf: [4096]u8 = undefined;
    var out_buf: [4096]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(session.io, &in_buf);
    var output = std.Io.File.stdout().writerStreaming(session.io, &out_buf);
    const r = &input.interface;
    while (true) {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var line = std.Io.Writer.Allocating.init(a);
        const n = try r.streamDelimiterEnding(&line.writer, '\n');
        if (r.bufferedLen() != 0) r.toss(1) else if (n == 0) return;
        const result = request(session, a, line.written()) catch |err| flint.Report{ .ok = false, .status = 1, .diagnostic = diagnostic(err) };
        try std.json.Stringify.value(result, .{}, &output.interface);
        try output.interface.writeByte('\n');
        try output.interface.flush();
    }
}

// Compare complete revisions, not mtimes. Atomic editor saves, missed
// notifications and file removals all have the same recovery path.
fn watch(session: *flint.Session) !void {
    session.on_warning = printWarning;
    var previous: ?flint.Snapshot = null;
    var headers: ?[32]u8 = null;
    var saved = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer saved.deinit();
    var last_error: ?anyerror = null;
    var retry = false;
    var polls: u8 = 0;
    while (true) : (try session.io.sleep(.fromMilliseconds(100), .awake)) {
        var revision = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer revision.deinit();
        const disk = flint.Snapshot.read(revision.allocator(), session.io) catch |err| {
            if (last_error == null or last_error.? != err) std.debug.print("{s}\n", .{diagnostic(err)});
            last_error = err;
            previous = null;
            continue;
        };
        last_error = null;
        // Keep editor saves responsive, but avoid launching Clang ten
        // times a second per C library. Retry failed publications on the
        // slower clock: a linker or library can recover without a save.
        const unchanged = if (previous) |old| old.same(disk) else false;
        if (unchanged) {
            polls += 1;
            if (polls < 10) continue;
        }
        polls = 0;
        const current = flint.headerRevision(revision.allocator(), session.io, disk.manifest) catch null;
        if (unchanged and !retry and std.meta.eql(headers, current)) continue;
        headers = current;
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const result = try session.compile(scratch.allocator(), disk, .build, .{});
        retry = result.retry;
        if (result.ok) std.debug.print("built: {d} checked, {d} generated, {d} ns linking\n", .{ result.checked.len, result.generated.len, result.link_ns }) else std.debug.print("{s}\n", .{result.diagnostic});
        std.mem.swap(std.heap.ArenaAllocator, &saved, &revision);
        previous = disk;
    }
}
