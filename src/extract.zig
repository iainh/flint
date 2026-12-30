//! Keep evaluation at the selected site, including inside arms and arguments.
const std = @import("std");
const nav = @import("flint").navigation;
const actions = @import("actions.zig");
const Str = []const u8;
const fmt = std.fmt.allocPrint;

fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}

// Each literal, qualified name and operator contributes one syntax node.
// Require the entire subtree, not just a substring that parses in isolation
// (for example, `a + b` in `a + b * c`). Parentheses have no AST node.
const Window = struct {
    file: *nav.File,
    start: usize,
    end: usize,
    count: usize,
    found: bool = false,

    fn visit(w: *Window, e: anytype) ?usize {
        if (w.found) return null;
        const i = w.file.offsets.get(.{ e.loc.line, e.loc.column }) orelse return null;
        var inside = i >= w.start and i < w.end;
        var n: usize = 1;
        switch (e.data) {
            // minInt is one node for two tokens, unlike ordinary negation.
            .int => |value| if (value == std.math.minInt(i64)) return null,
            .float, .string, .name => {},
            .neg => |child| n += w.visit(child) orelse return null,
            .binary => |b| {
                const left = w.visit(b.lhs);
                const right = w.visit(b.rhs);
                n += (left orelse return null) + (right orelse return null);
            },
            .call => |c| for (c.args) |arg| {
                if (w.visit(arg)) |size| n += size else inside = false;
            },
            // Never move a binding site or cross an unsafe/loan boundary.
            .block => |stmts| {
                for (stmts) |stmt| _ = w.visit(stmt.value);
                return null;
            },
            .match => |m| {
                _ = w.visit(m.value);
                for (m.arms) |arm| _ = w.visit(arm.body);
                return null;
            },
            .lambda => |l| {
                for (l.params) |p| if (p.borrowed or p.noescape) return null;
                _ = w.visit(l.body);
                return null;
            },
            .unsafe_block => return null,
        }
        if (!inside) return null;
        if (n == w.count) w.found = true;
        return n;
    }
};

fn selectable(file: *nav.File, start: usize, end: usize) bool {
    const tokens = file.tokens.items;
    var i: usize = 0;
    while (i < tokens.len and tokens[i].start < start) i += 1;
    if (i == 0 or i >= tokens.len or tokens[i].start != start) return false;
    const prev = tokens[i - 1].text;
    if (eq(prev, ".") or eq(prev, "|>")) return false;
    if (tokens[i - 1].start + prev.len == start) {
        // A tight -1 can start a new statement. A helper name must also
        // stay separate from a previous identifier or integer.
        if (eq(prev, "-") and std.ascii.isDigit(tokens[i].text[0])) return false;
        if (std.ascii.isAlphanumeric(prev[0]) or prev[0] == '_') return false;
    }
    if (eq(tokens[i].text, "(") and (std.ascii.isAlphabetic(prev[0]) or prev[0] == '_') and !eq(prev, "case")) return false;
    var w = Window{ .file = file, .start = i, .end = i, .count = 0 };
    var depth: usize = 0;
    while (i < tokens.len and tokens[i].start < end) : (i += 1) {
        const word = tokens[i].text;
        if (eq(word, "(")) {
            depth += 1;
        } else if (eq(word, ")")) {
            if (depth == 0) return false;
            depth -= 1;
        } else if (eq(word, ",")) {
            if (depth == 0) return false;
        } else if (eq(word, ".") or eq(tokens[i - 1].text, ".")) {
            if (i == w.start) return false;
        } else {
            if (eq(word, "|>") or eq(word, "[") or eq(word, "]") or eq(word, "{") or eq(word, "}")) return false;
            w.count += 1;
        }
    }
    const last = tokens[i - 1];
    if (depth != 0 or last.start + last.text.len != end or eq(last.text, ".")) return false;
    if (i < tokens.len) {
        const next = tokens[i].text;
        if (eq(next, ".") or eq(next, "(")) return false;
        // The parser synthesizes task indices at the task.all token.
        if (eq(next, "{") and (eq(last.text, "all") or eq(last.text, "try_all"))) return false;
    }
    w.end = i;
    outer: for (file.mod.functions) |f| {
        if (f.constant) continue;
        for (f.params) |p| if (p.borrowed or p.noescape) continue :outer;
        _ = w.visit(f.body);
        if (w.found) return true;
    }
    return false;
}

fn before(x: nav.Position, y: nav.Position) bool {
    return if (x.line == y.line) x.character < y.character else x.line < y.line;
}

pub fn collect(a: std.mem.Allocator, idx: *nav.Index, file: *nav.File, range: nav.Range, out: *std.ArrayList(actions.Action)) !void {
    if (file.external or !before(range.start, range.end)) return;
    const text = file.text;
    const start = actions.offset(text, range.start) orelse return;
    const end = actions.offset(text, range.end) orelse return;
    if (!selectable(file, start, end)) return;
    var name: Str = "extracted";
    var suffix: usize = 2;
    while (std.mem.find(u8, text, name) != null) : (suffix += 1) name = try fmt(a, "extracted{d}", .{suffix});
    const body = text[start..end];
    const block = try fmt(a, "{{ let {s} = {s} {s} }}", .{ name, body, name });
    try actions.add(a, out, "Extract binding", "refactor.extract", file.uri, &.{.{ .range = range, .newText = block }});

    // With no declarations in the subtree, every local use is a free
    // variable. Pass values, never the expressions that produced them.
    var params: std.ArrayList(Str) = .empty;
    uses: for (idx.occurrences.items) |hit| {
        if (hit.symbol.kind != .variable or !eq(hit.location.uri, file.uri)) continue;
        if (before(hit.location.range.start, range.start) or before(range.end, hit.location.range.end)) continue;
        if (hit.declaration or hit.symbol.loan) return;
        for (params.items) |param| if (eq(param, hit.symbol.name)) continue :uses;
        try params.append(a, hit.symbol.name);
    }
    const call = try fmt(a, "{s}({s})", .{ name, try std.mem.join(a, ", ", params.items) });
    const nl: Str = if (std.mem.find(u8, text, "\r\n") != null) "\r\n" else "\n";
    const extra = if (std.mem.endsWith(u8, text, "\n")) "" else nl;
    const helper = try fmt(a, "{s}{s}fn {s} {{ {s} }}{s}", .{ extra, nl, call, body, nl });
    const eof = actions.position(text, text.len);
    try actions.add(a, out, "Extract function", "refactor.extract", file.uri, &.{
        .{ .range = range, .newText = call },
        .{ .range = .{ .start = eof, .end = eof }, .newText = helper },
    });
}
