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

pub fn collect(a: A, idx: *nav.Index, file: *nav.File, range: nav.Range, only: ?[]const Str) ![]const actions.Action {
    var out: List = .empty;
    const start = actions.offset(file.text, range.start) orelse return &.{};
    const end = actions.offset(file.text, range.end) orelse return &.{};
    if (end < start) return &.{};
    if (wants(only, "quickfix")) try @import("quickfix.zig").collect(a, idx, file, range, &out);
    if (wants(only, "refactor.rewrite")) {
        try annotation(a, idx, file, range, &out);
        if (start < end) try pipeline(a, file, range, start, end, &out);
    }
    if (start < end and wants(only, "refactor.extract")) try @import("extract.zig").collect(a, idx, file, range, &out);
    return out.items;
}

// A let binding or case pattern can have an inlay hint but cannot carry a
// source annotation. Only insert types into a function signature.
fn annotation(a: A, idx: *nav.Index, file: *nav.File, range: nav.Range, out: *List) !void {
    for (idx.symbols.items) |s| {
        if (!s.location.range.contains(range.start) or !std.mem.eql(u8, s.location.uri, file.uri)) continue;
        const ty = s.ty orelse continue;
        if (std.mem.findAny(u8, ty, "?./$") != null or std.mem.find(u8, ty, "fn(") != null) continue;
        var pos = s.location.range.end;
        const prefix: Str = switch (s.kind) {
            .function => result: {
                for (file.mod.functions) |f| {
                    if (f.name.ptr != s.name.ptr or f.result != null) continue;
                    const body = file.offsets.get(.{ f.body.loc.line, f.body.loc.column }) orelse return;
                    if (body == 0) return;
                    pos = file.tokens.items[body - 1].range.end;
                    break :result " -> ";
                }
                return;
            },
            .variable => param: {
                for (file.mod.functions) |f| for (f.params) |p| {
                    if (p.name.ptr == s.name.ptr and p.ty == null) break :param ": ";
                };
                return;
            },
            else => continue,
        };
        try actions.add(a, out, "Add inferred type annotation", "refactor.rewrite", file.uri, &.{.{ .range = .{ .start = pos, .end = pos }, .newText = try fmt(a, "{s}{s}", .{ prefix, ty }) }});
        return;
    }
}

// Split only at the selected expression's own depth. Keep all argument
// spellings intact, including nested calls, escaped strings and lambdas.
const Part = struct { name: Str, args: Str, first: Str, rest: Str };

fn call(text: Str, ts: anytype, bare: bool) ?Part {
    if (ts.len == 0 or !std.ascii.isAlphabetic(ts[0].text[0]) or is(ts[0].text, &.{ "case", "fn", "unsafe" })) return null;
    const n: usize = if (ts.len >= 3 and is(ts[1].text, &.{"."})) 3 else 1;
    const name = text[ts[0].start .. ts[n - 1].start + ts[n - 1].text.len];
    if (ts.len == n and bare) return .{ .name = name, .args = "", .first = "", .rest = "" };
    if (ts.len < n + 2 or !is(ts[n].text, &.{"("}) or !is(ts[ts.len - 1].text, &.{")"})) return null;
    var depth: usize = 0;
    var comma: ?usize = null;
    for (ts[n + 1 .. ts.len - 1]) |t| {
        if (is(t.text, &.{ "(", "[", "{" })) depth += 1;
        if (is(t.text, &.{ ")", "]", "}" })) {
            if (depth == 0) return null;
            depth -= 1;
        }
        if (depth == 0 and comma == null and is(t.text, &.{","})) comma = t.start;
    }
    if (depth != 0) return null;
    const start = ts[n].start + 1;
    const end = ts[ts.len - 1].start;
    const ws = " \t\r\n";
    return .{ .name = name, .args = std.mem.trim(u8, text[start..end], ws), .first = std.mem.trim(u8, text[start .. comma orelse end], ws), .rest = if (comma) |i| std.mem.trim(u8, text[i + 1 .. end], ws) else "" };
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
        if (is(t.text, &.{"|>"})) {
            if (begin == hi) return;
            value = if (value) |v| try nest(a, call(text, ts[begin..hi], true) orelse return, v) else text[start .. ts[hi - 1].start + ts[hi - 1].text.len];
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
    const replacement = if (value) |v| try nest(a, part, v) else blk: {
        if (part.first.len == 0) return;
        break :blk if (part.rest.len == 0) try fmt(a, "{s} |> {s}", .{ part.first, part.name }) else try fmt(a, "{s} |> {s}({s})", .{ part.first, part.name, part.rest });
    };
    const edited = try std.mem.concat(a, u8, &.{ text[0..start], replacement, text[end..] });
    _ = flint.parseSource(a, &d, file.mod.path, edited) catch return;
    try actions.add(a, out, if (value == null) "Convert to pipeline" else "Convert to nested calls", "refactor.rewrite", file.uri, &.{.{ .range = range, .newText = replacement }});
}

fn nest(a: A, part: Part, value: Str) !Str {
    return fmt(a, "{s}({s}{s}{s})", .{ part.name, value, if (part.args.len == 0) "" else ", ", part.args });
}
