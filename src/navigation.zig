//! File arenas own syntax and declarations. Revision views own links and types.
//! Walk the parsed trees before specialization erases patterns and closures.
const std = @import("std");
const m = @import("model.zig");
const parser = @import("parser.zig");
const project = @import("project.zig");
const foreign = @import("foreign.zig");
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
pub const Kind = enum(u8) { module = 2, constructor = 9, type = 10, function = 12, variable = 13, constant = 14 };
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
    parent: ?*Symbol = null,
};
pub const Occurrence = struct { symbol: *Symbol, location: Location, caller: ?*Symbol = null, declaration: bool = false, aliased: bool = false, shorthand_end: ?Position = null, ownership: ?enum { borrow, retain, transfer } = null, scope: ?*Symbol = null };
const Token = struct { text: Str, start: usize, range: Range, close: ?usize = null };

fn shorthandEnd(tokens: []const Token, i: usize) ?Position {
    if (i + 2 < tokens.len and eq(tokens[i + 1].text, ":") and (eq(tokens[i + 2].text, ",") or eq(tokens[i + 2].text, ")")))
        return tokens[i + 1].range.end;
    return null;
}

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
        try idx.include(s);
        return s;
    }

    fn include(idx: *Index, s: *Symbol) !void {
        try idx.symbols.append(idx.a, s);
        if (s.kind != .module) try idx.occurrences.append(idx.a, .{ .symbol = s, .location = s.location, .declaration = true });
    }

    // A qualified use requires a direct import. Resolve the cursor first,
    // then visit only files that can contain other uses of this symbol.
    pub fn search(idx: *Index, storage: A, s: *Symbol) !void {
        if (s.kind == .variable) return;
        idx.a = storage;
        defer idx.a = undefined;
        var files = idx.files.valueIterator();
        while (files.next()) |entry| {
            const file = entry.*;
            if (file.walked or file.tokens.items.len == 0) continue;
            if (!eq(file.mod.name, s.module)) {
                for (file.mod.imports) |imp| {
                    if (eq(imp.name, s.module)) break;
                } else continue;
            }
            var walk = Walk{ .idx = idx, .file = file };
            try walk.run();
        }
    }

    pub fn editable(idx: *Index, s: *Symbol) bool {
        if (s.external or s.kind == .module or eq(s.name, "_")) return false;
        if (s.kind == .variable) return true;
        for (idx.symbols.items) |other| {
            if (other != s and other.kind == s.kind and eq(other.module, s.module) and eq(other.name, s.name)) return false;
        }
        return true;
    }

    pub fn canRename(idx: *Index, a: A, s: *Symbol, name: Str) bool {
        var d = m.Diagnostic{ .allocator = a };
        var lex = parser.Lexer{ .d = &d, .rest = name, .loc = .{ .path = "", .line = 1, .column = 1 } };
        const token = lex.next() catch return false;
        if (token.kind != .name or !eq(token.text, name) or eq(name, "_")) return false;
        if (std.ascii.isUpper(name[0]) != (s.kind == .type or s.kind == .constructor)) return false;
        if (s.kind == .type) {
            for ([_]Str{ "Int", "Float", "String", "Bool", "Nil", "Result", "List", "Dict", "Trie", "Set", "Array" }) |builtin| if (eq(name, builtin)) return false;
        }
        if (s.kind == .constructor) {
            for ([_]Str{ "True", "False", "Nil", "Ok", "Error" }) |builtin| if (eq(name, builtin)) return false;
        }
        if (eq(name, s.name)) return true;
        // Reject overlapping bindings in either order. A qualified call in
        // another module cannot be captured by locals at the call site.
        for (idx.occurrences.items) |hit| {
            const other = hit.symbol;
            if (!eq(other.module, s.module)) continue;
            if (hit.declaration and eq(other.name, name)) {
                if (other.kind == s.kind and s.kind != .variable) return false;
                if ((other.kind == .function or other.kind == .constant) and s.kind != .type) return false;
                if (s.kind == .variable and other.kind == .variable) {
                    var parent = other.parent;
                    while (parent) |p| : (parent = p.parent) if (p == s) return false;
                }
            }
            if (other == s and s.kind != .type) {
                var parent = if (hit.declaration) s.parent else hit.scope;
                while (parent) |p| : (parent = p.parent) if (eq(p.name, name)) return false;
            }
        }
        return true;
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
        const file = idx.files.get(s.module) orelse return null;
        for (file.mod.imports) |imp| for (imp.members) |item| {
            if (item.is_type and eq(item.alias, base)) return (idx.files.get(imp.name) orelse return null).types.get(item.name);
        };
        return file.types.get(base);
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
    walked: bool = false,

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
            if (try file.declare(idx, t.loc, t.name, .type, null)) |s| {
                s.public = t.public;
                s.docs = t.docs;
            }
            for (t.variants) |v| {
                const s = try file.declare(idx, v.loc, v.name, .constructor, t.name) orelse continue;
                s.public = t.constructorsPublic();
                s.docs = v.docs;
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
            if (try file.declare(idx, f.loc, f.name, if (f.constant) .constant else .function, if (f.result) |r| r.name else null)) |s| {
                s.public = f.public;
                s.docs = f.docs;
            }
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
        if (kind == .function or kind == .type or kind == .constant) {
            var start = i -| 1;
            if (start > 0 and eq(tokens[start - 1].text, "opaque")) start -= 1;
            if (start > 0 and eq(tokens[start - 1].text, "pub")) start -= 1;
            extent.start = tokens[start].range.start;
            for (tokens[i..]) |token| {
                if (eq(token.text, "=")) {
                    const line = file.text[tokens[start].start..];
                    detail = line[0 .. std.mem.findScalar(u8, line, '\n') orelse line.len];
                    break;
                }
                if (!eq(token.text, "{")) continue;
                detail = std.mem.trimEnd(u8, file.text[tokens[start].start..token.start], " \r\t\n");
                if (token.close) |end| extent.end = tokens[end].range.end;
                break;
            }
        }
        const inferred = try specialize.describe(idx.a, idx.inferred, name) orelse ty;
        if (inferred) |t| {
            if (kind == .variable or kind == .constructor) detail = try fmt(idx.a, "{s}: {s}", .{ name, t });
            if (kind == .function and ty == null) detail = try fmt(idx.a, "{s} -> {s}", .{ detail, t });
        }
        const s = try idx.add(.{ .name = name, .module = file.mod.name, .kind = kind, .detail = detail, .ty = inferred, .extent = extent, .location = .{ .uri = file.uri, .range = r }, .external = file.external });
        if (kind == .variable) idx.occurrences.items[idx.occurrences.items.len - 1].shorthand_end = shorthandEnd(tokens, at_name);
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
        try w.idx.occurrences.append(w.idx.a, .{ .symbol = s, .location = .{ .uri = w.file.uri, .range = r }, .caller = if (call and s.kind == .function) w.caller else null, .scope = if (eq(s.module, w.file.mod.name)) w.locals.getLastOrNull() else null });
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
                w.idx.occurrences.items[w.idx.occurrences.items.len - 1].shorthand_end = shorthandEnd(tokens, i);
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
        if (target == w.file) for (w.file.mod.imports) |imp| {
            for (imp.members) |item| {
                if (item.is_type != (kind == .type) or !eq(item.alias, key)) continue;
                target = w.idx.files.get(imp.name) orelse return;
                key = item.name;
                break;
            }
            if (target != w.file) break;
        };
        if (kind == .type and target == w.file and !target.types.contains(key) and (eq(key, "BitArray") or eq(key, "UtfCodepoint")))
            target = w.idx.files.get("flint/bit_array") orelse return;
        const s = (if (kind == .type) target.types.get(key) else target.values.get(key)) orelse return;
        if (target != w.file and !s.public) return;
        try w.record(s, tokens[i].range, kind == .call);
        w.idx.occurrences.items[w.idx.occurrences.items.len - 1].aliased = !eq(tokens[i].text, key);
    }

    fn annotation(w: *Walk, ty: m.TypeRef) !void {
        try w.use(ty.loc, ty.name, .type);
        for (ty.args) |child| try w.annotation(child);
    }

    fn bind(w: *Walk, loc: m.Loc, name: Str, ty: ?Str) !void {
        if (eq(name, "_")) return;
        if (try w.file.declare(w.idx, loc, name, .variable, ty)) |s| {
            s.inferred = ty == null;
            s.parent = w.locals.getLastOrNull();
            try w.locals.append(w.idx.a, s);
        }
    }

    fn pattern(w: *Walk, p: m.Pattern, base: ?usize) !void {
        switch (p.data) {
            .name => |n| {
                if (std.ascii.isUpper(n[0]) or std.mem.findScalar(u8, n, '.') != null) {
                    try w.use(p.loc, n, .value);
                    return;
                }
                if (eq(n, "_")) return;
                for (w.locals.items[base orelse w.locals.items.len ..]) |existing| {
                    if (!eq(existing.name, n)) continue;
                    const i = w.file.at(p.loc) orelse return;
                    const tokens = w.file.tokens.items;
                    if (i >= tokens.len or !eq(tokens[i].text, n)) return;
                    try w.record(existing, tokens[i].range, false);
                    w.idx.occurrences.items[w.idx.occurrences.items.len - 1].shorthand_end = shorthandEnd(tokens, i);
                    return;
                }
                try w.bind(p.loc, n, null);
            },
            .constructor => |k| {
                if (k.bit_size) |size| try w.expr(size);
                try w.use(p.loc, k.name, .value);
                for (k.args) |arg| try w.pattern(arg, base);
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
                if (s.ty) |ty| try w.annotation(ty);
                try w.expr(s.value);
                if (s.binding) |n| try w.bind(s.loc, n, if (s.ty) |ty| ty.name else null);
            },
            .match => |x| {
                try w.expr(x.value);
                const outer = w.region;
                w.region = base;
                defer w.region = outer;
                var idx_arm: usize = 0;
                while (idx_arm < x.arms.len) {
                    const arm = x.arms[idx_arm];
                    try w.pattern(arm.pattern, null);
                    idx_arm += 1;
                    while (idx_arm < x.arms.len and x.arms[idx_arm].body == arm.body) : (idx_arm += 1)
                        try w.pattern(x.arms[idx_arm].pattern, base);
                    try w.expr(arm.body);
                    w.locals.shrinkRetainingCapacity(base);
                }
            },
            .int, .float, .string => {},
        }
    }

    fn run(w: *Walk) !void {
        const file = w.file;
        file.walked = true;
        for (file.mod.imports) |imp| {
            const target = w.idx.files.get(imp.name) orelse continue;
            const i = file.at(imp.loc) orelse continue;
            const last = i + 2 * std.mem.countScalar(u8, imp.name, '/');
            if (last < file.tokens.items.len) try w.record(target.module, .{ .start = file.tokens.items[i].range.start, .end = file.tokens.items[last].range.end }, false);
            for (imp.members) |item| {
                const at = file.at(item.loc) orelse continue;
                const sym = (if (item.is_type) target.types.get(item.name) else target.values.get(item.name)) orelse continue;
                if (!sym.public) continue;
                try w.record(sym, file.tokens.items[at].range, false);
            }
        }
        for (file.mod.types) |t| {
            if (t.alias) |ref| try w.annotation(ref);
            for (t.variants) |v| for (v.fields) |field| try w.annotation(field);
        }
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
    if (eq(name, "flint/io")) return @embedFile("io.fl");
    inline for (m.embedded_modules) |part| if (eq(name, "flint/" ++ part)) return @embedFile(part ++ ".fl");
    return null;
}

fn libraryRel(name: Str) Str {
    return if (std.mem.startsWith(u8, name, "flint/")) name["flint/".len..] else name;
}

fn installed(a: A, io: std.Io, dir: Str, name: Str) !Str {
    const filename = try fmt(a, "{s}.fl", .{libraryRel(name)});
    const candidates = [_][]const Str{
        &.{ dir, "src", filename },
        &.{ dir, "../lib/flint", filename },
        &.{ dir, "../lib64/flint", filename },
    };
    for (candidates) |parts| {
        const candidate = try std.fs.path.resolveAlloc(a, parts);
        if (std.Io.Dir.accessAbsolute(io, candidate, .{})) |_| return candidate else |_| {}
    }
    return std.fs.path.resolveAlloc(a, &.{ dir, "../lib/flint", filename });
}

pub fn libraryModuleForPath(a: A, io: std.Io, path: Str) !?Str {
    if (!std.mem.endsWith(u8, path, ".fl")) return null;
    const dir = std.process.executableDirPathAlloc(io, a) catch return null;
    const roots = [_][]const Str{
        &.{ dir, "src" },
        &.{ dir, "../lib/flint" },
        &.{ dir, "../lib64/flint" },
    };
    for (roots) |parts| {
        const base = try std.fs.path.resolveAlloc(a, parts);
        if (path.len <= base.len + 4 or !std.mem.startsWith(u8, path, base) or path[base.len] != '/') continue;
        const rel = path[base.len + 1 .. path.len - 3];
        if (source(rel) != null) return rel;
        const prefixed = try fmt(a, "flint/{s}", .{rel});
        if (source(prefixed) != null) return prefixed;
    }
    return null;
}

fn cType(t: c.Scalar) Str {
    return switch (t) {
        .void => "Nil",
        .boolean => "Bool",
        .i8, .i16, .i32, .i64, .u8, .u16, .u32 => "Int",
        else => @tagName(t),
    };
}

// Nothing in this record may borrow a different file, the request arena,
// or the address of a Parsed slot (slots move when paths are added).
pub const Declarations = struct {
    file: File,
    symbols: []const *Symbol,
    qualifiers: std.StringHashMapUnmanaged(void) = .empty,
    implicit_result: bool = false,

    fn create(a: A, mod: m.Module, text: Str, uri: Str, external: bool) !*Declarations {
        var idx = Index{ .a = a };
        var d = m.Diagnostic{ .allocator = a };
        const decls = try a.create(Declarations);
        decls.* = .{ .file = .{ .mod = mod, .text = text, .uri = uri, .external = external }, .symbols = &.{} };
        // Keep only the final token and offset tables. Growing both in the
        // file arena would retain every previous allocation across edits.
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        try decls.file.declarations(&idx, scratch.allocator(), &d);
        decls.file.tokens = .fromOwnedSlice(try a.dupe(Token, decls.file.tokens.items));
        decls.file.offsets = try decls.file.offsets.clone(a);
        decls.symbols = idx.symbols.items;
        for (mod.functions) |f| if (f.result == null) {
            decls.implicit_result = true;
            break;
        };
        const tokens = decls.file.tokens.items;
        for (tokens, 0..) |token, i| {
            if (i != 0 and eq(token.text, ".")) try decls.qualifiers.put(a, tokens[i - 1].text, {});
        }
        return decls;
    }

    fn local(slot: *project.Parsed, root: Str, comptime fileUri: anytype) !*Declarations {
        if (slot.navigation) |decls| return decls;
        const input = slot.source orelse return error.OutOfMemory;
        const a = slot.arena.allocator();
        var d = m.Diagnostic{ .allocator = a };
        const mod = slot.module catch try parser.parseModule(a, &d, input.path[4 .. input.path.len - 3], input.path, input.text, true);
        slot.navigation = try create(a, mod, input.text, try fileUri(a, try std.fs.path.join(a, &.{ root, input.path })), false);
        return slot.navigation.?;
    }

    fn library(embedded: *foreign.Embedded, io: std.Io, mod: m.Module, comptime fileUri: anytype) !*Declarations {
        if (embedded.navigation.get(mod.name)) |decls| return decls;
        const a = embedded.arena.allocator();
        const path = try installed(a, io, try std.process.executableDirPathAlloc(io, a), mod.name);
        const decls = try create(a, mod, source(mod.name).?, try fileUri(a, path), true);
        try embedded.navigation.put(a, mod.name, decls);
        return decls;
    }

    fn attach(decls: *Declarations, idx: *Index, include: bool) !void {
        const file = try idx.a.create(File);
        file.* = decls.file;
        try idx.files.put(idx.a, file.mod.name, file);
        if (include) {
            // A private function's inferred result may change when an import
            // changes. Override it only in this view, never in the cache.
            var copied = false;
            for (decls.symbols) |s| {
                if (s.kind == .function or s.kind == .constant) if (try specialize.describe(idx.a, idx.inferred, s.name)) |ty| {
                    if (!copied) file.values = try file.values.clone(idx.a);
                    copied = true;
                    var updated = s.*;
                    updated.ty = ty;
                    if (s.kind == .constant) updated.detail = try fmt(idx.a, "const {s}: {s}", .{ s.name, ty }) else if (s.ty == null) updated.detail = try fmt(idx.a, "{s} -> {s}", .{ s.detail, ty });
                    const replacement = try idx.add(updated);
                    if (decls.file.values.get(s.name) == s) try file.values.put(idx.a, s.name, replacement);
                    continue;
                };
                try idx.include(s);
            }
        }
        try addModule(idx, file);
    }
};

fn addModule(idx: *Index, file: *File) !void {
    const zero = span(0, 0, 0);
    const name = file.mod.name;
    file.module = try idx.add(.{ .kind = .module, .name = name, .module = name, .external = file.external, .detail = name, .docs = file.mod.docs, .extent = zero, .location = .{ .uri = file.uri, .range = zero } });
}

pub const Scope = enum {
    outline,
    symbols,
    direct,
    completion,
    actions,
    search,
    typed,
    workspace,

    pub fn covers(self: Scope, request: Scope) bool {
        if (self == request or self == .workspace or request == .outline) return true;
        if (self == .actions) return request != .workspace and request != .search;
        return switch (request) {
            .symbols, .direct => self == .typed or self == .completion,
            else => false,
        };
    }
};

pub fn build(a: A, scratch: A, session: *@import("compiler.zig").Session, manifest_text: Str, root: Str, focus: ?Str, scope: Scope, comptime fileUri: anytype) !Index {
    const io = session.io;
    var idx = Index{ .a = a };
    // `a` lives until the next edit. Keep resolution and header buffers in
    // scratch, and copy only the names an index entry retains.
    var d = m.Diagnostic{ .allocator = scratch };
    var available: std.StringHashMapUnmanaged(*project.Parsed) = .empty;
    // Searches expand beyond the active file after resolving the cursor.
    const all_decls = scope == .completion or scope == .actions or scope == .search;
    var sources: List(m.Module) = .empty;
    for (session.syntax.files) |*slot| {
        const path = (slot.source orelse return error.OutOfMemory).path;
        const name = path[4 .. path.len - 3];
        try available.put(scratch, name, slot);
        if (focus == null or eq(name, focus.?) or all_decls) try sources.append(scratch, (try Declarations.local(slot, root, fileUri)).file.mod);
    }
    if (sources.items.len == 0) return error.NoSource;
    const target = if (focus) |name| (available.get(name) orelse return error.NoSource).navigation.? else null;
    const implicit = target != null and target.?.implicit_result;
    if (scope == .outline or (scope == .symbols and !implicit)) {
        try target.?.attach(&idx, true);
        idx.a = undefined;
        return idx;
    }
    if (target != null and !all_decls) {
        // Unused imports need only module locations. Type queries also
        // need transitive imports for types exposed by public signatures.
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        try seen.put(scratch, focus.?, {});
        var i: usize = 0;
        while (i < sources.items.len) : (i += 1) {
            for (sources.items[i].imports) |imp| {
                const slot = available.get(imp.name) orelse continue;
                if (i == 0 and imp.members.len == 0 and !target.?.qualifiers.contains(imp.qualifier() orelse continue)) continue;
                if ((try seen.getOrPut(scratch, imp.name)).found_existing) continue;
                const mod = slot.module catch (try Declarations.local(slot, root, fileUri)).file.mod;
                try sources.append(scratch, mod);
            }
            if (scope == .direct) break;
        }
        for (target.?.file.mod.imports) |imp| {
            const slot = available.get(imp.name) orelse continue;
            if ((try seen.getOrPut(scratch, imp.name)).found_existing) continue;
            const input = slot.source.?;
            const file = try a.create(File);
            file.* = .{ .mod = .{ .name = imp.name, .path = input.path, .types = &.{}, .functions = &.{}, .imports = &.{} }, .uri = try fileUri(a, try std.fs.path.join(a, &.{ root, input.path })), .external = false, .text = input.text };
            try idx.files.put(a, imp.name, file);
            try addModule(&idx, file);
        }
    }
    const needs_c = scope == .workspace or all_decls or for (sources.items) |mod| {
        for (mod.imports) |imp| {
            if (std.mem.startsWith(u8, imp.name, "c/")) break;
        } else continue;
        break true;
    } else false;
    // Resolve recipes exactly as check and watch do: same provider, flags
    // and header preamble, so definitions match the declarations checked.
    const libs: []const c.Library = if (!needs_c) &.{} else if (project.parseManifest(&d, manifest_text)) |manifest| session.loadC(scratch, &d, manifest.libraries) catch &.{} else |_| &.{};
    const modules = if (foreign.resolve(scratch, &d, sources.items, libs, &session.embedded)) |bindings| bindings.modules else |_| sources.items;
    if (scope == .typed or scope == .actions or scope == .workspace or (implicit and scope != .direct and scope != .search)) {
        _ = specialize.analyze(scratch, &d, modules, &idx.inferred, focus) catch |err| if (err != error.InvalidProgram) return err;
    }
    for (modules, 0..) |resolved, i| {
        const external = i >= sources.items.len;
        const mod = if (external) resolved else sources.items[i];
        if (eq(mod.path, "<clang>")) {
            // The adapters in mod.functions are only inputs to analysis.
            const name = try a.dupe(u8, mod.name);
            const file = try a.create(File);
            file.* = .{ .mod = .{ .name = name, .path = mod.path, .imports = &.{}, .types = &.{}, .functions = &.{} }, .external = true, .uri = try fileUri(a, root), .text = "" };
            try idx.files.put(a, name, file);
            // Clang reports byte columns. Read each physical header once,
            // including declarations reached via a transitive include.
            var headers: std.StringHashMapUnmanaged([]const Str) = .empty;
            for (libs) |lib| if (eq(lib.name, name[2..])) {
                for (lib.functions) |f| {
                    const header = try headers.getOrPut(scratch, f.loc.path);
                    if (!header.found_existing) {
                        var rows: List(Str) = .empty;
                        const text = std.Io.Dir.cwd().readFileAlloc(io, f.loc.path, scratch, .limited(16 * 1024 * 1024)) catch "";
                        var lines = std.mem.splitScalar(u8, text, '\n');
                        while (lines.next()) |line| try rows.append(scratch, line);
                        header.value_ptr.* = rows.items;
                    }
                    const rows = header.value_ptr.*;
                    const line = f.loc.line -| 1;
                    const col = f.loc.column -| 1;
                    const units = if (line < rows.len and col <= rows[line].len) std.unicode.calcUtf16LeLen(rows[line][0..col]) catch col else col;
                    const range = span(line, units, f.name.len);
                    const uri = try fileUri(a, try std.fs.path.resolveAlloc(scratch, &.{ root, f.loc.path }));
                    if (file.values.count() == 0) file.uri = uri;
                    const args = try scratch.alloc(Str, f.params.len);
                    for (args, f.params) |*arg, t| arg.* = cType(t);
                    const function = try a.dupe(u8, f.name);
                    const detail = try fmt(a, "fn {s}({s}) -> {s}", .{ function, try std.mem.join(scratch, ", ", args), cType(f.result) });
                    const s = try idx.add(.{ .kind = .function, .name = function, .module = name, .external = true, .public = true, .detail = detail, .extent = range, .location = .{ .uri = uri, .range = range } });
                    try file.values.put(a, function, s);
                }
            };
            try addModule(&idx, file);
        } else {
            const decls = if (external) try Declarations.library(&session.embedded, io, mod, fileUri) else try Declarations.local(available.get(mod.name).?, root, fileUri);
            try decls.attach(&idx, focus == null or scope == .search or eq(mod.name, focus.?));
        }
    }
    if (!idx.files.contains("flint/io")) {
        const needs_io = for (modules) |mod| {
            for (mod.imports) |imp| {
                if (eq(imp.name, "flint/io")) break;
            } else continue;
            break true;
        } else false;
        if (needs_io) {
            const io_decls = session.embedded.navigation.get("flint/io") orelse blk: {
                const ea = session.embedded.arena.allocator();
                var ed = m.Diagnostic{ .allocator = ea };
                const io_mod = try parser.parse(ea, &ed, "flint/io", "<flint/io>", source("flint/io").?);
                break :blk try Declarations.library(&session.embedded, io, io_mod, fileUri);
            };
            try io_decls.attach(&idx, focus == null or scope == .search);
        }
    }
    var files = idx.files.valueIterator();
    while (files.next()) |file| {
        if (file.*.tokens.items.len == 0) continue;
        for (file.*.mod.imports) |imp| {
            const imported = idx.files.get(imp.name) orelse continue;
            try file.*.imports.put(a, imp.qualifier() orelse continue, imported);
        }
        if (focus) |name| if (!eq(file.*.mod.name, name)) continue;
        var walk = Walk{ .idx = &idx, .file = file.* };
        try walk.run();
    }
    idx.inferred = .empty;
    idx.a = undefined; // Project storage may move when another root opens.
    return idx;
}

/// Standalone navigation index for an installed standard-library source file
/// opened outside any Flint project (or not imported by an open project).
pub fn buildLibrary(a: A, io: std.Io, name: Str, comptime fileUri: anytype) !Index {
    var idx = Index{ .a = a };
    var d = m.Diagnostic{ .allocator = a };
    const exe_dir = try std.process.executableDirPathAlloc(io, a);
    var pending: List(Str) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    try pending.append(a, name);
    try seen.put(a, name, {});
    var i: usize = 0;
    while (i < pending.items.len) : (i += 1) {
        const mod_name = pending.items[i];
        const text = source(mod_name) orelse continue;
        const mod = try parser.parseModule(a, &d, mod_name, try fmt(a, "<{s}>", .{mod_name}), text, true);
        const path = try installed(a, io, exe_dir, mod_name);
        const decls = try Declarations.create(a, mod, text, try fileUri(a, path), true);
        try decls.attach(&idx, eq(mod_name, name));
        for (mod.imports) |imp| {
            if (source(imp.name) == null) continue;
            if ((try seen.getOrPut(a, imp.name)).found_existing) continue;
            try pending.append(a, imp.name);
        }
    }
    if (idx.files.get(name)) |target| {
        for (target.mod.imports) |imp| {
            const imported = idx.files.get(imp.name) orelse continue;
            try target.imports.put(a, imp.qualifier() orelse continue, imported);
        }
        var walk = Walk{ .idx = &idx, .file = target };
        try walk.run();
    }
    idx.a = undefined;
    return idx;
}

test "C definitions read headers without retaining them in the index arena" {
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    // One long line: rows cost little, so the text itself must not stay.
    const padding = 4 * 1024 * 1024;
    const tail = "\nint convert(int);\n";
    const header = try scratch.alloc(u8, 2 + padding + tail.len);
    @memcpy(header[0..2], "//");
    @memset(header[2..][0..padding], 'x');
    @memcpy(header[2 + padding ..], tail);
    try dir.dir.writeFile(t.io, .{ .sub_path = "api.h", .data = header });
    const root = try dir.dir.realPathFileAlloc(t.io, ".", scratch);
    const manifest = try fmt(scratch, "name='probe'\n[c.api]\nheaders=['{s}/api.h']\n", .{root});
    var session = @import("compiler.zig").Session.init(t.io, true);
    defer session.deinit();
    const snapshot = project.Snapshot{ .manifest = manifest, .files = &.{.{ .path = "src/main.fl", .text = "import c/api\n@native_only @no_suspend\npub fn main() -> Int { unsafe { api.convert(42) } }\n" }} };
    try snapshot.parse(scratch, t.io, &session.syntax);
    const Uri = struct {
        fn make(a: A, path: Str) !Str {
            return std.mem.concat(a, u8, &.{ "file://", path });
        }
    };
    var storage = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer storage.deinit();
    const idx = try build(storage.allocator(), scratch, &session, manifest, root, "main", .direct, Uri.make);
    const s = idx.files.get("c/api").?.values.get("convert").?;
    try t.expectEqualStrings("fn convert(Int) -> Int", s.detail);
    try t.expectEqual(1, s.location.range.start.line);
    try t.expect(storage.queryCapacity() < padding / 4);
}

test "C definitions use the section's recipe, including its definitions" {
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    try dir.dir.createDir(t.io, "include", .default_dir);
    try dir.dir.writeFile(t.io, .{ .sub_path = "include/api.h", .data = "#if MODE == 2\nint convert(int);\n#endif\n" });
    const root = try dir.dir.realPathFileAlloc(t.io, ".", scratch);
    const previous = try std.process.currentPathAlloc(t.io, scratch);
    // Recipe paths are relative to the manifest, as in the language server.
    try std.process.setCurrentPath(t.io, root);
    defer std.process.setCurrentPath(t.io, previous) catch {};
    const manifest = "name='probe'\n[c.api]\nheaders=['api.h']\ninclude_dirs=['include']\ndefines=['MODE=2']\n";
    var session = @import("compiler.zig").Session.init(t.io, true);
    defer session.deinit();
    const snapshot = project.Snapshot{ .manifest = manifest, .files = &.{.{ .path = "src/main.fl", .text = "import c/api\n@native_only @no_suspend\npub fn main() -> Int { unsafe { api.convert(42) } }\n" }} };
    try snapshot.parse(scratch, t.io, &session.syntax);
    const Uri = struct {
        fn make(a: A, path: Str) !Str {
            return std.mem.concat(a, u8, &.{ "file://", path });
        }
    };
    var storage = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer storage.deinit();
    const idx = try build(storage.allocator(), scratch, &session, manifest, root, "main", .direct, Uri.make);
    const s = idx.files.get("c/api").?.values.get("convert").?;
    try t.expectEqualStrings("fn convert(Int) -> Int", s.detail);
    try t.expect(std.mem.endsWith(u8, s.location.uri, "/include/api.h"));
}
