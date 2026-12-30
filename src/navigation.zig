//! Per-revision source index. Identity is a declaration, never its spelling.
//! Walk the parsed trees before specialization erases patterns and closures.
const std = @import("std");
const m = @import("model.zig");
const parser = @import("parser.zig");
const project = @import("project.zig");
const c = @import("cimport.zig");
const specialize = @import("specialize.zig");
pub const assist = @import("assist.zig");
const Str = m.Str;
const A = std.mem.Allocator;
const List = std.ArrayList;
const fmt = std.fmt.allocPrint;
fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}

pub const Position = struct { line: usize, character: usize };
pub const Range = struct {
    start: Position,
    end: Position,
    pub fn contains(r: Range, p: Position) bool {
        return p.line == r.start.line and p.character >= r.start.character and p.character < r.end.character;
    }
};
pub const Location = struct { uri: Str, range: Range };
pub const Fold = struct { startLine: usize, endLine: usize };
pub const Kind = enum(u8) { module = 2, constructor = 9, type = 10, function = 12, variable = 13 };
pub const Symbol = struct {
    name: Str,
    kind: Kind,
    module: Str,
    location: Location,
    extent: Range,
    detail: Str,
    docs: Str = "",
    ty: ?Str = null,
    external: bool = false,
    inferred: bool = false,
    loan: bool = false,
    last_use: ?usize = null,
    public: bool = false,
};
pub const Occurrence = struct { symbol: *Symbol, location: Location, caller: ?*Symbol = null, declaration: bool = false, ownership: ?enum { borrow, retain, transfer } = null };
const Token = struct { text: Str, start: usize, range: Range, close: ?usize = null };

fn span(line: usize, col: usize, len: usize) Range {
    return .{ .start = .{ .line = line, .character = col }, .end = .{ .line = line, .character = col + len } };
}

pub const Index = struct {
    a: A,
    symbols: List(*Symbol) = .empty,
    occurrences: List(Occurrence) = .empty,
    files: std.StringHashMapUnmanaged(*File) = .empty,
    inferred: specialize.Inferred = .empty,

    fn add(idx: *Index, symbol: Symbol) !*Symbol {
        const s = try idx.a.create(Symbol);
        s.* = symbol;
        try idx.symbols.append(idx.a, s);
        if (s.kind != .module) try idx.occurrences.append(idx.a, .{ .symbol = s, .location = s.location, .declaration = true });
        return s;
    }

    pub fn typeDefinition(idx: *Index, s: *Symbol) ?*Symbol {
        if (s.kind == .type) return s;
        const ty = s.ty orelse return null;
        const base = ty[0 .. std.mem.findScalar(u8, ty, '(') orelse ty.len];
        if (std.mem.findScalarLast(u8, base, '.')) |dot| {
            const path = base[0..dot];
            const target = idx.files.get(path) orelse (idx.files.get(s.module) orelse return null).imports.get(path) orelse return null;
            return target.types.get(base[dot + 1 ..]);
        }
        return (idx.files.get(s.module) orelse return null).types.get(base);
    }
};

pub const File = struct {
    mod: m.Module,
    text: Str,
    uri: Str,
    external: bool,
    tokens: List(Token) = .empty,
    offsets: std.AutoHashMapUnmanaged([2]u32, usize) = .empty,
    folds: List(Fold) = .empty,
    values: std.StringHashMapUnmanaged(*Symbol) = .empty,
    types: std.StringHashMapUnmanaged(*Symbol) = .empty,
    imports: std.StringHashMapUnmanaged(*File) = .empty,
    module: *Symbol = undefined,

    fn at(file: *File, loc: m.Loc) ?usize {
        return file.offsets.get(.{ loc.line, loc.column });
    }

    fn tokenize(file: *File, a: A, retained: A, d: *m.Diagnostic) !void {
        var lex = parser.Lexer{ .d = d, .rest = file.text, .loc = .{ .path = file.mod.path, .line = 1, .column = 1 } };
        var stack: List(usize) = .empty;
        var pos = Position{ .line = 0, .character = 0 };
        var cursor: usize = 0;
        while (true) {
            const t = try lex.nextRecovering();
            if (t.kind == .eof) break;
            if (t.text.len == 0) continue;
            const offset = @intFromPtr(t.text.ptr) - @intFromPtr(file.text.ptr);
            if (pos.line != t.loc.line - 1) {
                cursor = (std.mem.findScalarLast(u8, file.text[0..offset], '\n') orelse unreachable) + 1;
                pos = .{ .line = t.loc.line - 1, .character = 0 };
            }
            pos.character += std.unicode.calcUtf16LeLen(file.text[cursor..offset]) catch 0;
            cursor = offset;
            const i = file.tokens.items.len;
            try file.offsets.put(a, .{ t.loc.line, t.loc.column }, i);
            try file.tokens.append(a, .{ .text = t.text, .start = offset, .range = span(pos.line, pos.character, t.text.len) });
            if (eq(t.text, "{")) try stack.append(a, i);
            if (eq(t.text, "}")) if (stack.pop()) |open| {
                file.tokens.items[open].close = i;
                const start = file.tokens.items[open].range.start.line;
                if (start < pos.line) try file.folds.append(retained, .{ .startLine = start, .endLine = pos.line });
            };
        }
    }

    pub fn declarations(file: *File, idx: *Index, scratch: A, d: *m.Diagnostic) !void {
        try file.tokenize(scratch, idx.a, d);
        for (file.mod.types) |t| {
            if (try file.declare(idx, t.loc, t.name, .type, null)) |s| s.public = t.public;
            for (t.variants) |v| {
                const s = try file.declare(idx, v.loc, v.name, .constructor, t.name) orelse continue;
                s.public = t.public;
                if (v.fields.len == 0) continue;
                const i = file.at(v.loc).?;
                var depth: usize = 0;
                for (file.tokens.items[i + 1 ..]) |token| {
                    if (eq(token.text, "(")) depth += 1;
                    if (!eq(token.text, ")")) continue;
                    depth -= 1;
                    if (depth == 0) {
                        s.detail = try fmt(idx.a, "{s} -> {s}", .{ file.text[file.tokens.items[i].start .. token.start + 1], t.name });
                        break;
                    }
                }
            }
        }
        for (file.mod.functions) |f| {
            if (try file.declare(idx, f.loc, f.name, .function, if (f.result) |r| r.name else null)) |s| s.public = f.public;
        }
    }

    fn declare(file: *File, idx: *Index, loc: m.Loc, name: Str, kind: Kind, ty: ?Str) !?*Symbol {
        const i = file.at(loc) orelse return null;
        const tokens = file.tokens.items;
        const at_name = i + @as(usize, @intFromBool(eq(tokens[i].text, "let")));
        if (at_name >= tokens.len or !eq(tokens[at_name].text, name)) return null;
        const r = tokens[at_name].range;
        var extent = r;
        var detail = name;
        var docs: Str = "";
        if (kind == .function or kind == .type) {
            var start = i -| 1;
            if (start > 0 and eq(tokens[start - 1].text, "pub")) start -= 1;
            extent.start = tokens[start].range.start;
            for (tokens[i..]) |token| if (eq(token.text, "{")) {
                detail = std.mem.trimEnd(u8, file.text[tokens[start].start..token.start], " \r\t\n");
                if (token.close) |end| extent.end = tokens[end].range.end;
                break;
            };
            var before = file.text[0..tokens[start].start];
            before = before[0 .. std.mem.findScalarLast(u8, before, '\n') orelse 0];
            var lines = std.mem.splitBackwardsScalar(u8, before, '\n');
            var comments: List(Str) = .empty;
            while (lines.next()) |line| {
                const trimmed = std.mem.trim(u8, line, " \t\r");
                if (std.mem.startsWith(u8, trimmed, "@")) continue;
                if (!std.mem.startsWith(u8, trimmed, "//")) break;
                try comments.append(idx.a, std.mem.trimStart(u8, trimmed, "/ "));
            }
            std.mem.reverse(Str, comments.items);
            docs = try std.mem.join(idx.a, "\n", comments.items);
        }
        const inferred = try specialize.describe(idx.a, idx.inferred, name) orelse ty;
        if (inferred) |t| {
            if (kind == .variable or kind == .constructor) detail = try fmt(idx.a, "{s}: {s}", .{ name, t });
            if (kind == .function and ty == null) detail = try fmt(idx.a, "{s} -> {s}", .{ detail, t });
        }
        const s = try idx.add(.{ .name = name, .module = file.mod.name, .kind = kind, .detail = detail, .docs = docs, .ty = inferred, .extent = extent, .location = .{ .uri = file.uri, .range = r }, .external = file.external });
        if (kind == .type) try file.types.put(idx.a, name, s) else if (kind != .variable) try file.values.put(idx.a, name, s);
        return s;
    }
};

const Walk = struct {
    idx: *Index,
    file: *File,
    caller: ?*Symbol = null,
    locals: List(*Symbol) = .empty,
    region: usize = 0,
    probe: ?[*]const u8 = null,
    visible: []const *Symbol = &.{},

    fn record(w: *Walk, s: *Symbol, r: Range, call: bool) !void {
        try w.idx.occurrences.append(w.idx.a, .{ .symbol = s, .location = .{ .uri = w.file.uri, .range = r }, .caller = if (call and s.kind == .function) w.caller else null });
    }

    fn use(w: *Walk, loc: m.Loc, name: Str, kind: enum { value, call, type, observe }) !void {
        if (w.probe) |probe| {
            if (name.ptr == probe) w.visible = try w.idx.a.dupe(*Symbol, w.locals.items);
            return;
        }
        var i = w.file.at(loc) orelse return;
        const tokens = w.file.tokens.items;
        var target = w.file;
        var key = name;
        if (std.mem.findScalar(u8, name, '.')) |dot| {
            target = w.file.imports.get(name[0..dot]) orelse return;
            try w.record(target.module, tokens[i].range, false);
            key = name[dot + 1 ..];
            i += 2;
        } else if (kind != .type) {
            var j = w.locals.items.len;
            while (j != 0) {
                j -= 1;
                const local = w.locals.items[j];
                if (!eq(local.name, name)) continue;
                try w.record(local, tokens[i].range, false);
                const ty = local.ty orelse return;
                if (!specialize.managed(w.idx.inferred, local.name)) return;
                const uses = w.idx.occurrences.items;
                if (local.last_use) |prev| uses[prev].ownership = .retain;
                local.last_use = null;
                // Never infer a transfer across mutually exclusive arms or
                // closure boundaries from the textual order of their uses.
                if (local.loan or (kind == .observe and eq(ty, "String"))) {
                    uses[uses.len - 1].ownership = .borrow;
                } else if (j >= w.region) {
                    uses[uses.len - 1].ownership = .transfer;
                    local.last_use = uses.len - 1;
                }
                return;
            }
        }
        if (i >= tokens.len or !eq(tokens[i].text, key)) return;
        const s = (if (kind == .type) target.types.get(key) else target.values.get(key)) orelse return;
        try w.record(s, tokens[i].range, kind == .call);
    }

    fn annotation(w: *Walk, ty: m.TypeRef) !void {
        try w.use(ty.loc, ty.name, .type);
        for (ty.args) |child| try w.annotation(child);
    }

    fn bind(w: *Walk, loc: m.Loc, name: Str, ty: ?Str) !void {
        if (eq(name, "_")) return;
        if (try w.file.declare(w.idx, loc, name, .variable, ty)) |s| {
            s.inferred = ty == null;
            try w.locals.append(w.idx.a, s);
        }
    }

    fn pattern(w: *Walk, p: m.Pattern) !void {
        switch (p.data) {
            .name => |n| if (std.ascii.isUpper(n[0]) or std.mem.findScalar(u8, n, '.') != null) try w.use(p.loc, n, .value) else try w.bind(p.loc, n, null),
            .constructor => |k| {
                try w.use(p.loc, k.name, .value);
                for (k.args) |arg| try w.pattern(arg);
            },
            else => {},
        }
    }

    fn function(w: *Walk, params: []const m.Param, result: ?m.TypeRef, body: *const m.Expr) A.Error!void {
        const base = w.locals.items.len;
        defer w.locals.shrinkRetainingCapacity(base);
        const outer = w.region;
        w.region = base;
        defer w.region = outer;
        for (params) |p| {
            if (p.ty) |ty| try w.annotation(ty);
            const before = w.locals.items.len;
            try w.bind(p.loc, p.name, if (p.ty) |ty| ty.name else null);
            if (w.locals.items.len > before) w.locals.items[before].loan = p.borrowed or p.noescape;
        }
        if (result) |ty| try w.annotation(ty);
        try w.expr(body);
    }

    fn expr(w: *Walk, e: *const m.Expr) A.Error!void {
        const base = w.locals.items.len;
        defer w.locals.shrinkRetainingCapacity(base);
        switch (e.data) {
            .name => |n| try w.use(e.loc, n, .value),
            .call => |k| {
                try w.use(e.loc, k.name, .call);
                for (k.args) |arg| try w.expr(arg);
            },
            .neg, .unsafe_block => |x| try w.expr(x),
            .binary => |x| {
                for ([_]*const m.Expr{ x.lhs, x.rhs }) |operand| {
                    if (operand.data == .name) try w.use(operand.loc, operand.data.name, .observe) else try w.expr(operand);
                }
            },
            .lambda => |f| try w.function(f.params, f.result, f.body),
            .block => |stmts| for (stmts) |s| {
                try w.expr(s.value);
                if (s.binding) |n| try w.bind(s.loc, n, null);
            },
            .match => |x| {
                try w.expr(x.value);
                const outer = w.region;
                w.region = base;
                defer w.region = outer;
                for (x.arms) |arm| {
                    try w.pattern(arm.pattern);
                    try w.expr(arm.body);
                    w.locals.shrinkRetainingCapacity(base);
                }
            },
            .int, .string => {},
        }
    }

    fn run(w: *Walk) !void {
        const file = w.file;
        for (file.mod.imports) |imp| {
            const target = w.idx.files.get(imp.name) orelse continue;
            try file.imports.put(w.idx.a, std.fs.path.basename(imp.name), target);
            const i = file.at(imp.loc) orelse continue;
            const last = i + 2 * std.mem.countScalar(u8, imp.name, '/');
            if (last < file.tokens.items.len) try w.record(target.module, .{ .start = file.tokens.items[i].range.start, .end = file.tokens.items[last].range.end }, false);
        }
        for (file.mod.types) |t| for (t.variants) |v| for (v.fields) |field| try w.annotation(field);
        for (file.mod.functions) |f| {
            w.caller = file.values.get(f.name);
            try w.function(f.params, f.result, f.body);
        }
    }
};

// Walk a request-local copy with a name at the cursor. The normal binding
// rules include patterns, desugared use callbacks and shadowing.
pub fn localsAt(a: A, text: Str, offset: usize) ![]const *Symbol {
    var d = m.Diagnostic{ .allocator = a };
    var idx = Index{ .a = a };
    var file = File{ .mod = try parser.parseModule(a, &d, "", "", text, true), .text = text, .uri = "", .external = false };
    try file.tokenize(a, a, &d);
    var walk = Walk{ .idx = &idx, .file = &file, .probe = text[offset..].ptr };
    for (file.mod.functions) |f| try walk.function(f.params, f.result, f.body);
    return walk.visible;
}

pub fn source(name: Str) ?Str {
    inline for (m.embedded_modules) |part| if (eq(name, "flint/" ++ part)) return @embedFile(part ++ ".fl");
    inline for (.{ "sqlite", "raylib" }) |part| if (eq(name, part)) return @embedFile(part ++ ".fl");
    return null;
}

fn installed(a: A, io: std.Io, dir: Str, name: Str) !Str {
    const filename = try fmt(a, "{s}.fl", .{std.fs.path.basename(name)});
    const archive = try std.fs.path.join(a, &.{ dir, "src", filename });
    std.Io.Dir.accessAbsolute(io, archive, .{}) catch return std.fs.path.resolveAlloc(a, &.{ dir, "../lib/flint", filename });
    return archive;
}

fn cType(t: c.Scalar) Str {
    return switch (t) {
        .void => "Nil",
        .boolean => "Bool",
        .i8, .i16, .i32, .i64, .u8, .u16, .u32 => "Int",
        else => @tagName(t),
    };
}

pub fn build(a: A, scratch: A, cache: *@import("cache.zig").Cache, snapshot: project.Snapshot, root: Str, comptime fileUri: anytype) !Index {
    const io = cache.io;
    var idx = Index{ .a = a };
    var d = m.Diagnostic{ .allocator = a };
    const sources = try a.alloc(m.Module, snapshot.files.len);
    for (snapshot.files, sources) |file, *mod| mod.* = try parser.parseModule(a, &d, file.path[4 .. file.path.len - 3], file.path, file.text, true);
    const libs: []const c.Library = if (project.parseManifest(&d, snapshot.manifest)) |manifest| c.load(a, &d, manifest.libraries, cache) catch &.{} else |_| &.{};
    const modules = if (@import("foreign.zig").resolve(a, &d, sources, libs)) |bindings| bindings.modules else |_| sources;
    _ = specialize.analyze(scratch, &d, modules, &idx.inferred) catch |err| if (err != error.InvalidProgram) return err;
    const dir = try std.process.executableDirPathAlloc(io, a);
    const zero = span(0, 0, 0);
    for (modules, 0..) |resolved, i| {
        const external = i >= sources.len;
        const mod = if (external) resolved else sources[i];
        const file = try a.create(File);
        const raw = eq(mod.path, "<clang>");
        const path = if (raw) root else if (external) try installed(a, io, dir, mod.name) else try std.fs.path.join(a, &.{ root, mod.path });
        file.* = .{ .mod = mod, .external = external, .uri = try fileUri(a, path), .text = if (external) source(mod.name) orelse "" else snapshot.files[i].text };
        try idx.files.put(a, mod.name, file);
        if (raw) {
            // Clang reports byte columns. Read each physical header once,
            // including declarations reached via a transitive include.
            var headers: std.StringHashMapUnmanaged([]const Str) = .empty;
            for (libs) |lib| if (eq(lib.name, mod.name[2..])) {
                for (lib.functions) |f| {
                    const header = try headers.getOrPut(a, f.loc.path);
                    if (!header.found_existing) {
                        var rows: List(Str) = .empty;
                        const text = std.Io.Dir.cwd().readFileAlloc(io, f.loc.path, a, .limited(16 * 1024 * 1024)) catch "";
                        var lines = std.mem.splitScalar(u8, text, '\n');
                        while (lines.next()) |line| try rows.append(a, line);
                        header.value_ptr.* = rows.items;
                    }
                    const rows = header.value_ptr.*;
                    const line = f.loc.line -| 1;
                    const col = f.loc.column -| 1;
                    const units = if (line < rows.len and col <= rows[line].len) std.unicode.calcUtf16LeLen(rows[line][0..col]) catch col else col;
                    const range = span(line, units, f.name.len);
                    const uri = try fileUri(a, try std.fs.path.resolveAlloc(a, &.{ root, f.loc.path }));
                    if (file.values.count() == 0) file.uri = uri;
                    const args = try a.alloc(Str, f.params.len);
                    for (args, f.params) |*arg, t| arg.* = cType(t);
                    const detail = try fmt(a, "fn {s}({s}) -> {s}", .{ f.name, try std.mem.join(a, ", ", args), cType(f.result) });
                    const s = try idx.add(.{ .kind = .function, .name = f.name, .module = mod.name, .external = true, .public = true, .detail = detail, .extent = range, .location = .{ .uri = uri, .range = range } });
                    try file.values.put(a, f.name, s);
                }
            };
        } else {
            try file.declarations(&idx, scratch, &d);
        }
        file.module = try idx.add(.{ .kind = .module, .name = mod.name, .module = mod.name, .external = external, .detail = mod.name, .extent = zero, .location = .{ .uri = file.uri, .range = zero } });
    }
    var files = idx.files.valueIterator();
    while (files.next()) |file| {
        if (file.*.tokens.items.len == 0) continue;
        var walk = Walk{ .idx = &idx, .file = file.* };
        try walk.run();
        file.*.tokens = .empty;
        file.*.offsets = .empty;
    }
    idx.inferred = .empty;
    idx.a = undefined; // Project storage may move when another root opens.
    return idx;
}
