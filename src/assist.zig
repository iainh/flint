//! Request-local context for completion and signature help. Only lex up
//! to the cursor: a missing closing delimiter is normal while typing.
const std = @import("std");
const nav = @import("navigation.zig");
const m = @import("model.zig");
const parser = @import("parser.zig");
const A = std.mem.Allocator;
const Str = m.Str;
const List = std.ArrayList;
const fmt = std.fmt.allocPrint;
const basename = std.fs.path.basename;
const starts = std.mem.startsWith;

fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}

const Edit = struct { range: nav.Range, newText: Str };
const Item = struct {
    label: Str,
    kind: u8,
    detail: Str,
    insertText: Str,
    textEdit: Edit,
    additionalTextEdits: []const Edit = &.{},
};
const Parameter = struct { label: Str };
const Signature = struct { label: Str, parameters: []const Parameter };
const Help = struct { signatures: [1]Signature, activeSignature: usize = 0, activeParameter: usize };
const Frame = struct { close: u8, name: Str, qualifier: Str, argument: usize, label: Str = "" };

// These are compiler intrinsics without a source module (specialize.builtin).
const Builtin = struct { path: Str, name: Str, detail: Str };
const builtins = [_]Builtin{
    .{ .path = "flint/io", .name = "print", .detail = "fn print(value: String) -> Nil" },
    .{ .path = "flint/io", .name = "println", .detail = "fn println(value: String) -> Nil" },
    .{ .path = "flint/io", .name = "print_error", .detail = "fn print_error(value: String) -> Nil" },
    .{ .path = "flint/io", .name = "println_error", .detail = "fn println_error(value: String) -> Nil" },
    .{ .path = "flint/io", .name = "println_int", .detail = "fn println_int(value: Int) -> Nil" },
    .{ .path = "flint/io", .name = "read_line", .detail = "fn read_line() -> Result(String, String)" },
    .{ .path = "", .name = "Ok", .detail = "Ok(a) -> Result(a, e)" },
    .{ .path = "", .name = "Error", .detail = "Error(e) -> Result(a, e)" },
    .{ .path = "", .name = "True", .detail = "True: Bool" },
    .{ .path = "", .name = "False", .detail = "False: Bool" },
    .{ .path = "", .name = "Nil", .detail = "Nil" },
};

pub const Cursor = struct {
    a: A,
    file: *nav.File,
    before: Str,
    prefix: Str,
    qualifier: Str,
    importing: bool,
    range: nav.Range,
    frames: []Frame,

    pub fn init(a: A, file: *nav.File, pos: nav.Position) !?Cursor {
        var lines = std.mem.splitScalar(u8, file.text, '\n');
        for (0..pos.line) |_| _ = lines.next() orelse return null;
        const line = lines.next() orelse return null;
        var end: usize = 0;
        var units: usize = 0;
        while (units < pos.character and end < line.len) {
            const width = std.unicode.utf8ByteSequenceLength(line[end]) catch return null;
            units += if (width == 4) @as(usize, 2) else 1;
            end += width;
        }
        if (units != pos.character or end > line.len) return null;
        const before = file.text[0 .. @intFromPtr(line.ptr) - @intFromPtr(file.text.ptr) + end];
        var d = m.Diagnostic{ .allocator = a };
        var lex = parser.Lexer{ .rest = before, .loc = .{ .path = file.mod.path, .line = 1, .column = 1 }, .d = &d };
        var frames: List(Frame) = .empty;
        var prev: [4]Str = @splat("");
        var name = false;
        while (true) {
            const rest = lex.rest;
            const t = try lex.nextRecovering();
            if (t.kind == .eof) {
                const tail = rest[if (std.mem.findScalarLast(u8, rest, '\n')) |i| i + 1 else 0..];
                if (std.mem.find(u8, tail, "//") != null) return null;
                break;
            }
            if (t.text.len == 0) {
                if (t.loc.line == pos.line + 1) return null;
                continue;
            }
            const ch = t.text[0];
            switch (ch) {
                '(', '[', '{' => {
                    const qualified = eq(prev[1], ".");
                    try frames.append(a, .{
                        .close = if (ch == '(') ')' else if (ch == '[') ']' else '}',
                        .name = if (ch == '(' and name and !eq(prev[1], "fn")) prev[0] else "",
                        .qualifier = if (qualified) prev[2] else "",
                        .argument = @intFromBool(eq(prev[if (qualified) @as(usize, 3) else 1], "|>")),
                    });
                },
                ')', ']', '}' => _ = frames.pop(),
                ',' => if (frames.items.len > 0) {
                    const frame = &frames.items[frames.items.len - 1];
                    frame.argument += 1;
                    frame.label = "";
                },
                ':' => if (name and frames.items.len > 0) {
                    frames.items[frames.items.len - 1].label = prev[0];
                },
                else => {},
            }
            @memmove(prev[1..], prev[0..3]);
            prev[0] = t.text;
            name = t.kind == .name;
        }
        const trimmed = std.mem.trimStart(u8, line[0..end], " \t");
        const importing = trimmed.len > 6 and starts(u8, trimmed, "import") and std.ascii.isWhitespace(trimmed[6]);
        const partial = name and @intFromPtr(prev[0].ptr) + prev[0].len == @intFromPtr(before.ptr) + before.len;
        const prefix = if (importing) std.mem.trimStart(u8, trimmed[6..], " \t") else if (partial) prev[0] else "";
        const dot: usize = @intFromBool(partial);
        var range = nav.Range{ .start = pos, .end = pos };
        range.start.character -= std.unicode.calcUtf16LeLen(prefix) catch return null;
        for (line[end..]) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '_' and !(importing and ch == '/')) break;
            range.end.character += 1;
        }
        return .{ .a = a, .file = file, .before = before, .prefix = prefix, .qualifier = if (eq(prev[dot], ".")) prev[dot + 1] else "", .importing = importing, .range = range, .frames = frames.items };
    }

    pub fn imported(c: Cursor, alias: Str) ?Str {
        for (c.file.mod.imports) |imp| if (eq(imp.qualifier() orelse continue, alias)) return imp.name;
        return null;
    }

    fn locals(c: Cursor) ![]const *nav.Symbol {
        const head = c.before[0 .. c.before.len - c.prefix.len];
        var text: List(u8) = .empty;
        try text.appendSlice(c.a, head);
        try text.appendSlice(c.a, "cursor");
        var i = c.frames.len;
        while (i > 0) {
            i -= 1;
            try text.append(c.a, c.frames[i].close);
        }
        return nav.localsAt(c.a, text.items, head.len);
    }

    fn offer(c: Cursor, items: *List(Item), name: Str, kind: u8, detail: Str, auto: ?Str) !void {
        if (!starts(u8, name, c.prefix)) return;
        var insert = name;
        var edits: []const Edit = &.{};
        var description = detail;
        if (auto) |path| {
            if (c.qualifier.len == 0) insert = try fmt(c.a, "{s}.{s}", .{ basename(path), name });
            description = try fmt(c.a, "{s} (import {s})", .{ detail, path });
            const zero = nav.Position{ .line = 0, .character = 0 };
            const edit = try c.a.alloc(Edit, 1);
            edit[0] = .{ .range = .{ .start = zero, .end = zero }, .newText = try fmt(c.a, "import {s}\n", .{path}) };
            edits = edit;
        }
        try items.append(c.a, .{ .label = name, .kind = kind, .detail = description, .insertText = insert, .textEdit = .{ .range = c.range, .newText = insert }, .additionalTextEdits = edits });
    }

    fn module(c: Cursor, items: *List(Item), path: Str, file: ?*nav.File) !void {
        if (file == c.file) return;
        var alias = basename(path);
        for (c.file.mod.imports) |imp| {
            if (!eq(imp.name, path)) continue;
            alias = imp.qualifier() orelse return;
            if (c.qualifier.len == 0 or eq(alias, c.qualifier)) break;
        }
        const existing = c.imported(alias);
        if (c.importing) {
            if (existing == null or eq(c.prefix, path)) try c.offer(items, path, 9, path, null);
            return;
        }
        if (existing) |other| if (!eq(path, other)) return;
        if (c.qualifier.len != 0) {
            if (!eq(alias, c.qualifier)) return;
        } else if (existing != null) {
            return c.offer(items, alias, 9, path, null);
        }
        const auto = if (existing == null) path else null;
        if (eq(path, "flint/io")) {
            for (builtins) |b| if (eq(path, b.path)) try c.offer(items, b.name, 3, b.detail, auto);
            return;
        }
        var temporary: nav.File = undefined;
        const target = file orelse blk: {
            const text = nav.source(path) orelse return;
            if (std.mem.find(u8, text, c.prefix) == null) return;
            var d = m.Diagnostic{ .allocator = c.a };
            var idx = nav.Index{ .a = c.a };
            temporary = .{ .mod = try parser.parse(c.a, &d, path, try fmt(c.a, "<{s}>", .{path}), text), .text = text, .uri = "", .external = true };
            try temporary.declarations(&idx, c.a, &d);
            break :blk &temporary;
        };
        var values = target.values.valueIterator();
        while (values.next()) |s| if (s.*.public) try c.offer(items, s.*.name, if (s.*.kind == .function) 3 else 4, s.*.detail, auto);
    }

    pub fn complete(c: Cursor, idx: *nav.Index) ![]const Item {
        var items: List(Item) = .empty;
        if (!c.importing and c.qualifier.len == 0) {
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            const visible = try c.locals();
            var i = visible.len;
            while (i > 0) {
                i -= 1;
                const s = visible[i];
                if (!(try seen.getOrPut(c.a, s.name)).found_existing) try c.offer(&items, s.name, 6, s.detail, null);
            }
            var values = c.file.values.valueIterator();
            while (values.next()) |s| if (!seen.contains(s.*.name)) try c.offer(&items, s.*.name, if (s.*.kind == .function) 3 else 4, s.*.detail, null);
            for (c.file.mod.imports) |imp| for (imp.members) |item| {
                if (seen.contains(item.alias)) continue;
                if (idx.files.get(imp.name)) |file| {
                    const sym = (if (item.is_type) file.types.get(item.name) else file.values.get(item.name)) orelse continue;
                    if (sym.public) try c.offer(&items, item.alias, if (item.is_type) 7 else if (sym.kind == .function) 3 else 4, sym.detail, null);
                } else for (builtins) |b| if (eq(imp.name, b.path) and eq(item.name, b.name)) try c.offer(&items, item.alias, 3, b.detail, null);
            };
            for (builtins) |b| if (b.path.len == 0) try c.offer(&items, b.name, 4, b.detail, null);
        }
        var files = idx.files.iterator();
        while (files.next()) |entry| try c.module(&items, entry.key_ptr.*, entry.value_ptr.*);
        inline for (m.embedded_modules ++ .{"io"}) |part| {
            const path = "flint/" ++ part;
            if (!idx.files.contains(path)) try c.module(&items, path, null);
        }
        return items.items;
    }

    pub fn signature(c: Cursor) !?Help {
        var i = c.frames.len;
        while (i > 0) {
            i -= 1;
            const call = c.frames[i];
            if (call.name.len == 0) continue;
            const path = if (call.qualifier.len == 0) "" else c.imported(call.qualifier) orelse return null;
            for (builtins) |b| if (eq(path, b.path) and eq(call.name, b.name)) return help(c.a, b.detail, call.argument);
            const file = if (path.len == 0) c.file else c.file.imports.get(call.qualifier) orelse return null;
            const s = file.values.get(call.name) orelse return null;
            if (file != c.file and !s.public) return null;
            if (call.label.len != 0) {
                if (s.kind == .constructor) {
                    for (file.mod.types) |t| for (t.variants) |v| {
                        if (!eq(v.name, s.name)) continue;
                        for (v.fields, 0..) |field, n| if (eq(field.label, call.label)) return help(c.a, s.detail, n);
                    };
                } else for (file.mod.functions) |f| {
                    if (!eq(f.name, s.name)) continue;
                    for (f.params, 0..) |p, n| if (eq(p.label, call.label)) return help(c.a, s.detail, n);
                }
            }
            return help(c.a, s.detail, call.argument);
        }
        return null;
    }
};

// Split only outer parameters, keeping labels, annotations and callback
// types verbatim even when a parameter itself contains commas.
fn help(a: A, label: Str, argument: usize) !?Help {
    const open = std.mem.findScalar(u8, label, '(') orelse return null;
    var start = open + 1;
    var d = m.Diagnostic{ .allocator = a };
    var lex = parser.Lexer{ .rest = label[start..], .loc = .{ .path = "", .line = 1, .column = 1 }, .d = &d };
    var depth: usize = 0;
    var params: List(Parameter) = .empty;
    while (true) {
        const t = try lex.nextRecovering();
        if (t.kind == .eof) return null;
        if (eq(t.text, "(")) depth += 1;
        if (depth == 0 and (eq(t.text, ",") or eq(t.text, ")"))) {
            const i = label.len - lex.rest.len - 1;
            const text = std.mem.trim(u8, label[start..i], " \t\r\n");
            if (text.len > 0) try params.append(a, .{ .label = text });
            if (eq(t.text, ")")) break;
            start = i + 1;
        }
        if (eq(t.text, ")")) depth -= 1;
    }
    return .{ .signatures = .{.{ .label = label, .parameters = params.items }}, .activeParameter = argument };
}
