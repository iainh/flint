const std = @import("std");
const nav = @import("flint").navigation;
const Str = []const u8;

pub const Edit = struct { range: nav.Range, newText: Str };
pub const Action = struct {
    title: Str,
    kind: Str,
    edit: struct { changes: std.json.ArrayHashMap([]const Edit) },
};

pub fn add(a: std.mem.Allocator, out: *std.ArrayList(Action), title: Str, kind: Str, uri: Str, edits: []const Edit) !void {
    var changes: std.json.ArrayHashMap([]const Edit) = .{};
    try changes.map.put(a, uri, try a.dupe(Edit, edits));
    try out.append(a, .{ .title = title, .kind = kind, .edit = .{ .changes = changes } });
}

pub fn offset(text: Str, pos: nav.Position) ?usize {
    var i: usize = 0;
    for (0..pos.line) |_| i = (std.mem.findScalarPos(u8, text, i, '\n') orelse return null) + 1;
    var units: usize = 0;
    while (units < pos.character) {
        if (i >= text.len or text[i] == '\n' or text[i] == '\r') return null;
        const width = std.unicode.utf8ByteSequenceLength(text[i]) catch return null;
        i += width;
        units += if (width == 4) @as(usize, 2) else 1;
    }
    return if (units == pos.character and i <= text.len) i else null;
}

pub fn position(text: Str, byte: usize) nav.Position {
    const prefix = text[0..byte];
    const start = if (std.mem.findScalarLast(u8, prefix, '\n')) |i| i + 1 else 0;
    return .{ .line = std.mem.countScalar(u8, prefix, '\n'), .character = std.unicode.calcUtf16LeLen(prefix[start..]) catch 0 };
}
