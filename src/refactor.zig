const std = @import("std");
const flint = @import("flint");
const nav = flint.navigation;
const actions = @import("actions.zig");
const Str = []const u8;
const A = std.mem.Allocator;
const List = std.ArrayList(actions.Action);
const fmt = std.fmt.allocPrint;

fn is(s: Str, comptime choices: []const Str) bool {
    inline for (choices) |choice| if (std.mem.eql(u8, s, choice)) return true;
    return false;
}

fn wants(only: ?[]const Str, kind: Str) bool {
    for (only orelse return true) |prefix| {
        if (std.mem.startsWith(u8, kind, prefix) and (prefix.len == kind.len or kind[prefix.len] == '.')) return true;
    }
    return false;
}

/// A `flint lint --fix` edit from the last completed check of an open
/// document, with every rule enabled. Actions use it only while the buffer
/// still has that version.
pub const LintFix = struct {
    path: Str,
    id: flint.lint.Id,
    version: i64,
    range: nav.Range,
    edit: actions.Edit,
    // The removed import, for the action's title.
    name: Str = "",
    // The project's lint policy enables the rule, so `--fix` applies it.
    enabled: bool = false,
};

pub fn collect(a: A, idx: *nav.Index, file: *nav.File, range: nav.Range, only: ?[]const Str, fixes: []const LintFix) ![]const actions.Action {
    var out: List = .empty;
    const start = actions.offset(file.text, range.start) orelse return &.{};
    const end = actions.offset(file.text, range.end) orelse return &.{};
    if (end < start) return &.{};
    if (wants(only, "quickfix")) {
        try @import("quickfix.zig").collect(a, idx, file, range, &out);
        try lint(a, file, range, fixes, .unused_import, &out);
    }
    if (wants(only, "refactor.rewrite")) {
        try lint(a, file, range, fixes, .missing_annotation, &out);
        if (start < end) try pipeline(a, file, range, start, end, &out);
    }
    if (start < end and wants(only, "refactor.extract")) try @import("extract.zig").collect(a, idx, file, range, &out);
    if (wants(only, "source.fixAll.flint")) try fixAll(a, file, fixes, &out);
    return out.items;
}

// Every enabled fix in the file at once, as `flint lint --fix` applies
// them: in order, skipping any edit that overlaps an earlier one.
fn fixAll(a: A, file: *nav.File, fixes: []const LintFix, out: *List) !void {
    var chosen: std.ArrayList(LintFix) = .empty;
    for (fixes) |fix| if (fix.enabled) try chosen.append(a, fix);
    std.mem.sort(LintFix, chosen.items, {}, struct {
        fn less(_: void, x: LintFix, y: LintFix) bool {
            return before(x.edit.range.start, y.edit.range.start) or (!before(y.edit.range.start, x.edit.range.start) and before(x.edit.range.end, y.edit.range.end));
        }
    }.less);
    var edits: std.ArrayList(actions.Edit) = .empty;
    for (chosen.items) |fix| {
        if (edits.getLastOrNull()) |prev| if (before(fix.edit.range.start, prev.range.end)) continue;
        try edits.append(a, fix.edit);
    }
    if (edits.items.len == 0) return;
    try actions.addVersioned(a, out, "Apply safe lint fixes", "source.fixAll.flint", file.uri, chosen.items[0].version, edits.items);
}

fn before(x: nav.Position, y: nav.Position) bool {
    return x.line < y.line or (x.line == y.line and x.character < y.character);
}

// The same edits as `flint lint --fix`. Inferred annotations come from the
// checker, spelled as the module can write them; a cursor gets the first.
fn lint(a: A, file: *nav.File, range: nav.Range, fixes: []const LintFix, id: flint.lint.Id, out: *List) !void {
    for (fixes) |fix| {
        if (fix.id != id) continue;
        // A cursor touching either end counts; a selection must overlap.
        const cursor = !before(range.start, range.end);
        if (if (cursor) before(range.start, fix.range.start) or before(fix.range.end, range.start) else !before(range.start, fix.range.end) or !before(fix.range.start, range.end)) continue;
        const title = if (id == .unused_import) try fmt(a, "Remove unused import {s}", .{fix.name}) else "Add inferred type annotation";
        try actions.addVersioned(a, out, title, if (id == .unused_import) "quickfix" else "refactor.rewrite", file.uri, fix.version, &.{fix.edit});
        if (id == .missing_annotation) return;
    }
}

// Split only at the selected expression's own depth. Keep all argument
// spellings intact, including nested calls, escaped strings and lambdas.
// loose: the first argument needs parentheses as a pipe input.
// hole: the offset of a capture hole `_` in args, and whether the pipe
// input would take the first argument slot without reordering.
const Part = struct { name: Str, args: Str, first: Str, rest: Str, loose: bool = false, hole: ?struct { at: usize, first: bool } = null };

// src/parser.zig binary: these bind no tighter than |>.
const loose_ops: []const Str = &.{ "||", "&&", "==", "!=", "<", "<=", ">", ">=", "<.", "<=.", ">.", ">=.", "<>", "|>" };

fn call(text: Str, ts: anytype, bare: bool) ?Part {
    if (ts.len == 0 or !std.ascii.isAlphabetic(ts[0].text[0]) or is(ts[0].text, &.{ "case", "fn", "unsafe" })) return null;
    const n: usize = if (ts.len >= 3 and is(ts[1].text, &.{"."})) 3 else 1;
    const name = text[ts[0].start .. ts[n - 1].start + ts[n - 1].text.len];
    if (ts.len == n and bare) return .{ .name = name, .args = "", .first = "", .rest = "" };
    if (ts.len < n + 2 or !is(ts[n].text, &.{"("}) or !is(ts[ts.len - 1].text, &.{")"})) return null;
    var depth: usize = 0;
    var comma: ?usize = null;
    var loose = false;
    var hole: ?usize = null;
    var hole_first = false;
    const inner = ts[n .. ts.len - 1];
    for (inner[1..], 1..) |t, i| {
        if (is(t.text, &.{ "(", "[", "{" })) depth += 1;
        if (is(t.text, &.{ ")", "]", "}" })) {
            if (depth == 0) return null;
            depth -= 1;
        }
        if (depth != 0) continue;
        if (comma == null and is(t.text, &.{","})) comma = t.start;
        if (comma == null and is(t.text, loose_ops)) loose = true;
        // A whole argument: `_` or `label: _`.
        const prev = inner[i - 1].text;
        const whole = i + 1 == inner.len or is(inner[i + 1].text, &.{","});
        if (hole == null and whole and is(t.text, &.{"_"}) and is(prev, &.{ "(", ",", ":" })) {
            hole = t.start;
            hole_first = is(prev, &.{"("});
        }
    }
    if (depth != 0) return null;
    const start = ts[n].start + 1;
    const end = ts[ts.len - 1].start;
    const ws = " \t\r\n";
    const args = std.mem.trim(u8, text[start..end], ws);
    const base = @intFromPtr(args.ptr) - @intFromPtr(text.ptr);
    return .{
        .name = name,
        .args = args,
        .first = std.mem.trim(u8, text[start .. comma orelse end], ws),
        .rest = if (comma) |i| std.mem.trim(u8, text[i + 1 .. end], ws) else "",
        .loose = loose,
        .hole = if (hole) |at| .{ .at = at - base, .first = hole_first } else null,
    };
}

fn pipeline(a: A, file: *nav.File, range: nav.Range, start: usize, end: usize, out: *List) !void {
    const text = file.text;
    if (std.mem.find(u8, text[start..end], "//") != null) return;
    const ts = file.tokens.items;
    var lo: usize = 0;
    while (lo < ts.len and ts[lo].start < start) lo += 1;
    if (lo == 0 or lo == ts.len or ts[lo].start != start or !is(ts[lo - 1].text, &.{ "{", "(", "[", "=", "->", "," })) return;
    var hi = lo;
    var depth: usize = 0;
    var value: ?Str = null;
    // Only a single name or literal can move past a hole's earlier arguments.
    var atom = false;
    var begin = lo;
    while (hi < ts.len and ts[hi].start < end) : (hi += 1) {
        const t = ts[hi];
        if (is(t.text, &.{ "(", "[", "{" })) depth += 1;
        if (is(t.text, &.{ ")", "]", "}" })) {
            if (depth == 0) return;
            depth -= 1;
        }
        if (depth != 0) continue;
        if (is(t.text, &.{ ",", "->", "let", "use", "=" })) return;
        // `a <> b |> f` is `a <> f(b)`, so the head isn't the pipe input.
        if (is(t.text, loose_ops) and !is(t.text, &.{"|>"})) return;
        if (is(t.text, &.{"|>"})) {
            if (begin == hi) return;
            if (value) |v| {
                value = try nest(a, call(text, ts[begin..hi], true) orelse return, v, atom) orelse return;
                atom = false;
            } else {
                value = text[start .. ts[hi - 1].start + ts[hi - 1].text.len];
                const head = ts[begin].text;
                atom = hi == begin + 1 and (std.ascii.isAlphanumeric(head[0]) or head[0] == '"') and !is(head, &.{ "todo", "panic", "echo" });
            }
            begin = hi + 1;
        }
    }
    if (depth != 0 or hi == ts.len or ts[hi - 1].start + ts[hi - 1].text.len != end or !is(ts[hi].text, &.{ "}", ")", "]", ",", "let", "use" })) return;
    // A balanced selection may still span multiple statements. Parentheses
    // require a single expression, and reparsing below rules out type syntax.
    var d = flint.Diagnostic{ .allocator = a };
    const probe = try fmt(a, "import flint/task\nfn probe() {{ ({s}) }}", .{text[start..end]});
    const parsed = flint.parseSource(a, &d, "src/probe.fl", probe) catch return;
    if (parsed.functions.len != 1 or parsed.functions[0].body.data != .block) return;
    const block = parsed.functions[0].body.data.block;
    if (block.len != 1 or block[0].value.data != .call) return;
    const part = call(text, ts[begin..hi], value != null) orelse return;
    const replacement = if (value) |v| try nest(a, part, v, atom) orelse return else blk: {
        if (part.first.len == 0) return;
        const input = if (part.loose) try fmt(a, "({s})", .{part.first}) else part.first;
        break :blk if (part.rest.len == 0) try fmt(a, "{s} |> {s}", .{ input, part.name }) else try fmt(a, "{s} |> {s}({s})", .{ input, part.name, part.rest });
    };
    const edited = try std.mem.concat(a, u8, &.{ text[0..start], replacement, text[end..] });
    _ = flint.parseSource(a, &d, file.mod.path, edited) catch return;
    try actions.add(a, out, if (value == null) "Convert to pipeline" else "Convert to nested calls", "refactor.rewrite", file.uri, &.{.{ .range = range, .newText = replacement }});
}

fn nest(a: A, part: Part, value: Str, atom: bool) !?Str {
    const hole = part.hole orelse return try fmt(a, "{s}({s}{s}{s})", .{ part.name, value, if (part.args.len == 0) "" else ", ", part.args });
    // A pipe evaluates its input before the arguments that precede the hole.
    if (!hole.first and !atom) return null;
    return try fmt(a, "{s}({s}{s}{s})", .{ part.name, part.args[0..hole.at], value, part.args[hole.at + 1 ..] });
}
