const std = @import("std");
const flint = @import("flint");
const diag = flint.diagnostics;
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
    \\  lint       Report likely mistakes in a checked project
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
    const diag_opts = " [--format human|compact|json] [--color auto|always|never] [--max-errors <n>]";
    if (eql(u8, command, "new")) return "usage: flint new <path>" ++ options;
    if (eql(u8, command, "init")) return "usage: flint init [path]" ++ options;
    if (eql(u8, command, "fmt")) return "usage: flint fmt [--check]" ++ diag_opts ++ "\n";
    const c = " [--verbose] [--system-libs] [--c-provider <name>=system|bundled]...";
    if (eql(u8, command, "build")) return comptime "usage: flint build [--release] [--target " ++ flint.Target.host.name() ++ "|aarch64-linux-musl] [--lib [--header]] [--timings]" ++ c ++ diag_opts ++ "\n";
    if (eql(u8, command, "run")) return "usage: flint run [--release]" ++ c ++ diag_opts ++ " [-- args...]\n";
    if (eql(u8, command, "watch")) return "usage: flint watch [--stdio] [--lib [--header]]" ++ c ++ diag_opts ++ "\n";
    if (eql(u8, command, "check")) return "usage: flint check [--lib]" ++ c ++ diag_opts ++ "\n";
    if (eql(u8, command, "lint")) return "usage: flint lint [--lib] [--fix] [--allow|--warn|--deny <rule or group>]..." ++ c ++ diag_opts ++ "\n";
    if (eql(u8, command, "editor")) return "usage: flint editor [--lib]\n";
    inline for (.{ "clean", "interpret", "core", "owned" }) |name| if (eql(u8, command, name)) return "usage: flint " ++ name ++ diag_opts ++ "\n";
    if (eql(u8, command, "lsp")) return "usage: flint lsp\n";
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

const Output = struct {
    format: diag.Format = .human,
    use_color: bool = false,

    fn renderEntry(self: Output, a: std.mem.Allocator, entry: diag.Entry, snapshot: ?flint.Snapshot) void {
        var sources: []diag.SourceFile = &.{};
        var manifest: Str = "";
        if (snapshot) |snap| {
            manifest = snap.manifest;
            if (a.alloc(diag.SourceFile, snap.files.len)) |items| {
                for (snap.files, items) |f, *dst| dst.* = .{ .path = f.path, .text = f.text };
                sources = items;
            } else |_| {}
        }
        const text = diag.render(a, entry, sources, manifest, self.format, self.use_color) catch {
            std.debug.print("{s}\n", .{entry.message});
            return;
        };
        std.debug.print("{s}", .{text});
    }

    fn collectLabels(a: std.mem.Allocator, original: ?flint.Loc, original_message: Str, extra: []const flint.SecondaryLabel) []const diag.Label {
        const count = extra.len + @intFromBool(original != null);
        if (count == 0) return &.{};
        const out = a.alloc(diag.Label, count) catch return &.{};
        var idx: usize = 0;
        if (original) |orig| {
            const msg = if (original_message.len != 0) original_message else "first declared here";
            out[idx] = .{ .path = orig.path, .line = orig.line, .column = orig.column, .message = msg };
            idx += 1;
        }
        for (extra) |lbl| {
            out[idx] = .{ .path = lbl.loc.path, .line = lbl.loc.line, .column = lbl.loc.column, .message = lbl.message };
            idx += 1;
        }
        return out;
    }

    fn renderIssue(self: Output, a: std.mem.Allocator, issue: flint.Issue, snapshot: ?flint.Snapshot) void {
        const labels = collectLabels(a, issue.original, issue.original_message, issue.labels);
        const reason = if (issue.reason.len > 0) issue.reason else issue.message;
        self.renderEntry(a, .{
            .code = issue.code,
            .path = if (issue.location) |loc| loc.path else "",
            .line = if (issue.location) |loc| loc.line else 0,
            .column = if (issue.location) |loc| loc.column else 0,
            .message = reason,
            .hint = issue.hint,
            .labels = labels,
        }, snapshot);
    }

    fn renderDiagnostic(self: Output, a: std.mem.Allocator, d: *const flint.Diagnostic, fallback: Str, snapshot: ?flint.Snapshot) void {
        if (d.issues.items.len != 0) {
            for (d.issues.items, 0..) |issue, idx| {
                if (idx > 0 and self.format == .human) std.debug.print("\n", .{});
                self.renderIssue(a, issue, snapshot);
            }
            return;
        }
        const labels = collectLabels(a, d.original, d.original_message, d.labels);
        const reason = if (d.reason.len > 0) d.reason else if (d.message.len > 0) d.message else fallback;
        self.renderEntry(a, .{
            .code = d.code,
            .path = if (d.location) |loc| loc.path else "",
            .line = if (d.location) |loc| loc.line else 0,
            .column = if (d.location) |loc| loc.column else 0,
            .message = reason,
            .hint = d.hint,
            .labels = labels,
        }, snapshot);
    }

    fn renderReport(self: Output, a: std.mem.Allocator, result: flint.Report, snapshot: flint.Snapshot) void {
        if (result.issues.len != 0) {
            for (result.issues, 0..) |issue, idx| {
                if (idx > 0 and self.format == .human) std.debug.print("\n", .{});
                self.renderIssue(a, issue, snapshot);
            }
            return;
        }
        const labels = collectLabels(a, result.original, result.original_message, result.labels);
        self.renderEntry(a, .{
            .code = result.code,
            .path = if (result.location) |loc| loc.path else "",
            .line = if (result.location) |loc| loc.line else 0,
            .column = if (result.location) |loc| loc.column else 0,
            .message = if (result.reason.len > 0) result.reason else result.diagnostic,
            .hint = result.hint,
            .labels = labels,
        }, snapshot);
    }

    fn emitWarning(ctx: *anyopaque, warning: flint.Warning, snapshot: flint.Snapshot) void {
        const self: *const Output = @ptrCast(@alignCast(ctx));
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        self.renderEntry(arena.allocator(), .{
            .severity = .warning,
            .path = warning.loc.path,
            .line = warning.loc.line,
            .column = warning.loc.column,
            .length = @intCast(warning.width),
            .message = warning.message,
            .deprecated = warning.deprecated,
        }, snapshot);
    }
};

fn parseDiagFlag(args: []const Str, i: *usize, format: *?diag.Format, color: *?diag.Color, max_errors: *?usize) enum { none, ok, invalid } {
    const arg = args[i.*];
    if (eql(u8, arg, "--format")) {
        if (format.* != null or i.* + 1 >= args.len) return .invalid;
        i.* += 1;
        format.* = diag.parseFormat(args[i.*]) orelse return .invalid;
        return .ok;
    }
    if (std.mem.startsWith(u8, arg, "--format=")) {
        if (format.* != null) return .invalid;
        format.* = diag.parseFormat(arg["--format=".len..]) orelse return .invalid;
        return .ok;
    }
    if (eql(u8, arg, "--color")) {
        if (color.* != null or i.* + 1 >= args.len) return .invalid;
        i.* += 1;
        color.* = diag.parseColor(args[i.*]) orelse return .invalid;
        return .ok;
    }
    if (std.mem.startsWith(u8, arg, "--color=")) {
        if (color.* != null) return .invalid;
        color.* = diag.parseColor(arg["--color=".len..]) orelse return .invalid;
        return .ok;
    }
    if (eql(u8, arg, "--max-errors")) {
        if (max_errors.* != null or i.* + 1 >= args.len) return .invalid;
        i.* += 1;
        max_errors.* = std.fmt.parseUnsigned(usize, args[i.*], 10) catch return .invalid;
        return .ok;
    }
    if (std.mem.startsWith(u8, arg, "--max-errors=")) {
        if (max_errors.* != null) return .invalid;
        max_errors.* = std.fmt.parseUnsigned(usize, arg["--max-errors=".len..], 10) catch return .invalid;
        return .ok;
    }
    return .none;
}

// C provider and diagnostic options shared by build, run, check and watch.
// Returns false for an argument these options do not own.
fn cOption(a: std.mem.Allocator, session: *flint.Session, providers: *std.ArrayList(flint.c_recipe.Override), args: []const Str, i: *usize) !bool {
    const arg = args[i.*];
    if (eql(u8, arg, "--verbose") and !session.verbose) {
        session.verbose = true;
    } else if (eql(u8, arg, "--system-libs") and !session.c_options.system_libs) {
        session.c_options.system_libs = true;
    } else if (eql(u8, arg, "--c-provider")) {
        i.* += 1;
        if (i.* == args.len) return error.Usage;
        const value = args[i.*];
        const sep = std.mem.findScalar(u8, value, '=') orelse return error.Usage;
        const provider = std.meta.stringToEnum(flint.c_recipe.Override.Provider, value[sep + 1 ..]) orelse return error.Usage;
        if (sep == 0) return error.Usage;
        try providers.append(a, .{ .name = value[0..sep], .provider = provider });
        session.c_options.providers = providers.items;
    } else return false;
    return true;
}

fn dispatch(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) return usage("");
    const command = args[1];
    if (args.len == 2 and eql(u8, command, "--version")) {
        try std.Io.File.stdout().writeStreamingAll(init.io, "flint 0.22.0\n");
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
        var check_only = false;
        var format_opt: ?diag.Format = null;
        var color_opt: ?diag.Color = null;
        var max_errors_opt: ?usize = null;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            if (eql(u8, args[i], "--check") and !check_only) {
                check_only = true;
            } else switch (parseDiagFlag(args, &i, &format_opt, &color_opt, &max_errors_opt)) {
                .ok => {},
                .invalid, .none => return usage(command),
            }
        }
        const out = Output{ .format = format_opt orelse .human, .use_color = diag.shouldColor(color_opt orelse .auto) };
        return formatProject(a, init.io, check_only, out);
    }
    if (eql(u8, command, "clean")) {
        var format_opt: ?diag.Format = null;
        var color_opt: ?diag.Color = null;
        var max_errors_opt: ?usize = null;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            switch (parseDiagFlag(args, &i, &format_opt, &color_opt, &max_errors_opt)) {
                .ok => {},
                .invalid, .none => return usage(command),
            }
        }
        const out = Output{ .format = format_opt orelse .human, .use_color = diag.shouldColor(color_opt orelse .auto) };
        // Cleaning must still work when src/ is missing or cannot parse.
        const text = try flint.readManifest(a, init.io);
        var d = flint.Diagnostic{ .allocator = a, .max_errors = max_errors_opt orelse 10 };
        const manifest = flint.parseManifest(&d, text) catch |err| {
            out.renderDiagnostic(a, &d, diagnostic(err), .{ .manifest = text, .files = &.{} });
            return 1;
        };
        try @import("clean.zig").clean(a, init.io, manifest.name);
        return 0;
    }
    const editor = eql(u8, command, "editor");
    const check = eql(u8, command, "check");
    const lint = eql(u8, command, "lint");
    var session = flint.Session.init(init.io, editor or check or lint);
    defer session.deinit();
    var providers: std.ArrayList(flint.c_recipe.Override) = .empty;
    // Unlike the editor, a one-shot check has no next request to reuse typed bodies.
    session.cache_checks = !check and !lint;
    if (lint) {
        var fix = false;
        var overrides: std.ArrayList(LintOverride) = .empty;
        var format_opt: ?diag.Format = null;
        var color_opt: ?diag.Color = null;
        var max_errors_opt: ?usize = null;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (cOption(a, &session, &providers, args, &i) catch return usage(command)) continue;
            if (eql(u8, arg, "--lib") and !session.library) {
                session.library = true;
            } else if (eql(u8, arg, "--fix") and !fix) {
                fix = true;
            } else if (eql(u8, arg, "--allow") or eql(u8, arg, "--warn") or eql(u8, arg, "--deny")) {
                i += 1;
                if (i == args.len) return usage(command);
                var probe: flint.lint.Policy = .{};
                if (!probe.set(args[i], .allow)) {
                    std.debug.print("unknown lint rule or group '{s}'\n{s}\n", .{ args[i], try flint.lint.Policy.known(a) });
                    return 2;
                }
                try overrides.append(a, .{ .name = args[i], .level = flint.lint.parseLevel(arg[2..]).? });
            } else switch (parseDiagFlag(args, &i, &format_opt, &color_opt, &max_errors_opt)) {
                .ok => {},
                .invalid => return usage(command),
                .none => return unexpected(command, arg),
            }
        }
        session.max_errors = max_errors_opt orelse 10;
        const out = Output{ .format = format_opt orelse .human, .use_color = diag.shouldColor(color_opt orelse .auto) };
        return lintProject(a, &session, out, overrides.items, fix);
    }
    if (editor or eql(u8, command, "watch")) {
        // Session.execute (compiler.zig) validates exports even for .check,
        // but only a watch build can publish a header via exports.publish.
        var stdio = editor;
        var format_opt: ?diag.Format = null;
        var color_opt: ?diag.Color = null;
        var max_errors_opt: ?usize = null;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (!editor and (cOption(a, &session, &providers, args, &i) catch return usage(command))) continue;
            if (eql(u8, arg, "--stdio") and !stdio) {
                stdio = true;
            } else if (eql(u8, arg, "--lib") and !session.library) {
                session.library = true;
            } else if (eql(u8, arg, "--header") and !editor and !session.header) {
                session.header = true;
            } else if (!editor) {
                switch (parseDiagFlag(args, &i, &format_opt, &color_opt, &max_errors_opt)) {
                    .ok => {},
                    .invalid => return usage(command),
                    .none => return unexpected(command, arg),
                }
            } else return unexpected(command, arg);
        }
        if (session.header and !session.library) return usage(command);
        session.max_errors = max_errors_opt orelse 10;
        var out = Output{ .format = format_opt orelse .human, .use_color = diag.shouldColor(color_opt orelse .auto) };
        if (stdio) try serve(&session) else try watch(&session, &out);
        return 0;
    }
    const cmd = std.meta.stringToEnum(flint.Action, command) orelse return usage(command);
    var timings = false;
    var target: ?flint.Target = null;
    var format_opt: ?diag.Format = null;
    var color_opt: ?diag.Color = null;
    var max_errors_opt: ?usize = null;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (cmd == .run and eql(u8, arg, "--")) {
            session.run_args = args[i + 1 ..];
            break;
        }
        switch (parseDiagFlag(args, &i, &format_opt, &color_opt, &max_errors_opt)) {
            .ok => continue,
            .invalid => return usage(command),
            .none => {},
        }
        if (eql(u8, arg, "--release") and !session.release and (cmd == .build or cmd == .run)) {
            session.release = true;
            continue;
        }
        if ((cmd == .build or cmd == .check) and eql(u8, arg, "--lib") and !session.library) {
            session.library = true;
            continue;
        }
        if ((cmd == .build or cmd == .run or cmd == .check) and (cOption(a, &session, &providers, args, &i) catch return usage(command))) continue;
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
    session.max_errors = max_errors_opt orelse 10;
    var out = Output{ .format = format_opt orelse .human, .use_color = diag.shouldColor(color_opt orelse .auto) };
    session.on_warning = .{ .context = @ptrCast(&out), .emit = Output.emitWarning };
    const snapshot = try flint.Snapshot.read(a, init.io);
    const result = try session.compile(a, snapshot, cmd, .{});
    if (!result.ok) out.renderReport(a, result, snapshot);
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

fn formatProject(a: std.mem.Allocator, io: std.Io, check: bool, out: Output) !u8 {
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
        out.renderDiagnostic(a, &d, diagnostic(err), disk);
        return 1;
    };
    // Finish syntax validation for the entire snapshot before the first write.
    var edits: std.ArrayList(struct { path: Str, text: Str }) = .empty;
    for (disk.files) |file| {
        const text = flint.format(a, &d, file.path, file.text) catch |err| {
            out.renderDiagnostic(a, &d, diagnostic(err), disk);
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
fn watch(session: *flint.Session, out: *Output) !void {
    session.on_warning = .{ .context = @ptrCast(out), .emit = Output.emitWarning };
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
        // Includes pkg-config results and selected C sources with their headers.
        const current = session.cRevision(revision.allocator(), disk.manifest) catch null;
        if (unchanged and !retry and std.meta.eql(headers, current)) continue;
        headers = current;
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const result = try session.compile(scratch.allocator(), disk, .build, .{});
        retry = result.retry;
        if (result.ok) std.debug.print("built: {d} checked, {d} generated, {d} ns linking\n", .{ result.checked.len, result.generated.len, result.link_ns }) else out.renderReport(scratch.allocator(), result, disk);
        std.mem.swap(std.heap.ArenaAllocator, &saved, &revision);
        previous = disk;
    }
}

const LintOverride = struct { name: Str, level: flint.lint.Level };

fn renderFinding(out: Output, a: std.mem.Allocator, f: flint.lint.Finding, snapshot: flint.Snapshot) void {
    const id = @tagName(f.id);
    const message = if (out.format == .compact) std.fmt.allocPrint(a, "{s} [{s}]", .{ f.message, id }) catch f.message else f.message;
    out.renderEntry(a, .{
        .code = id,
        .title = flint.lint.rule(f.id).title,
        .severity = if (f.level == .deny) .@"error" else .warning,
        .path = f.path,
        .line = f.line,
        .column = f.column,
        .length = if (f.end_line == f.line and f.end_column > f.column) f.end_column - f.column else 0,
        .message = message,
        .hint = f.hint,
    }, snapshot);
}

// Lint runs a check-only compile. Warnings alone succeed; a denied finding,
// invalid [lint] settings or a compiler error fail.
fn lintProject(a: std.mem.Allocator, session: *flint.Session, out: Output, overrides: []const LintOverride, fix: bool) !u8 {
    const io = session.io;
    var snapshot = try flint.Snapshot.read(a, io);
    var d = flint.Diagnostic{ .allocator = a };
    const manifest = flint.parseManifest(&d, snapshot.manifest) catch |err| {
        out.renderDiagnostic(a, &d, diagnostic(err), snapshot);
        return 1;
    };
    var policy = flint.lint.Policy.fromManifest(&d, manifest.lint) catch |err| {
        out.renderDiagnostic(a, &d, diagnostic(err), snapshot);
        return 1;
    };
    for (overrides) |o| _ = policy.set(o.name, o.level);
    var collector = flint.lint.Collector{ .policy = policy };
    session.lint = &collector;
    defer session.lint = null;
    var result = try session.compile(a, snapshot, .check, .{});
    var findings = try collector.finish(a);
    if (fix) fix: {
        if (!result.ok) {
            out.renderReport(a, result, snapshot);
            std.debug.print("flint lint --fix: fix the compiler error first; no files were changed\n", .{});
            return 1;
        }
        const original = snapshot.files;
        const files = try a.dupe(@TypeOf(original[0]), original);
        var changed: std.ArrayList(usize) = .empty;
        for (files, 0..) |*file, index| {
            var edits: std.ArrayList(flint.lint.Edit) = .empty;
            for (findings) |f| if (f.fix) |e| if (eql(u8, f.path, file.path)) try edits.append(a, e);
            if (edits.items.len == 0) continue;
            const applied = try flint.lint.apply(a, file.text, edits.items);
            if (eql(u8, applied.text, file.text)) continue;
            file.text = applied.text;
            try changed.append(a, index);
        }
        if (changed.items.len == 0) break :fix;
        // Recheck the proposed sources before touching the disk.
        const proposed = flint.Snapshot{ .manifest = snapshot.manifest, .files = files };
        var second = flint.lint.Collector{ .policy = policy };
        session.lint = &second;
        const recheck = try session.compile(a, proposed, .check, .{});
        if (!recheck.ok) {
            out.renderReport(a, recheck, proposed);
            std.debug.print("flint lint --fix: the fixed sources would not check; no files were changed\n", .{});
            return 1;
        }
        const after = try second.finish(a);
        for (after) |f| if (f.fix != null) {
            std.debug.print("flint lint --fix: a second pass would change {s} again; no files were changed\n", .{f.path});
            return 1;
        };
        const disk = try flint.Snapshot.read(a, io);
        for (changed.items) |index| {
            const path = original[index].path;
            const current = for (disk.files) |f| {
                if (eql(u8, f.path, path)) break f.text;
            } else null;
            if (current == null or !eql(u8, current.?, original[index].text)) {
                std.debug.print("flint lint --fix: {s} changed during lint; no files were changed\n", .{path});
                return 1;
            }
        }
        const cwd = std.Io.Dir.cwd();
        for (changed.items) |index| {
            const file = files[index];
            const stat = try cwd.statFile(io, file.path, .{ .follow_symlinks = false });
            if (stat.kind != .file) return error.InvalidSource;
            var tmp = try cwd.createFileAtomic(io, file.path, .{ .replace = true, .permissions = .fromMode(0o600) });
            defer tmp.deinit(io);
            try tmp.file.writeStreamingAll(io, file.text);
            try tmp.file.setPermissions(io, .fromMode(stat.permissions.toMode() & 0o777));
            try tmp.replace(io);
            try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(a, "{s}\n", .{file.path}));
        }
        snapshot = proposed;
        result = recheck;
        findings = after;
    }
    var denied = false;
    for (findings) |f| {
        renderFinding(out, a, f, snapshot);
        denied = denied or f.level == .deny;
    }
    if (!result.ok) out.renderReport(a, result, snapshot);
    return if (!result.ok or denied) 1 else 0;
}
