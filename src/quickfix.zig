//! Quick fixes are derived from the current tree, never from names in a
//! diagnostic (which can be stale by the time a client requests actions).
const std = @import("std");
const flint = @import("flint");
const nav = flint.navigation;
const cov = flint.coverage;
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

fn binding(p: anytype) bool {
    return p.data == .name and !std.ascii.isUpper(p.data.name[0]) and std.mem.findScalar(u8, p.data.name, '.') == null;
}

const QuickVariant = struct {
    name: Str,
    fields: []const QuickType,
};

const QuickType = union(enum) {
    unknown,
    boolean,
    nil,
    result: [2]*const QuickType,
    list: *const QuickType,
    tuple: []const QuickType,
    custom: []const QuickVariant,
};

const PatternInfo = struct { pat: cov.Pat, ty: QuickType };

const unknown_ty: QuickType = .unknown;

fn mergeQuickType(a: A, x: QuickType, y: QuickType) A.Error!QuickType {
    if (x == .unknown) return y;
    if (y == .unknown) return x;
    switch (x) {
        .result => |xp| if (y == .result) {
            const yp = y.result;
            const ok = try a.create(QuickType);
            ok.* = try mergeQuickType(a, xp[0].*, yp[0].*);
            const err = try a.create(QuickType);
            err.* = try mergeQuickType(a, xp[1].*, yp[1].*);
            return .{ .result = .{ ok, err } };
        },
        .list => |xe| if (y == .list) {
            const elem = try a.create(QuickType);
            elem.* = try mergeQuickType(a, xe.*, y.list.*);
            return .{ .list = elem };
        },
        .tuple => |xs| if (y == .tuple and xs.len == y.tuple.len) {
            const out = try a.alloc(QuickType, xs.len);
            for (xs, y.tuple, out) |xi, yi, *dst| dst.* = try mergeQuickType(a, xi, yi);
            return .{ .tuple = out };
        },
        .custom => |xv| if (y == .custom and xv.len == y.custom.len) {
            const out = try a.alloc(QuickVariant, xv.len);
            for (xv, y.custom, out) |va, vb, *dst| {
                const fields = try a.alloc(QuickType, va.fields.len);
                for (va.fields, vb.fields, fields) |fa, fb, *fd| fd.* = try mergeQuickType(a, fa, fb);
                dst.* = .{ .name = va.name, .fields = fields };
            }
            return .{ .custom = out };
        },
        else => {},
    }
    return x;
}

fn formatQuickList(a: A, elem: QuickType, pat: cov.Pat) A.Error!Str {
    if (pat.count == null) return "_";
    if (pat.tag == 0) return "[]";
    var elems: std.ArrayList(Str) = .empty;
    var cur = pat;
    while (cur.count != null and cur.tag == 1) {
        const head = if (cur.args.len > 0) cur.args[0] else cov.Pat{};
        try elems.append(a, try formatQuickWitness(a, elem, head));
        cur = if (cur.args.len > 1) cur.args[1] else cov.Pat{};
    }
    const joined = try std.mem.join(a, ", ", elems.items);
    if (cur.count != null and cur.tag == 0) return fmt(a, "[{s}]", .{joined});
    return fmt(a, "[{s}, .._]", .{joined});
}

fn formatQuickWitness(a: A, ty: QuickType, pat: cov.Pat) A.Error!Str {
    if (pat.count == null) return "_";
    switch (ty) {
        .boolean => return if (pat.tag == 0) "False" else "True",
        .nil => return "Nil",
        .result => |pair| {
            const arg = if (pat.args.len > 0) pat.args[0] else cov.Pat{};
            if (pat.tag == 0) return fmt(a, "Ok({s})", .{try formatQuickWitness(a, pair[0].*, arg)});
            return fmt(a, "Error({s})", .{try formatQuickWitness(a, pair[1].*, arg)});
        },
        .list => |elem| return formatQuickList(a, elem.*, pat),
        .tuple => |elems| {
            const parts = try a.alloc(Str, elems.len);
            for (elems, 0..) |et, i| {
                const ep = if (i < pat.args.len) pat.args[i] else cov.Pat{};
                parts[i] = try formatQuickWitness(a, et, ep);
            }
            return fmt(a, "#({s})", .{try std.mem.join(a, ", ", parts)});
        },
        .custom => |variants| {
            if (pat.tag >= variants.len) return "_";
            const v = variants[pat.tag];
            if (v.fields.len == 0) return v.name;
            const parts = try a.alloc(Str, v.fields.len);
            for (v.fields, 0..) |ft, i| {
                const fp = if (i < pat.args.len) pat.args[i] else cov.Pat{};
                parts[i] = try formatQuickWitness(a, ft, fp);
            }
            return fmt(a, "{s}({s})", .{ v.name, try std.mem.join(a, ", ", parts) });
        },
        .unknown => return "_",
    }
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
            for ([_]Str{ "Int", "Float", "String", "Bool", "Nil", "List", "Result", "Set", "Dict", "Trie" }) |builtin| if (eq(name, builtin)) return;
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

    fn patternShape(q: *Fixes, p: anytype) A.Error!?PatternInfo {
        switch (p.data) {
            .int => |n| return .{ .pat = .{ .count = 0, .number = n }, .ty = .unknown },
            .float => |bits| return .{ .pat = .{ .count = 0, .number = @bitCast(bits) }, .ty = .unknown },
            .string => |s| return .{ .pat = .{ .count = 0, .text = s }, .ty = .unknown },
            .name => |n| {
                if (binding(p)) return .{ .pat = .{}, .ty = .unknown };
                if (eq(n, "False")) return .{ .pat = .{ .count = 2, .tag = 0 }, .ty = .boolean };
                if (eq(n, "True")) return .{ .pat = .{ .count = 2, .tag = 1 }, .ty = .boolean };
                if (eq(n, "Nil")) return .{ .pat = .{}, .ty = .nil };
                return q.ctorShape(n, &.{});
            },
            .constructor => |k| {
                if (k.rest or k.labels.len != 0 or eq(k.name, "Bits$")) return null;
                if (eq(k.name, "Alias$") and k.args.len >= 1) return q.patternShape(k.args[0]);
                if (eq(k.name, "Prefix$") and k.args.len >= 1 and k.args[0].data == .string) {
                    return .{ .pat = .{ .count = 0, .text = k.args[0].data.string, .prefix = true }, .ty = .unknown };
                }
                return q.ctorShape(k.name, k.args);
            },
        }
    }

    fn ctorShape(q: *Fixes, name: Str, args: anytype) A.Error!?PatternInfo {
        const sub_pats = try q.a.alloc(cov.Pat, args.len);
        const sub_tys = try q.a.alloc(QuickType, args.len);
        for (args, 0..) |arg, i| {
            const inner = (try q.patternShape(arg)) orelse return null;
            sub_pats[i] = inner.pat;
            sub_tys[i] = inner.ty;
        }
        if (eq(name, "Ok") and args.len == 1) {
            const ok = try q.a.create(QuickType);
            ok.* = sub_tys[0];
            return .{ .pat = .{ .count = 2, .tag = 0, .args = sub_pats }, .ty = .{ .result = .{ ok, &unknown_ty } } };
        }
        if (eq(name, "Error") and args.len == 1) {
            const err = try q.a.create(QuickType);
            err.* = sub_tys[0];
            return .{ .pat = .{ .count = 2, .tag = 1, .args = sub_pats }, .ty = .{ .result = .{ &unknown_ty, err } } };
        }
        if (eq(name, "List$Nil") and args.len == 0) {
            return .{ .pat = .{ .count = 2, .tag = 0 }, .ty = .{ .list = &unknown_ty } };
        }
        if (eq(name, "List$Cons") and args.len == 2) {
            const elem = try q.a.create(QuickType);
            elem.* = sub_tys[0];
            var list_ty: QuickType = .{ .list = elem };
            if (sub_tys[1] == .list) list_ty = try mergeQuickType(q.a, list_ty, sub_tys[1]);
            return .{ .pat = .{ .count = 2, .tag = 1, .args = sub_pats }, .ty = list_ty };
        }
        if (std.mem.startsWith(u8, name, "Tuple$")) {
            return .{ .pat = .{ .count = 1, .tag = 0, .args = sub_pats }, .ty = .{ .tuple = sub_tys } };
        }
        const prefix = name[0..if (std.mem.findScalar(u8, name, '.')) |dot| dot + 1 else 0];
        const owner = if (prefix.len == 0) q.file else q.file.imports.get(prefix[0 .. prefix.len - 1]) orelse return null;
        const symbol = owner.values.get(name[prefix.len..]) orelse return null;
        if (symbol.kind != .constructor or (owner != q.file and !symbol.public)) return null;
        const type_name = symbol.ty orelse return null;
        for (owner.mod.types) |ty| {
            if (!eq(ty.name, type_name)) continue;
            const variants = try q.a.alloc(QuickVariant, ty.variants.len);
            var matched_tag: ?u32 = null;
            for (ty.variants, 0..) |variant, idx| {
                const vname = try std.mem.concat(q.a, u8, &.{ prefix, variant.name });
                const fields = try q.a.alloc(QuickType, variant.fields.len);
                @memset(fields, .unknown);
                if (eq(vname, name)) {
                    if (variant.fields.len != args.len) return null;
                    matched_tag = @intCast(idx);
                    @memcpy(fields, sub_tys);
                }
                variants[idx] = .{ .name = vname, .fields = fields };
            }
            const tag_idx = matched_tag orelse return null;
            return .{ .pat = .{ .count = ty.variants.len, .tag = tag_idx, .args = sub_pats }, .ty = .{ .custom = variants } };
        }
        return null;
    }

    fn missing(q: *Fixes, m: anytype, result: Str) !void {
        if (m.arms.len == 0) return;
        const ts = q.file.tokens.items;
        const i = q.token(m.arms[0].pattern.loc) orelse return;
        if (i == 0) return;
        const close = ts[i - 1].close orelse return;
        var rows: std.ArrayList(cov.Row) = .empty;
        var subject_ty: QuickType = .unknown;
        for (m.arms) |arm| {
            const parsed = (try q.patternShape(arm.pattern)) orelse return;
            subject_ty = try mergeQuickType(q.a, subject_ty, parsed.ty);
            const guarded = arm.body.data == .block and arm.body.data.block.len == 2 and eq(arm.body.data.block[0].binding orelse "", "guard$");
            if (!guarded) {
                try rows.append(q.a, try q.a.dupe(cov.Pat, &.{parsed.pat}));
            }
        }
        var found: std.ArrayList(cov.Row) = .empty;
        cov.findWitnesses(q.a, rows.items, 1, 16, &found) catch return;
        if (found.items.len == 0) return;
        var patterns: std.ArrayList(Str) = .empty;
        for (found.items) |row| {
            try patterns.append(q.a, try formatQuickWitness(q.a, subject_ty, row[0]));
        }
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
