//! Format the gaps between tokens. Parsing first keeps recovery syntax out of
//! files, and copying original spellings preserves comments and raw strings.
const std = @import("std");
const parser = @import("parser.zig");
const model = @import("model.zig");
const Str = []const u8;
const Writer = std.Io.Writer;

fn is(text: Str, comptime choices: []const Str) bool {
    inline for (choices) |choice| if (std.mem.eql(u8, text, choice)) return true;
    return false;
}

fn closes(text: Str) bool {
    return is(text, &.{ ")", "]", "}", ">>" });
}

fn space(prev: parser.Token, text: Str, depth: usize, negative: bool) bool {
    if (negative or is(prev.text, &.{ "(", "[", "<<", ".", "..", "@", "#", "!" })) return false;
    if (is(text, &.{ ")", "]", ">>", ".", ",", ":" })) return false;
    if (is(text, &.{"("}) and (prev.kind == .name or is(prev.text, &.{ "fn", ")" }))) return false;
    if (is(text, &.{"}"}) and is(prev.text, &.{"{"})) return false;
    // At top level a slash can only separate import path components.
    return depth != 0 or !(is(prev.text, &.{"/"}) or is(text, &.{"/"}));
}

fn infix(text: Str) bool {
    return is(text, &.{ "|>", "||", "&&", "<>", "==", "!=", "<", ">", "<=", ">=", "<.", ">.", "<=.", ">=.", "+", "-", "*", "/", "%", "+.", "-.", "*.", "/." });
}

// The first line break after a multiline statement, or before the comments
// that follow it, becomes a blank line.
fn prefix(w: *Writer, lines: usize, depth: usize, separate: bool, blank: *bool) !void {
    if (w.end == 0) return;
    if (lines == 0) {
        if (separate) try w.writeByte(' ');
        return;
    }
    try w.splatByteAll('\n', if (blank.*) 2 else @min(2, lines));
    try w.splatByteAll(' ', depth * 2);
    blank.* = false;
}

fn gap(w: *Writer, bytes: Str, depth: usize, blank: *bool) !usize {
    var lines: usize = 0;
    var rest = bytes;
    while (rest.len > 0) {
        if (rest[0] == '/') {
            const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
            try prefix(w, lines, depth, true, blank);
            try w.writeAll(std.mem.trimEnd(u8, rest[0..end], "\r"));
            lines = 0;
            rest = rest[end..];
        } else {
            if (rest[0] == '\n') lines += 1;
            rest = rest[1..];
        }
    }
    return lines;
}

pub fn format(a: std.mem.Allocator, d: *model.Diagnostic, path: Str, text: Str) !Str {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    _ = try @import("project.zig").parseSource(scratch.allocator(), d, path, text);
    var out = std.Io.Writer.Allocating.init(a);
    const w = &out.writer;
    var lex = parser.Lexer{ .rest = text, .loc = .{ .path = path, .line = 1, .column = 1 }, .d = d };
    var prev = parser.Token{ .kind = .eof, .text = "", .after_newline = false, .loc = lex.loc };
    // Several delimiters on one line, as in map(xs, fn(x) {, start a
    // single indentation level. Each still needs its own matching close.
    // A block holds statements: a function body or a block expression, not
    // a case, type, import list or task group. `start` is the line of the
    // current statement's first token. `body` counts the `case` and `type`
    // keywords waiting for their `{`, as in `case case x { .. } {`.
    const Level = struct { line: u32, depth: usize, bits: bool = false, options: bool = false, block: bool = false, body: usize = 0, start: ?u32 = null };
    var stack: std.ArrayList(Level) = .empty;
    var top_body: usize = 0;
    var negative = false;
    var prev2: Str = "";
    while (true) {
        const before = lex.rest;
        const tok = try lex.next();
        const level = stack.getLastOrNull() orelse Level{ .line = 0, .depth = 0 };
        const depth = level.depth;
        const closing = closes(tok.text);
        // A line break ends a statement unless an operator joins the lines.
        // Only a line-leading `-` before a digit starts a new expression.
        const sign = is(tok.text, &.{"-"}) and lex.rest.len > 0 and std.ascii.isDigit(lex.rest[0]);
        const joined = is(prev.text, &.{ "->", "=", "<-" }) or infix(prev.text) or (infix(tok.text) and !sign);
        var blank = false;
        if (level.block and tok.after_newline and !joined and tok.kind != .eof) {
            const top = &stack.items[stack.items.len - 1];
            if (!closing) if (top.start) |start| {
                blank = prev.loc.line + std.mem.count(u8, prev.text, "\n") > start;
            };
            top.start = null;
        }
        const lines = try gap(w, before[0 .. before.len - lex.rest.len - tok.text.len], depth, &blank);
        if (tok.kind == .eof) break;
        if (closing) _ = stack.pop();
        const owner: ?*Level = if (stack.items.len > 0) &stack.items[stack.items.len - 1] else null;
        if (owner) |o| if (o.block and o.start == null) {
            o.start = tok.loc.line;
        };
        const pending = if (owner) |o| &o.body else &top_body;
        // A body brace follows a complete subject. In `case unsafe { f() } {`
        // or `case a && { b } {` the first brace opens a block expression.
        const ends = (prev.kind != .symbol and prev.kind != .eof) or closes(prev.text);
        const subject = !ends or is(prev.text, &.{ "case", "unsafe" });
        const body = !subject and (pending.* > 0 or is(prev.text, &.{"."}) or (is(prev2, &.{"."}) and is(prev.text, &.{ "all", "try_all" })));
        if (is(tok.text, &.{ "case", "type" })) pending.* += 1;
        if (is(tok.text, &.{ "fn", "=" })) pending.* = 0;
        if (is(tok.text, &.{"{"}) and body and pending.* > 0) pending.* -= 1;
        const continuation = is(tok.text, &.{"|>"}) or is(prev.text, &.{ "->", "=", "<-" });
        const indent = depth - @intFromBool(closing) + @intFromBool(continuation);
        const tight = level.options and (is(prev.text, &.{ ":", "-" }) or is(tok.text, &.{"-"}));
        try prefix(w, lines, indent, !tight and space(prev, tok.text, depth, negative), &blank);
        try w.writeAll(tok.text);
        negative = false;
        if (is(tok.text, &.{"-"})) {
            // Across a newline, `-1` starts a new expression but `- 1`
            // continues subtraction. Preserve that boundary exactly.
            if (tok.after_newline) {
                negative = lex.rest.len > 0 and std.ascii.isDigit(lex.rest[0]);
            } else if (prev.kind == .symbol and !closes(prev.text)) {
                negative = true;
            } else {
                var peek = lex;
                negative = (try peek.next()).kind == .number and is((try peek.next()).text, &.{"->"});
            }
        }
        if (level.bits and is(tok.text, &.{ ":", "," })) stack.items[stack.items.len - 1].options = is(tok.text, &.{":"});
        if (is(tok.text, &.{ "(", "[", "{", "<<" })) try stack.append(scratch.allocator(), .{
            .line = tok.loc.line,
            .depth = depth + @intFromBool(tok.loc.line != level.line),
            .bits = is(tok.text, &.{"<<"}),
            .block = is(tok.text, &.{"{"}) and !body,
        });
        prev2 = prev.text;
        prev = tok;
    }
    if (w.end != 0) try w.writeByte('\n');
    return out.written();
}
