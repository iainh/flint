//! Quick fixes are derived from the current tree, never from names in a
//! diagnostic (which can be stale by the time a client requests actions).
const std = @import("std");
const nav = @import("flint").navigation;
const actions = @import("actions.zig");
const Str = []const u8;
const A = std.mem.Allocator;
const fmt = std.fmt.allocPrint;
const basename = std.fs.path.basename;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn before(a: nav.Position, b: nav.Position) bool {
    return a.line < b.line or (a.line == b.line and a.character < b.character);
}

fn point(pos: nav.Position) nav.Range {
    return .{ .start = pos, .end = pos };
}

fn placeholder(name: Str) Str {
    if (eq(name, "Float")) return "0.0";
    if (eq(name, "String")) return "\"\"";
    if (eq(name, "Bool")) return "False";
    if (eq(name, "Nil")) return "Nil";
    if (eq(name, "List")) return "[]";
    return "0";
}

fn tag(p: anytype) Str {
    return switch (p.data) {
        .name => |name| name,
        .constructor => |ctor| ctor.name,
        else => "",
    };
}

fn binding(p: anytype) bool {
    return p.data == .name and !std.ascii.isUpper(p.data.name[0]) and std.mem.findScalar(u8, p.data.name, '.') == null;
}

const Fixes = struct {
    a: A,
    idx: *nav.Index,
    file: *nav.File,
    selection: nav.Range,
    out: *std.ArrayList(actions.Action),
    offered: std.StringHashMapUnmanaged(void) = .empty,

    fn selected(q: *Fixes, range: nav.Range) bool {
        return !before(q.selection.end, range.start) and before(q.selection.start, range.end);
    }

    fn token(q: *Fixes, loc: anytype) ?usize {
        return q.file.offsets.get(.{ loc.line, loc.column });
    }

    fn add(q: *Fixes, title: Str, range: nav.Range, text: Str) !void {
        if ((try q.offered.getOrPut(q.a, title)).found_existing) return;
        try actions.add(q.a, q.out, title, "quickfix", q.file.uri, &.{.{ .range = range, .newText = text }});
    }

    fn importModule(q: *Fixes, path: Str) !void {
        try q.add(try fmt(q.a, "Import {s}", .{path}), point(.{ .line = 0, .character = 0 }), try fmt(q.a, "import {s}\n", .{path}));
    }

    fn imports(q: *Fixes) !void {
        const ts = q.file.tokens.items;
        var used: std.StringHashMapUnmanaged(void) = .empty;
        outer: for (ts, 0..) |t, i| {
            if (i + 2 >= ts.len or !eq(ts[i + 1].text, ".")) continue;
            try used.put(q.a, t.text, {});
            const member = ts[i + 2];
            if (!q.selected(.{ .start = t.range.start, .end = member.range.end })) continue;
            for (q.file.mod.imports) |imp| if (eq(imp.qualifier() orelse continue, t.text)) continue :outer;
            var files = q.idx.files.valueIterator();
            while (files.next()) |f| {
                if (f.* == q.file or !eq(basename(f.*.mod.name), t.text)) continue;
                const s = f.*.values.get(member.text) orelse f.*.types.get(member.text) orelse continue;
                if (s.public) try q.importModule(f.*.mod.name);
            }
            // Unimported library modules aren't usually in the index. Use
            // completion's embedded declarations and intrinsic signatures.
            const path = try fmt(q.a, "flint/{s}", .{t.text});
            if (nav.source(path) == null and !eq(t.text, "io") and !eq(t.text, "int")) continue;
            const cursor = try nav.assist.Cursor.init(q.a, q.file, member.range.end) orelse continue;
            for (try cursor.complete(q.idx)) |item| {
                if (eq(item.label, member.text) and item.additionalTextEdits.len != 0 and std.mem.startsWith(u8, item.additionalTextEdits[0].newText, "import flint/")) try q.importModule(path);
            }
        }
        for (q.file.mod.imports) |imp| {
            if (imp.alias != null or imp.members.len != 0 or used.contains(basename(imp.name))) continue;
            const i = q.token(imp.loc) orelse continue;
            if (i == 0) continue;
            const last = i + 2 * std.mem.count(u8, imp.name, "/");
            if (last >= ts.len) continue;
            var r = nav.Range{ .start = ts[i - 1].range.start, .end = ts[last].range.end };
            if (r.start.line != r.end.line or !q.selected(r)) continue;
            // Only consume a newline if it belongs to this import alone.
            const start = ts[i - 1].start;
            const end = ts[last].start + ts[last].text.len;
            const tail = q.file.text[end..];
            if (r.start.character == 0 and std.mem.startsWith(u8, std.mem.trimStart(u8, tail, " \t\r"), "\n")) {
                r.end = .{ .line = r.end.line + 1, .character = 0 };
            } else if (std.mem.find(u8, q.file.text[start..end], "//") != null) continue;
            try q.add(try fmt(q.a, "Remove unused import {s}", .{imp.name}), r, "");
        }
    }

    fn stub(q: *Fixes, loc: anytype, name: Str, count: usize, is_type: bool, result: Str) !void {
        if (name.len == 0 or std.mem.findScalar(u8, name, '.') != null) return;
        for (q.file.mod.imports) |imp| for (imp.members) |item| {
            if (item.is_type == is_type and eq(item.alias, name)) return;
        };
        const t = q.file.tokens.items[q.token(loc) orelse return];
        if (!q.selected(t.range) or !eq(t.text, name)) return;
        if (is_type) {
            if (!std.ascii.isUpper(name[0]) or q.file.types.contains(name) or q.file.values.contains(name)) return;
            for ([_]Str{ "Int", "Float", "String", "Bool", "Nil", "List", "Result", "Set", "Key", "Dict", "Trie" }) |builtin| if (eq(name, builtin)) return;
        } else {
            if (!std.ascii.isLower(name[0]) or q.file.values.contains(name)) return;
            for (q.idx.occurrences.items) |occ| if (eq(occ.location.uri, q.file.uri) and occ.location.range.contains(t.range.start)) return;
        }
        var args: std.ArrayList(Str) = .empty;
        for (0..count) |i| try args.append(q.a, try fmt(q.a, "{s}{d}", .{ if (is_type) "t" else "arg", i + 1 }));
        const params = try std.mem.join(q.a, ", ", args.items);
        const text = if (is_type)
            try fmt(q.a, "\ntype {s}{s}{s}{s} {{ {s} }}\n", .{ name, if (count == 0) "" else "(", params, if (count == 0) "" else ")", name })
        else
            try fmt(q.a, "\nfn {s}({s}) {{\n  // TODO: implement {s}\n  {s}\n}}\n", .{ name, params, name, placeholder(result) });
        const eof = actions.position(q.file.text, q.file.text.len);
        try q.add(try fmt(q.a, "Create {s} {s}", .{ if (is_type) "type" else "function", name }), point(eof), text);
    }

    fn ref(q: *Fixes, ty: anytype) A.Error!void {
        try q.stub(ty.loc, ty.name, ty.args.len, true, "");
        for (ty.args) |arg| try q.ref(arg);
    }

    fn missing(q: *Fixes, m: anytype, result: Str) !void {
        if (m.arms.len == 0) return;
        const ts = q.file.tokens.items;
        const i = q.token(m.arms[0].pattern.loc) orelse return;
        if (i == 0) return;
        const close = ts[i - 1].close orelse return;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (m.arms) |arm| {
            if (binding(arm.pattern)) return;
            if (arm.pattern.data == .constructor) {
                for (arm.pattern.data.constructor.args) |arg| if (!binding(arg)) return;
            }
            try seen.put(q.a, tag(arm.pattern), {});
        }
        const first = tag(m.arms[0].pattern);
        var patterns: std.ArrayList(Str) = .empty;
        if (eq(first, "True") or eq(first, "False")) {
            if (!seen.contains("True")) try patterns.append(q.a, "True");
            if (!seen.contains("False")) try patterns.append(q.a, "False");
        } else if (eq(first, "Ok") or eq(first, "Error")) {
            if (!seen.contains("Ok")) try patterns.append(q.a, "Ok(_)");
            if (!seen.contains("Error")) try patterns.append(q.a, "Error(_)");
        } else if (eq(first, "List$Cons") or eq(first, "List$Nil")) {
            if (!seen.contains("List$Nil")) try patterns.append(q.a, "[]");
            if (!seen.contains("List$Cons")) try patterns.append(q.a, "[_, .._]");
        } else if (first.len == 0) {
            try patterns.append(q.a, "_");
        } else {
            const prefix = first[0..if (std.mem.findScalar(u8, first, '.')) |dot| dot + 1 else 0];
            const owner = if (prefix.len == 0) q.file else q.file.imports.get(prefix[0 .. prefix.len - 1]) orelse return;
            const symbol = owner.values.get(first[prefix.len..]) orelse return;
            if (symbol.kind != .constructor or (owner != q.file and !symbol.public)) return;
            for (owner.mod.types) |ty| {
                if (!eq(ty.name, symbol.ty orelse return)) continue;
                for (ty.variants) |variant| {
                    const name = try std.mem.concat(q.a, u8, &.{ prefix, variant.name });
                    if (seen.contains(name)) continue;
                    const fields = try q.a.alloc(Str, variant.fields.len);
                    @memset(fields, "_");
                    try patterns.append(q.a, if (fields.len == 0) name else try fmt(q.a, "{s}({s})", .{ name, try std.mem.join(q.a, ", ", fields) }));
                }
            }
        }
        if (patterns.items.len == 0) return;
        const value = switch (m.arms[0].body.data) {
            .string => "\"\"",
            .int => "0",
            .float => "0.0",
            .name => |n| if (eq(n, "True") or eq(n, "False")) "False" else if (eq(n, "Nil")) "Nil" else placeholder(result),
            else => placeholder(result),
        };
        var text: std.ArrayList(u8) = .empty;
        for (patterns.items) |p| try text.print(q.a, " {s} -> {s} ", .{ p, value });
        try q.add("Add missing case arms", point(ts[close].range.start), text.items);
    }

    fn function(q: *Fixes, f: anytype) A.Error!void {
        for (f.params) |p| if (p.ty) |ty| try q.ref(ty);
        if (f.result) |ty| try q.ref(ty);
        try q.visit(f.body, if (f.result) |ty| ty.name else "");
    }

    fn visit(q: *Fixes, e: anytype, result: Str) A.Error!void {
        switch (e.data) {
            .call => |c| {
                try q.stub(e.loc, c.name, c.args.len, false, result);
                for (c.args) |arg| try q.visit(arg, "");
            },
            .match => |m| {
                if (q.token(e.loc)) |i| {
                    const t = q.file.tokens.items[i];
                    if (eq(t.text, "case") and q.selected(t.range)) try q.missing(m, result);
                }
                try q.visit(m.value, "");
                for (m.arms) |arm| try q.visit(arm.body, result);
            },
            .block => |stmts| for (stmts, 0..) |s, i| try q.visit(s.value, if (i + 1 == stmts.len) result else ""),
            .lambda => |f| try q.function(f),
            .neg, .unsafe_block => |x| try q.visit(x, result),
            .binary => |b| {
                try q.visit(b.lhs, "");
                try q.visit(b.rhs, "");
            },
            else => {},
        }
    }
};

pub fn collect(a: A, idx: *nav.Index, file: *nav.File, range: nav.Range, out: *std.ArrayList(actions.Action)) !void {
    if (file.external) return;
    var q = Fixes{ .a = a, .idx = idx, .file = file, .selection = range, .out = out };
    try q.imports();
    for (file.mod.types) |ty| for (ty.variants) |v| for (v.fields) |field| try q.ref(field);
    for (file.mod.functions) |f| try q.function(f);
}
