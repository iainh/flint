//! Resolve each [c.name] section into one recipe: the provider, header
//! preamble, compile arguments, sources and link arguments. cimport, foreign,
//! navigation, watch and publication all read C through these recipes.
const std = @import("std");
const m = @import("model.zig");
const project = @import("project.zig");
const Target = @import("target.zig").Target;
const Allocator = std.mem.Allocator;
const Str = m.Str;
const eql = std.mem.eql;
const starts = std.mem.startsWith;
const cwd = std.Io.Dir.cwd();

const manifest_loc = m.Loc{ .path = "flint.toml", .line = 1, .column = 1 };

/// Split a command line like a POSIX shell without running one: blanks
/// separate words, quotes group them and backslashes escape. Expansions,
/// substitutions and globs stay literal.
pub fn split(a: Allocator, text: Str) ![]const Str {
    var words: std.ArrayList(Str) = .empty;
    var word: std.ArrayList(u8) = .empty;
    var in_word = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        switch (c) {
            ' ', '\t', '\n', '\r' => if (in_word) {
                try words.append(a, try word.toOwnedSlice(a));
                in_word = false;
            },
            '\'' => {
                const end = std.mem.findScalarPos(u8, text, i + 1, '\'') orelse return error.MalformedQuoting;
                try word.appendSlice(a, text[i + 1 .. end]);
                i = end;
                in_word = true;
            },
            '"' => {
                i += 1;
                while (true) : (i += 1) {
                    if (i == text.len) return error.MalformedQuoting;
                    if (text[i] == '"') break;
                    if (text[i] == '\\' and i + 1 < text.len and std.mem.findScalar(u8, "\"\\$`\n", text[i + 1]) != null) {
                        i += 1;
                        if (text[i] == '\n') continue;
                    }
                    try word.append(a, text[i]);
                }
                in_word = true;
            },
            '\\' => {
                i += 1;
                if (i == text.len) return error.MalformedQuoting;
                if (text[i] != '\n') {
                    try word.append(a, text[i]);
                    in_word = true;
                }
            },
            else => {
                try word.append(a, c);
                in_word = true;
            },
        }
    }
    if (in_word) try words.append(a, try word.toOwnedSlice(a));
    return words.items;
}

pub const Var = enum { CLANG, CC, CPPFLAGS, CFLAGS, LDFLAGS, PKG_CONFIG };

const Pass = enum { compile, link };

// Flint owns the target, the output of each pass and the tools it loads.
// Reject options that change them rather than guessing what they mean.
fn forbidden(pass: Pass, arg: Str) ?Str {
    if (starts(u8, arg, "@")) return "response files are not supported";
    const abi = [_]Str{ "-m32", "-m16", "-mx32", "-target", "-funsigned-char", "-fsigned-char", "-fno-signed-char", "-fno-unsigned-char", "-fshort-enums", "-fshort-wchar", "-mbig-endian", "-mlittle-endian" };
    for (abi) |flag| if (eql(u8, arg, flag)) return "conflicts with Flint's target ABI";
    for ([_]Str{ "--target", "-mabi=", "-fpack-struct", "-mlong-double", "-m96bit-long-double", "-m128bit-long-double", "-malign-double" }) |prefix| if (starts(u8, arg, prefix)) return "conflicts with Flint's target ABI";
    for ([_]Str{ "-Xclang", "-mllvm", "-Xpreprocessor", "-Xassembler", "-load", "-wrapper", "-no-integrated-cpp" }) |flag| if (eql(u8, arg, flag)) return "controls the compiler's tools";
    for ([_]Str{ "-fplugin", "--config", "-B", "-specs", "--specs", "--driver-mode", "-ccc-", "--gcc-toolchain", "-fpass-plugin" }) |prefix| if (starts(u8, arg, prefix)) return "controls the compiler's tools";
    const outputs: []const Str = switch (pass) {
        .compile => &.{ "-c", "-S", "-E", "-M", "-MM", "-MD", "-MMD", "-MF", "-MT", "-MQ", "-MG", "-MP", "-o", "-x", "-shared", "-static", "-r", "-fsyntax-only", "-emit-llvm", "-include", "-imacros", "-save-temps", "-fpic", "-fPIC", "-fno-pic", "-fno-PIC", "-fno-pie", "-fno-PIE" },
        .link => &.{ "-c", "-S", "-E", "-o", "-x", "-shared", "-static", "-static-pie", "-r", "-nostdlib", "-nostartfiles", "-nodefaultlibs", "-no-pie", "-nopie" },
    };
    for (outputs) |flag| if (eql(u8, arg, flag)) return "changes the output mode";
    if (pass == .compile and (starts(u8, arg, "-flto") or starts(u8, arg, "-save-temps=") or starts(u8, arg, "-o"))) return "changes the output mode";
    return null;
}

/// Toolchain settings come from the environment, once per invocation or
/// session. They never change a recipe, only the commands that apply it.
pub const Toolchain = struct {
    clang: []const Str = &.{"clang"},
    cc: ?[]const Str = null,
    cppflags: []const Str = &.{},
    cflags: []const Str = &.{},
    ldflags: []const Str = &.{},
    pkg_config: []const Str = &.{"pkg-config"},
    set: std.EnumSet(Var) = .empty,
    verbose: bool = false,

    pub fn fromEnv(a: Allocator, d: *m.Diagnostic) !Toolchain {
        var t = Toolchain{};
        inline for (comptime std.enums.values(Var)) |v| {
            const raw = std.mem.span(std.c.getenv(@tagName(v)) orelse "");
            if (std.mem.trim(u8, raw, " \t\r\n").len != 0) {
                const words = split(a, raw) catch return d.fail(manifest_loc, "environment variable {s}: malformed quoting in '{s}'", .{ @tagName(v), raw });
                const tool = v == .CLANG or v == .CC or v == .PKG_CONFIG;
                if (tool and (words.len == 0 or starts(u8, words[0], "-"))) return d.fail(manifest_loc, "environment variable {s}: expected a command, found '{s}'", .{ @tagName(v), raw });
                const args = if (tool) words[1..] else words;
                if (v != .PKG_CONFIG) for (args) |arg| if (forbidden(if (v == .CC or v == .LDFLAGS) .link else .compile, arg)) |why|
                    return d.fail(manifest_loc, "environment variable {s}: unsupported flag '{s}' ({s})", .{ @tagName(v), arg, why });
                switch (v) {
                    .CLANG => t.clang = words,
                    .CC => t.cc = words,
                    .CPPFLAGS => t.cppflags = words,
                    .CFLAGS => t.cflags = words,
                    .LDFLAGS => t.ldflags = words,
                    .PKG_CONFIG => t.pkg_config = words,
                }
                t.set.insert(v);
            }
        }
        return t;
    }

    /// CLANG, CPPFLAGS and CFLAGS reach Clang's reading of the headers.
    pub fn declarationsOverridden(t: Toolchain) bool {
        return t.set.contains(.CLANG) or t.set.contains(.CPPFLAGS) or t.set.contains(.CFLAGS);
    }

    pub fn customized(t: Toolchain) bool {
        return t.set.count() != 0;
    }

    /// Flags that apply to every native C pass, after the recipe's own.
    pub fn userFlags(t: Toolchain, a: Allocator) ![]const Str {
        return std.mem.concat(a, Str, &.{ t.cppflags, t.cflags });
    }

    /// The compile command prefix for a recipe: the same target, dialect,
    /// header search and definitions for imports, adapters and sources.
    pub fn compile(t: Toolchain, a: Allocator, target: Target, recipe: *const Recipe) ![]const Str {
        var argv: std.ArrayList(Str) = .empty;
        try argv.appendSlice(a, t.clang);
        try argv.appendSlice(a, &.{ target.clangArg(), "-std=c17" });
        try argv.appendSlice(a, recipe.cflags);
        try argv.appendSlice(a, t.cppflags);
        try argv.appendSlice(a, t.cflags);
        if (recipe.pthread) try argv.append(a, "-pthread");
        return argv.items;
    }

    pub fn linker(t: Toolchain, a: Allocator, default: Str) ![]const Str {
        return t.cc orelse a.dupe(Str, &.{default});
    }

    pub fn log(t: Toolchain, argv: []const Str) void {
        if (t.verbose) note("run: {f}", .{joined(argv)});
    }

    pub fn describe(t: Toolchain) void {
        if (!t.verbose) return;
        inline for (.{ .{ Var.CLANG, "clang", t.clang }, .{ Var.CC, "cc", t.cc orelse @as([]const Str, &.{"cc (clang when importing C)"}) }, .{ Var.PKG_CONFIG, "pkg-config", t.pkg_config } }) |tool| {
            const source = if (t.set.contains(tool[0])) "from " ++ @tagName(tool[0]) else "default";
            note("tool {s}: {f} ({s})", .{ tool[1], joined(tool[2]), source });
        }
        inline for (.{ Var.CPPFLAGS, Var.CFLAGS, Var.LDFLAGS }) |v| if (t.set.contains(v)) {
            const words = switch (v) {
                .CPPFLAGS => t.cppflags,
                .CFLAGS => t.cflags,
                else => t.ldflags,
            };
            note("{s}: {f}", .{ @tagName(v), joined(words) });
        };
    }
};

fn quote(w: *std.Io.Writer, arg: Str) !void {
    const plain = arg.len != 0 and for (arg) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "_+-./=:,@%", c) == null) break false;
    } else true;
    if (plain) return w.writeAll(arg);
    try w.writeByte('\'');
    for (arg) |c| if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
    try w.writeByte('\'');
}

const Joined = struct {
    words: []const Str,
    pub fn format(self: Joined, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.words, 0..) |word, i| {
            if (i != 0) try w.writeByte(' ');
            try quote(w, word);
        }
    }
};
fn joined(words: []const Str) Joined {
    return .{ .words = words };
}

pub fn note(comptime fmt: Str, args: anytype) void {
    std.debug.print("flint: " ++ fmt ++ "\n", args);
}

pub const Override = struct {
    pub const Provider = project.Provider;
    name: Str,
    provider: Provider,
};

/// Command-line provider choices. Watch and the editor reuse them for
/// every request in a session.
pub const Options = struct {
    system_libs: bool = false,
    providers: []const Override = &.{},
};

pub const Source = struct { path: Str, loc: m.Loc };

pub const Recipe = struct {
    name: Str,
    loc: m.Loc,
    headers: []const Str,
    /// headers + link only: keep the original -I. lookup and commands.
    legacy: bool,
    /// The translation unit prefix shared by the import probe and adapters.
    preamble: Str = "",
    cflags: []const Str = &.{},
    sources: []const Source = &.{},
    /// Link arguments in order: discovered libraries, then explicit names.
    libs: []const Str = &.{},
    /// Bare names from the active `link` field.
    link: []const Str = &.{},
    pthread: bool = false,
    pkg_config: ?Str = null,
    version: ?Str = null,
    provider: ?project.Provider = null,
    reason: Str = "",
    fields: project.Fields = .{},

    pub fn fromLegacy(a: Allocator, section: project.CSection) !Recipe {
        const libs = try a.alloc(Str, section.link.len);
        for (libs, section.link) |*arg, name| arg.* = try std.fmt.allocPrint(a, "-l{s}", .{name});
        return .{ .name = section.name, .loc = section.loc, .headers = section.headers, .legacy = true, .libs = libs, .link = section.link, .fields = section.fields };
    }

    /// A C wrapper or link input provides the definitions.
    pub fn implemented(r: Recipe) bool {
        return r.sources.len != 0 or r.libs.len != 0;
    }

    pub fn hash(r: Recipe, h: *std.crypto.hash.Blake3) void {
        field(h, r.name);
        field(h, if (r.legacy) "legacy" else "recipe");
        for (r.headers) |s| field(h, s);
        field(h, r.preamble);
        for (r.cflags) |s| field(h, s);
        for (r.sources) |s| field(h, s.path);
        for (r.libs) |s| field(h, s);
        field(h, if (r.pthread) "pthread" else "");
        field(h, r.version orelse "");
    }
};

/// Select one recipe per section, then resolve only that recipe's paths and
/// discovery. The inactive recipe is never inspected.
pub fn resolve(a: Allocator, io: std.Io, d: *m.Diagnostic, sections: []const project.CSection, toolchain: Toolchain, options: Options) ![]Recipe {
    for (options.providers, 0..) |o, i| {
        for (options.providers[0..i]) |earlier| if (eql(u8, earlier.name, o.name)) return d.fail(manifest_loc, "--c-provider names {s} more than once", .{o.name});
        const section = for (sections) |s| {
            if (eql(u8, s.name, o.name)) break s;
        } else return d.fail(manifest_loc, "--c-provider {s}: no [c.{s}] in flint.toml", .{ o.name, o.name });
        if (section.bundled == null) return d.fail(section.loc, "--c-provider {s}: [c.{s}] has no [c.{s}.bundled] recipe", .{ o.name, o.name, o.name });
        if (options.system_libs and o.provider == .bundled) return d.fail(section.loc, "--c-provider {s}=bundled conflicts with --system-libs", .{o.name});
    }
    const recipes = try a.alloc(Recipe, sections.len);
    for (sections, recipes) |section, *recipe| {
        if (section.legacy()) {
            recipe.* = try Recipe.fromLegacy(a, section);
            continue;
        }
        var provider: ?project.Provider = null;
        var reason: Str = "";
        if (section.bundled != null) {
            provider = section.provider orelse .system;
            reason = if (section.provider != null) "flint.toml provider" else "default";
            for (options.providers) |o| if (eql(u8, o.name, section.name)) {
                provider = o.provider;
                reason = "--c-provider";
            };
            if (options.system_libs) {
                provider = .system;
                reason = "--system-libs";
            }
        }
        recipe.* = .{ .name = section.name, .loc = section.loc, .headers = section.headers, .legacy = false, .provider = provider, .reason = reason };
        if (provider == .bundled) {
            const b = section.bundled.?;
            recipe.fields = b.fields;
            recipe.fields.headers = section.fields.headers;
            recipe.link = b.link;
            recipe.sources = try sourceList(a, b.sources, b.fields);
            recipe.cflags = try compileFlags(a, b.include_dirs, b.defines);
        } else {
            recipe.fields = section.fields;
            recipe.link = section.link;
            recipe.pkg_config = section.pkg_config;
            recipe.sources = try sourceList(a, section.sources, section.fields);
            recipe.cflags = try compileFlags(a, section.include_dirs, section.defines);
        }
        if (toolchain.verbose) if (provider) |p| note("c.{s}: provider {s} ({s})", .{ section.name, @tagName(p), reason });
    }
    // A bundled copy and an installed copy of the same library would
    // define the same symbols in one executable.
    for (sections, recipes) |section, recipe| {
        if (recipe.provider != .bundled) continue;
        const module = section.pkg_config orelse continue;
        for (recipes) |other| if (other.pkg_config) |wanted| if (eql(u8, wanted, module))
            return d.fail(other.fields.pkg_config.?, "[c.{s}] requests installed pkg-config module '{s}' while [c.{s}] uses its bundled recipe", .{ other.name, module, section.name });
    }
    var root_buf: ?Str = null;
    var seen: std.StringHashMapUnmanaged(Str) = .empty;
    for (sections, recipes) |section, *recipe| {
        if (recipe.legacy) continue;
        const root = root_buf orelse blk: {
            root_buf = try cwd.realPathFileAlloc(io, ".", a);
            break :blk root_buf.?;
        };
        const dirs = if (recipe.provider == .bundled) section.bundled.?.include_dirs else section.include_dirs;
        for (dirs) |dir| _ = try contained(a, io, d, root, recipe.fields.include_dirs.?, dir, .directory);
        for (recipe.sources) |source| {
            const real = try contained(a, io, d, root, source.loc, source.path, .file);
            const entry = try seen.getOrPut(a, real);
            if (entry.found_existing) return d.fail(source.loc, "C source '{s}' is also listed as '{s}'", .{ source.path, entry.value_ptr.* });
            entry.value_ptr.* = source.path;
        }
        if (recipe.pkg_config) |module| try discover(a, io, d, toolchain, recipe, module, section.min_version);
        recipe.libs = try std.mem.concat(a, Str, &.{ recipe.libs, try linkArgs(a, recipe.link) });
        recipe.preamble = try preamble(a, io, root, recipe, dirs);
    }
    return recipes;
}

fn sourceList(a: Allocator, paths: []const Str, fields: project.Fields) ![]const Source {
    const out = try a.alloc(Source, paths.len);
    for (out, paths) |*s, path| s.* = .{ .path = path, .loc = fields.sources.? };
    return out;
}

fn compileFlags(a: Allocator, dirs: []const Str, defines: []const Str) ![]const Str {
    var flags: std.ArrayList(Str) = .empty;
    for (dirs) |dir| try flags.append(a, try std.mem.concat(a, u8, &.{ "-I", dir }));
    for (defines) |define| try flags.append(a, try std.mem.concat(a, u8, &.{ "-D", define }));
    return flags.items;
}

fn linkArgs(a: Allocator, names: []const Str) ![]const Str {
    const libs = try a.alloc(Str, names.len);
    for (libs, names) |*arg, name| arg.* = try std.fmt.allocPrint(a, "-l{s}", .{name});
    return libs;
}

// Containment is checked on real paths: a symlink inside the project can
// still name a file outside it.
fn contained(a: Allocator, io: std.Io, d: *m.Diagnostic, root: Str, loc: m.Loc, path: Str, kind: std.Io.File.Kind) !Str {
    const what = if (kind == .file) "C source" else "include directory";
    const stat = cwd.statFile(io, path, .{}) catch |err| return d.fail(loc, "cannot read {s} '{s}': {s}", .{ what, path, @errorName(err) });
    if (stat.kind != kind) return d.fail(loc, "{s} '{s}' is not a {s}", .{ what, path, if (kind == .file) "regular file" else "directory" });
    const real = cwd.realPathFileAlloc(io, path, a) catch |err| return d.fail(loc, "cannot resolve {s} '{s}': {s}", .{ what, path, @errorName(err) });
    if (!starts(u8, real, root) or (real.len > root.len and real[root.len] != '/' and !eql(u8, root, "/"))) return d.fail(loc, "{s} '{s}' resolves outside the project", .{ what, path });
    return real;
}

// Installed headers use angle includes, so ./sqlite3.h cannot replace the
// installed one. A recipe with project files (sources or include
// directories) may name a project header that no include directory
// provides: use its absolute path in both the import probe and the adapter.
fn preamble(a: Allocator, io: std.Io, root: Str, recipe: *const Recipe, dirs: []const Str) !Str {
    var out: std.ArrayList(u8) = .empty;
    const local = recipe.sources.len != 0 or dirs.len != 0;
    for (recipe.headers) |header| {
        const explicit = local and !std.mem.containsAtLeast(u8, header, 1, "..") and for (dirs) |dir| {
            const candidate = try std.fs.path.join(a, &.{ dir, header });
            if (cwd.access(io, candidate, .{})) |_| break false else |_| {}
        } else if (cwd.statFile(io, header, .{})) |s| s.kind == .file else |_| false;
        if (explicit) {
            try out.print(a, "#include \"{s}/{s}\"\n", .{ root, header });
        } else try out.print(a, "#include <{s}>\n", .{header});
    }
    return out.items;
}

fn pkgRun(a: Allocator, io: std.Io, d: *m.Diagnostic, toolchain: Toolchain, recipe: *const Recipe, args: []const Str) !std.process.RunResult {
    const argv = try std.mem.concat(a, Str, &.{ toolchain.pkg_config, args });
    toolchain.log(argv);
    return std.process.run(a, io, .{ .argv = argv }) catch |err| d.fail(recipe.fields.pkg_config.?, "cannot run {s}: {s}", .{ toolchain.pkg_config[0], @errorName(err) });
}

fn discover(a: Allocator, io: std.Io, d: *m.Diagnostic, toolchain: Toolchain, recipe: *Recipe, module: Str, min_version: ?Str) !void {
    const loc = recipe.fields.pkg_config.?;
    const version = try pkgRun(a, io, d, toolchain, recipe, &.{ "--modversion", module });
    if (!version.term.success()) return d.fail(loc, "pkg-config module '{s}' for [c.{s}] not found: {s}", .{ module, recipe.name, std.mem.trim(u8, version.stderr, " \r\n") });
    recipe.version = std.mem.trim(u8, version.stdout, " \t\r\n");
    if (min_version) |floor| {
        const check = try pkgRun(a, io, d, toolchain, recipe, &.{ try std.mem.concat(a, u8, &.{ "--atleast-version=", floor }), module });
        if (!check.term.success()) return d.fail(recipe.fields.min_version.?, "[c.{s}] requires {s} >= {s}, found {s}", .{ recipe.name, module, floor, recipe.version.? });
    }
    var cflags: std.ArrayList(Str) = .empty;
    var libs: std.ArrayList(Str) = .empty;
    inline for (.{ "--cflags", "--libs" }, .{ &cflags, &libs }) |query, out| {
        const run = try pkgRun(a, io, d, toolchain, recipe, &.{ query, module });
        if (!run.term.success()) return d.fail(loc, "pkg-config {s} {s} failed: {s}", .{ query, module, std.mem.trim(u8, run.stderr, " \r\n") });
        const words = split(a, run.stdout) catch return d.fail(loc, "pkg-config {s} {s}: malformed quoting in '{s}'", .{ query, module, std.mem.trim(u8, run.stdout, " \r\n") });
        try metadata(a, d, loc, module, query, words, out, &recipe.pthread);
    }
    recipe.cflags = try std.mem.concat(a, Str, &.{ recipe.cflags, cflags.items });
    recipe.libs = libs.items;
    if (toolchain.verbose) note("c.{s}: pkg-config {s} {s}", .{ recipe.name, module, recipe.version.? });
}

// Installed metadata may add search paths, macros, libraries and threads.
// Anything else could change the target or load code into the compiler.
fn metadata(a: Allocator, d: *m.Diagnostic, loc: m.Loc, module: Str, query: Str, words: []const Str, out: *std.ArrayList(Str), pthread: *bool) !void {
    const allowed: []const Str = if (eql(u8, query, "--cflags")) &.{ "-I", "-isystem", "-idirafter", "-D", "-U" } else &.{ "-L", "-l" };
    var i: usize = 0;
    while (i < words.len) : (i += 1) {
        const word = words[i];
        if (eql(u8, word, "-pthread")) {
            pthread.* = true;
            continue;
        }
        if (starts(u8, word, "@")) return d.fail(loc, "response file '{s}' from pkg-config module '{s}' ({s}) is not supported", .{ word, module, query });
        for (allowed) |flag| {
            if (!starts(u8, word, flag)) continue;
            const value = if (word.len > flag.len) word[flag.len..] else blk: {
                i += 1;
                if (i == words.len) return d.fail(loc, "flag '{s}' from pkg-config module '{s}' ({s}) has no value", .{ word, module, query });
                break :blk words[i];
            };
            // "-isystemfoo" is spelled like "-I" + "systemfoo"; longest match wins.
            if (eql(u8, flag, "-I") and (starts(u8, word, "-isystem") or starts(u8, word, "-idirafter"))) continue;
            if (value.len == 0 or value[0] == '-' or value[0] == '@') return d.fail(loc, "unsupported flag '{s}' from pkg-config module '{s}' ({s})", .{ word, module, query });
            if ((eql(u8, flag, "-D") or eql(u8, flag, "-U")) and !project.validIdentifier(value[0 .. std.mem.findScalar(u8, value, '=') orelse value.len])) return d.fail(loc, "unsupported flag '{s}' from pkg-config module '{s}' ({s})", .{ word, module, query });
            try out.append(a, try std.mem.concat(a, u8, &.{ flag, value }));
            break;
        } else return d.fail(loc, "unsupported flag '{s}' from pkg-config module '{s}' ({s})", .{ word, module, query });
    }
}

/// Run a command with `input` on stdin. Clang reads the shared preamble
/// this way, so a project file cannot shadow an angle include.
pub fn runInput(a: Allocator, io: std.Io, argv: []const Str, input: Str) !std.process.RunResult {
    var child = try std.process.spawn(io, .{ .argv = argv, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
    defer child.kill(io);
    // The preamble is far smaller than a pipe buffer: write it before reading.
    child.stdin.?.writeStreamingAll(io, input) catch {};
    child.stdin.?.close(io);
    child.stdin = null;
    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    reader.init(a, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer reader.deinit();
    while (reader.fill(64, .none)) |_| {} else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try reader.checkAnyError();
    const term = try child.wait(io);
    return .{ .stdout = try reader.toOwnedSlice(0), .stderr = try reader.toOwnedSlice(1), .term = term };
}

/// Overrides can change how Clang reads a declaration. Check the effective
/// target, integer and pointer widths and plain char signedness against the
/// importer's ABI before trusting any declaration.
pub fn checkAbi(a: Allocator, io: std.Io, d: *m.Diagnostic, toolchain: Toolchain, target: Target) !void {
    const argv = try std.mem.concat(a, Str, &.{ toolchain.clang, &.{ target.clangArg(), "-std=c17" }, toolchain.cppflags, toolchain.cflags, &.{ "-dM", "-E", "-x", "c", "/dev/null" } });
    toolchain.log(argv);
    const run = std.process.run(a, io, .{ .argv = argv }) catch |err| return d.fail(manifest_loc, "cannot run {s}: {s}", .{ toolchain.clang[0], @errorName(err) });
    if (!run.term.success()) return d.fail(manifest_loc, "{s} failed checking the C ABI: {s}", .{ toolchain.clang[0], std.mem.trim(u8, run.stderr, " \r\n") });
    var macros = std.StringHashMap(Str).init(a);
    var lines = std.mem.tokenizeScalar(u8, run.stdout, '\n');
    while (lines.next()) |line| {
        if (!starts(u8, line, "#define ")) continue;
        const rest = line["#define ".len..];
        const space = std.mem.findScalar(u8, rest, ' ') orelse rest.len;
        try macros.put(rest[0..space], if (space < rest.len) rest[space + 1 ..] else "");
    }
    const arch: Str = switch (target) {
        .x86_64_linux_gnu => "__x86_64__",
        .aarch64_linux_gnu, .aarch64_linux_musl => "__aarch64__",
    };
    const expected = [_][2]Str{ .{ "__SIZEOF_POINTER__", "8" }, .{ "__SIZEOF_LONG__", "8" }, .{ "__SIZEOF_INT__", "4" }, .{ "__SIZEOF_SHORT__", "2" }, .{ "__SIZEOF_LONG_LONG__", "8" }, .{ "__CHAR_BIT__", "8" }, .{ arch, "1" }, .{ "__linux__", "1" }, .{ "__LP64__", "1" } };
    for (expected) |pair| {
        const found = macros.get(pair[0]) orelse "undefined";
        if (!eql(u8, found, pair[1])) return d.fail(manifest_loc, "C toolchain overrides change the ABI: {s} is {s}, but {s} requires {s}", .{ pair[0], found, target.name(), pair[1] });
    }
    const unsigned_char = target != .x86_64_linux_gnu;
    if (macros.contains("__CHAR_UNSIGNED__") != unsigned_char) return d.fail(manifest_loc, "C toolchain overrides change the signedness of plain char for {s}", .{target.name()});
}

/// Parse a Make dependency rule from -MD or -M: the prerequisites of the
/// single target, in order.
pub fn parseDeps(a: Allocator, text: Str) ![]const Str {
    var words: std.ArrayList(Str) = .empty;
    var word: std.ArrayList(u8) = .empty;
    var target = true;
    var i: usize = 0;
    while (i <= text.len) : (i += 1) {
        const c: u8 = if (i == text.len) ' ' else text[i];
        if (c == '\\' and i + 1 < text.len and (text[i + 1] == '\n' or text[i + 1] == '\r')) {
            i += 1;
            if (text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n') i += 1;
            continue;
        }
        if (c == '\\' and i + 1 < text.len and (text[i + 1] == ' ' or text[i + 1] == '#' or text[i + 1] == '\\')) {
            i += 1;
            try word.append(a, text[i]);
            continue;
        }
        if (c == '$' and i + 1 < text.len and text[i + 1] == '$') {
            i += 1;
            try word.append(a, '$');
            continue;
        }
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            if (word.items.len == 0) continue;
            const w = try word.toOwnedSlice(a);
            if (target) {
                if (std.mem.endsWith(u8, w, ":")) target = false;
            } else try words.append(a, w);
            continue;
        }
        try word.append(a, c);
    }
    return words.items;
}

fn field(h: *std.crypto.hash.Blake3, bytes: Str) void {
    h.update(std.mem.asBytes(&bytes.len));
    h.update(bytes);
}

/// The inputs of one compiled C file: the file, every header it read and
/// the entries of each directory a newly added header could appear in.
pub fn inputsDigest(a: Allocator, io: std.Io, deps: []const Str, include_dirs: []const Str) ![32]u8 {
    var h = std.crypto.hash.Blake3.init(.{});
    var dirs: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (include_dirs) |dir| try dirs.put(a, dir, {});
    for (deps) |dep| {
        field(&h, dep);
        if (cwd.readFileAlloc(io, dep, a, .limited(64 * 1024 * 1024))) |bytes| field(&h, bytes) else |err| field(&h, @errorName(err));
        try dirs.put(a, std.fs.path.dirname(dep) orelse ".", {});
    }
    for (dirs.keys()) |dir| {
        field(&h, dir);
        var handle = cwd.openDir(io, dir, .{ .iterate = true }) catch |err| {
            field(&h, @errorName(err));
            continue;
        };
        defer handle.close(io);
        var names: std.ArrayList(Str) = .empty;
        var it = handle.iterate();
        while (try it.next(io)) |entry| {
            // Builds create build/ beside sources in the project root.
            if (eql(u8, dir, ".") and eql(u8, entry.name, "build")) continue;
            try names.append(a, try a.dupe(u8, entry.name));
        }
        std.mem.sort(Str, names.items, {}, struct {
            fn less(_: void, x: Str, y: Str) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        for (names.items) |name| field(&h, name);
    }
    var key: [32]u8 = undefined;
    h.final(&key);
    return key;
}

/// Directories named by -I and -isystem arguments, in order.
pub fn searchDirs(a: Allocator, flags: []const Str) ![]const Str {
    var dirs: std.ArrayList(Str) = .empty;
    for (flags) |flag| inline for (.{ "-I", "-isystem", "-idirafter" }) |prefix| {
        if (starts(u8, flag, prefix) and flag.len > prefix.len and !(eql(u8, prefix, "-I") and starts(u8, flag, "-isystem"))) {
            try dirs.append(a, flag[prefix.len..]);
            break;
        }
    };
    return dirs.items;
}

test "split follows shell quoting without expanding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const words = try split(a, " -I/opt/x\\ y/include  '-DNAME=a b' \"-L/p q\" -l$HOME \"\\$x\" ");
    try std.testing.expectEqual(5, words.len);
    try std.testing.expectEqualStrings("-I/opt/x y/include", words[0]);
    try std.testing.expectEqualStrings("-DNAME=a b", words[1]);
    try std.testing.expectEqualStrings("-L/p q", words[2]);
    try std.testing.expectEqualStrings("-l$HOME", words[3]);
    try std.testing.expectEqualStrings("$x", words[4]);
    for ([_]Str{ "'open", "\"open", "trailing\\" }) |bad| try std.testing.expectError(error.MalformedQuoting, split(a, bad));
}

test "dependency rules keep escaped spaces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const deps = try parseDeps(arena.allocator(), "flint: native/a\\ b.c \\\n  /usr/include/stdio.h x$$y.h\n");
    try std.testing.expectEqual(3, deps.len);
    try std.testing.expectEqualStrings("native/a b.c", deps[0]);
    try std.testing.expectEqualStrings("x$y.h", deps[2]);
}

test "metadata accepts search paths, macros, libraries and threads only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    var out: std.ArrayList(Str) = .empty;
    var pthread = false;
    try metadata(a, &d, manifest_loc, "x", "--cflags", &.{ "-I", "/a b", "-isystem/c", "-DX=1", "-pthread" }, &out, &pthread);
    try std.testing.expect(pthread);
    try std.testing.expectEqualStrings("-I/a b", out.items[0]);
    try std.testing.expectEqualStrings("-isystem/c", out.items[1]);
    for ([_][]const Str{ &.{"-fplugin=x.so"}, &.{"@args"}, &.{"-m32"}, &.{ "-Xclang", "-load" }, &.{"-I"} }) |bad|
        try std.testing.expectError(error.InvalidProgram, metadata(a, &d, manifest_loc, "x", "--cflags", bad, &out, &pthread));
    try std.testing.expectError(error.InvalidProgram, metadata(a, &d, manifest_loc, "x", "--libs", &.{"-Wl,-rpath,/x"}, &out, &pthread));
    try std.testing.expect(std.mem.endsWith(u8, d.message, "unsupported flag '-Wl,-rpath,/x' from pkg-config module 'x' (--libs)"));
}
