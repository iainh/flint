//! LSP views of one overlay snapshot. Hierarchy items round-trip by source
//! position, so no pointers or internal IDs survive a request.
const std = @import("std");
const nav = @import("flint").navigation;
const wire = @import("lsp_wire.zig");
const A = std.mem.Allocator;
const Str = []const u8;
const Value = std.json.Value;
const Writer = std.Io.Writer;
const List = std.ArrayList;
const eql = std.mem.eql;

pub const Method = enum {
    @"textDocument/hover",
    @"textDocument/definition",
    @"textDocument/typeDefinition",
    @"textDocument/references",
    @"textDocument/documentHighlight",
    @"textDocument/documentSymbol",
    @"workspace/symbol",
    @"textDocument/prepareCallHierarchy",
    @"callHierarchy/incomingCalls",
    @"callHierarchy/outgoingCalls",
    @"textDocument/foldingRange",
};
const Params = struct {
    textDocument: ?struct { uri: Str } = null,
    position: ?nav.Position = null,
    query: Str = "",
    context: ?struct { includeDeclaration: bool } = null,
    item: ?struct { uri: Str, selectionRange: nav.Range, name: Str } = null,
};
const Outline = struct {
    name: Str,
    kind: u8,
    detail: Str,
    range: nav.Range,
    selectionRange: nav.Range,
    fn before(_: void, x: Outline, y: Outline) bool {
        if (x.range.start.line == y.range.start.line) return x.range.start.character < y.range.start.character;
        return x.range.start.line < y.range.start.line;
    }
};
const Search = struct { name: Str, kind: u8, location: nav.Location, containerName: Str };
const Item = struct {
    name: Str,
    kind: u8,
    uri: Str,
    range: nav.Range,
    selectionRange: nav.Range,
    detail: Str,
    fn of(s: *nav.Symbol) Item {
        return .{ .name = s.name, .kind = @backingInt(s.kind), .uri = s.location.uri, .range = s.extent, .selectionRange = s.location.range, .detail = s.detail };
    }
};

fn send(a: A, w: *Writer, id: Value, result: anytype) !void {
    try wire.send(a, w, .{ .jsonrpc = "2.0", .id = id, .result = result });
}

pub fn respond(a: A, w: *Writer, projects: anytype, id: Value, method: Method, raw: Value) !void {
    const params = std.json.parseFromValueLeaky(Params, a, raw, .{ .ignore_unknown_fields = true }) catch return wire.send(a, w, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32602, .message = "Invalid params" } });
    const uri = if (params.item) |item| item.uri else if (params.textDocument) |doc| doc.uri else "";
    const canonical = if (wire.filePath(a, uri)) |path| try wire.fileUri(a, try std.fs.path.resolveAlloc(a, &.{path})) else |_| "";
    var matches: List(Search) = .empty;
    var it = projects.iterator();
    while (it.next()) |entry| {
        const p = entry.value_ptr;
        const root = entry.key_ptr.*;
        const snapshot = p.snapshot(a, root) catch continue;
        var idx = nav.build(a, &p.session.cache, snapshot, root, wire.fileUri) catch continue;
        if (method == .@"workspace/symbol") {
            for (idx.symbols.items) |s| {
                if (s.external or s.kind == .variable or s.kind == .module or std.ascii.findIgnoreCase(s.name, params.query) == null) continue;
                try matches.append(a, .{ .name = s.name, .kind = @backingInt(s.kind), .location = s.location, .containerName = s.module });
            }
            continue;
        }
        if (method == .@"textDocument/foldingRange") {
            var files = idx.files.valueIterator();
            while (files.next()) |f| if (eql(u8, f.*.uri, canonical)) return send(a, w, id, f.*.folds.items);
            continue;
        }
        if (method == .@"textDocument/documentSymbol") {
            var outline: List(Outline) = .empty;
            for (idx.symbols.items) |s| {
                if (!eql(u8, s.location.uri, canonical) or s.kind == .module or s.kind == .variable) continue;
                try outline.append(a, .{ .name = s.name, .kind = @backingInt(s.kind), .detail = s.detail, .range = s.extent, .selectionRange = s.location.range });
            }
            if (outline.items.len == 0) continue;
            std.mem.sort(Outline, outline.items, {}, Outline.before);
            return send(a, w, id, outline.items);
        }
        const pos = if (params.item) |item| item.selectionRange.start else params.position orelse break;
        for (idx.occurrences.items) |hit| {
            if (!eql(u8, hit.location.uri, canonical) or !hit.location.range.contains(pos)) continue;
            const s = hit.symbol;
            if (params.item) |item| if (!hit.declaration or !eql(u8, item.name, s.name)) continue;
            switch (method) {
                .@"textDocument/hover" => {
                    const value = if (s.docs.len == 0) s.detail else try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ s.detail, s.docs });
                    return send(a, w, id, .{ .contents = .{ .kind = "plaintext", .value = value }, .range = hit.location.range });
                },
                .@"textDocument/definition" => return send(a, w, id, s.location),
                .@"textDocument/typeDefinition" => return send(a, w, id, if (idx.typeDefinition(s)) |ty| ty.location else null),
                .@"textDocument/references" => {
                    var refs: List(nav.Location) = .empty;
                    const include = if (params.context) |ctx| ctx.includeDeclaration else false;
                    for (idx.occurrences.items) |ref| if (ref.symbol == s and (include or !ref.declaration)) try refs.append(a, ref.location);
                    return send(a, w, id, refs.items);
                },
                .@"textDocument/documentHighlight" => {
                    var marks: List(struct { range: nav.Range, kind: u8 }) = .empty;
                    for (idx.occurrences.items) |ref| if (ref.symbol == s and eql(u8, ref.location.uri, canonical)) try marks.append(a, .{ .range = ref.location.range, .kind = if (ref.declaration) 3 else 2 });
                    return send(a, w, id, marks.items);
                },
                .@"textDocument/prepareCallHierarchy" => {
                    if (s.kind != .function) return send(a, w, id, null);
                    return send(a, w, id, &[_]Item{Item.of(s)});
                },
                .@"callHierarchy/incomingCalls", .@"callHierarchy/outgoingCalls" => {
                    const incoming = method == .@"callHierarchy/incomingCalls";
                    var groups: std.AutoArrayHashMapUnmanaged(*nav.Symbol, List(nav.Range)) = .empty;
                    for (idx.occurrences.items) |ref| {
                        const caller = ref.caller orelse continue;
                        if ((if (incoming) ref.symbol else caller) != s) continue;
                        const group = try groups.getOrPut(a, if (incoming) caller else ref.symbol);
                        if (!group.found_existing) group.value_ptr.* = .empty;
                        try group.value_ptr.append(a, ref.location.range);
                    }
                    var calls: List(struct { from: Item, fromRanges: []const nav.Range }) = .empty;
                    var targets: List(struct { to: Item, fromRanges: []const nav.Range }) = .empty;
                    for (groups.keys(), groups.values()) |target, ranges| {
                        if (incoming) try calls.append(a, .{ .from = Item.of(target), .fromRanges = ranges.items }) else try targets.append(a, .{ .to = Item.of(target), .fromRanges = ranges.items });
                    }
                    if (incoming) return send(a, w, id, calls.items);
                    return send(a, w, id, targets.items);
                },
                else => unreachable,
            }
        }
    }
    switch (method) {
        .@"workspace/symbol" => try send(a, w, id, matches.items),
        .@"textDocument/definition", .@"textDocument/typeDefinition", .@"textDocument/hover", .@"textDocument/prepareCallHierarchy" => try send(a, w, id, null),
        else => try send(a, w, id, &[_]nav.Location{}),
    }
}
