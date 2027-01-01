const std = @import("std");
const nav = @import("flint").navigation;
const Str = []const u8;

pub const Edit = struct { range: nav.Range, newText: Str };
pub const Action = struct {
    title: Str,
    kind: Str,
    edit: WorkspaceEdit,
};

/// A versioned edit also carries documentChanges, so clients that support
/// them refuse to apply it after the document changes.
pub const WorkspaceEdit = struct {
    changes: std.json.ArrayHashMap([]const Edit),
    version: ?i64 = null,

    pub fn jsonStringify(self: WorkspaceEdit, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("changes");
        try jws.write(self.changes);
        if (self.version) |version| {
            try jws.objectField("documentChanges");
            try jws.beginArray();
            for (self.changes.map.keys(), self.changes.map.values()) |uri, edits| try jws.write(.{
                .textDocument = .{ .uri = uri, .version = version },
                .edits = edits,
            });
            try jws.endArray();
        }
        try jws.endObject();
    }
};

pub fn add(a: std.mem.Allocator, out: *std.ArrayList(Action), title: Str, kind: Str, uri: Str, edits: []const Edit) !void {
    try addVersioned(a, out, title, kind, uri, null, edits);
}

pub fn addVersioned(a: std.mem.Allocator, out: *std.ArrayList(Action), title: Str, kind: Str, uri: Str, version: ?i64, edits: []const Edit) !void {
    var changes: std.json.ArrayHashMap([]const Edit) = .{};
    try changes.map.put(a, uri, try a.dupe(Edit, edits));
    try out.append(a, .{ .title = title, .kind = kind, .edit = .{ .changes = changes, .version = version } });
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
