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
    @"textDocument/semanticTokens/full",
    @"textDocument/inlayHint",
    @"textDocument/completion",
    @"textDocument/signatureHelp",
    @"textDocument/hover",
    @"textDocument/definition",
    @"textDocument/typeDefinition",
    @"textDocument/references",
    @"textDocument/prepareRename",
    @"textDocument/rename",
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
    range: ?nav.Range = null,
    query: Str = "",
    newName: Str = "",
    context: ?struct { includeDeclaration: bool = false } = null,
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

fn earlier(x: nav.Position, y: nav.Position) bool {
    return if (x.line == y.line) x.character < y.character else x.line < y.line;
}

fn sourceOrder(_: void, x: *const nav.Occurrence, y: *const nav.Occurrence) bool {
    return earlier(x.location.range.start, y.location.range.start);
}

const Hint = struct { position: nav.Position, label: Str };

fn annotate(a: A, w: *Writer, id: Value, method: Method, idx: *nav.Index, uri: Str, requested: ?nav.Range) !void {
    var hits: List(*const nav.Occurrence) = .empty;
    for (idx.occurrences.items) |*hit| if (eql(u8, hit.location.uri, uri)) try hits.append(a, hit);
    std.mem.sort(*const nav.Occurrence, hits.items, {}, sourceOrder);
    var hints: List(Hint) = .empty;
    var data: List(usize) = .empty;
    var prev = nav.Position{ .line = 0, .character = 0 };
    var end = prev;
    for (hits.items) |hit| {
        const r = hit.location.range;
        if (earlier(r.start, end) or r.end.line != r.start.line or r.end.character <= r.start.character) continue;
        end = r.end;
        if (method == .@"textDocument/inlayHint") {
            const pos = if (hit.declaration) r.end else r.start;
            if (requested) |bounds| if (earlier(pos, bounds.start) or !earlier(pos, bounds.end)) continue;
            const label = if (hit.declaration and hit.symbol.inferred) blk: {
                const ty = hit.symbol.ty orelse continue;
                if (eql(u8, ty, "?")) continue;
                break :blk try std.fmt.allocPrint(a, ": {s}", .{ty});
            } else if (hit.ownership) |ownership| try std.fmt.allocPrint(a, "{s} ", .{@tagName(ownership)}) else continue;
            try hints.append(a, .{ .position = pos, .label = label });
        } else {
            const kind: usize = switch (hit.symbol.kind) {
                .type => 0,
                .constructor => 1,
                .function => 2,
                .variable, .constant => 3,
                .module => 4,
            };
            const delta = r.start.line - prev.line;
            try data.appendSlice(a, &.{ delta, if (delta == 0) r.start.character - prev.character else r.start.character, r.end.character - r.start.character, kind, @intFromBool(hit.declaration) });
            prev = r.start;
        }
    }
    if (method == .@"textDocument/inlayHint") return send(a, w, id, hints.items);
    return send(a, w, id, .{ .data = data.items });
}

fn dispatch(a: A, w: *Writer, id: Value, method: Method, params: Params, idx: *nav.Index, canonical: Str, focus: ?Str, project: anytype, root: Str) !bool {
    if (method == .@"textDocument/inlayHint" or method == .@"textDocument/semanticTokens/full") {
        var files = idx.files.valueIterator();
        while (files.next()) |f| if (eql(u8, f.*.uri, canonical)) {
            try annotate(a, w, id, method, idx, canonical, params.range);
            return true;
        };
        return false;
    }
    if (method == .@"textDocument/foldingRange") {
        var files = idx.files.valueIterator();
        while (files.next()) |f| if (eql(u8, f.*.uri, canonical)) {
            try send(a, w, id, f.*.folds.items);
            return true;
        };
        return false;
    }
    if (method == .@"textDocument/documentSymbol") {
        var outline: List(Outline) = .empty;
        for (idx.symbols.items) |s| {
            if (!eql(u8, s.location.uri, canonical) or s.kind == .module or s.kind == .variable) continue;
            try outline.append(a, .{ .name = s.name, .kind = @backingInt(s.kind), .detail = s.detail, .range = s.extent, .selectionRange = s.location.range });
        }
        if (outline.items.len == 0) return false;
        std.mem.sort(Outline, outline.items, {}, Outline.before);
        try send(a, w, id, outline.items);
        return true;
    }
    const pos = if (params.item) |item| item.selectionRange.start else params.position orelse return false;
    if (method == .@"textDocument/completion" or method == .@"textDocument/signatureHelp") {
        var files = idx.files.valueIterator();
        while (files.next()) |f| {
            if (!eql(u8, f.*.uri, canonical)) continue;
            var cursor = try nav.assist.Cursor.init(a, f.*, pos) orelse return false;
            if (method == .@"textDocument/signatureHelp") {
                try send(a, w, id, try cursor.signature());
                return true;
            }
            if (@TypeOf(project) != @TypeOf(null)) {
                if (focus) |name| {
                    // Choose the scope before resolving imports (including C
                    // headers). Only unbound names need auto-import candidates.
                    const needed: nav.Scope = if (cursor.imported(cursor.qualifier) != null) .direct else .completion;
                    const expanded = project.index(root, a, name, needed) catch return false;
                    // The cursor borrows source text, but its file belongs to the view.
                    cursor.file = expanded.files.get(name) orelse return false;
                    try send(a, w, id, try cursor.complete(expanded));
                    return true;
                }
            }
            try send(a, w, id, try cursor.complete(idx));
            return true;
        }
        return false;
    }
    for (idx.occurrences.items) |hit| {
        if (!eql(u8, hit.location.uri, canonical) or !hit.location.range.contains(pos)) continue;
        const s = hit.symbol;
        if (params.item) |item| if (!hit.declaration or !eql(u8, item.name, s.name)) continue;
        switch (method) {
            .@"textDocument/hover" => {
                const value = if (s.docs.len == 0)
                    try std.fmt.allocPrint(a, "```flint\n{s}\n```", .{s.detail})
                else
                    try std.fmt.allocPrint(a, "```flint\n{s}\n```\n\n{s}", .{ s.detail, s.docs });
                try send(a, w, id, .{ .contents = .{ .kind = "markdown", .value = value }, .range = hit.location.range });
                return true;
            },
            .@"textDocument/definition" => {
                try send(a, w, id, s.location);
                return true;
            },
            .@"textDocument/typeDefinition" => {
                try send(a, w, id, if (idx.typeDefinition(s)) |ty| ty.location else null);
                return true;
            },
            .@"textDocument/prepareRename", .@"textDocument/rename" => {
                if (hit.aliased or !idx.editable(s)) {
                    try send(a, w, id, null);
                    return true;
                }
                if (method == .@"textDocument/prepareRename") {
                    try send(a, w, id, .{ .range = hit.location.range, .placeholder = s.name });
                    return true;
                }
                if (@TypeOf(project) != @TypeOf(null)) try idx.search(project.storage.allocator(), s);
                if (!idx.canRename(a, s, params.newName)) {
                    try send(a, w, id, null);
                    return true;
                }
                const Edit = @import("actions.zig").Edit;
                var groups: std.StringArrayHashMapUnmanaged(List(Edit)) = .empty;
                for (idx.occurrences.items) |ref| {
                    if (ref.symbol != s or ref.aliased) continue;
                    const group = try groups.getOrPut(a, ref.location.uri);
                    if (!group.found_existing) group.value_ptr.* = .empty;
                    const edit: Edit = if (ref.shorthand_end) |end| .{
                        .range = .{ .start = end, .end = end },
                        .newText = if (eql(u8, params.newName, s.name)) "" else try std.fmt.allocPrint(a, " {s}", .{params.newName}),
                    } else .{ .range = ref.location.range, .newText = params.newName };
                    try group.value_ptr.append(a, edit);
                }
                var changes: std.json.ArrayHashMap([]const Edit) = .{};
                for (groups.keys(), groups.values()) |file, edits| try changes.map.put(a, file, edits.items);
                try send(a, w, id, .{ .changes = changes });
                return true;
            },
            .@"textDocument/references" => {
                if (@TypeOf(project) != @TypeOf(null)) try idx.search(project.storage.allocator(), s);
                var refs: List(nav.Location) = .empty;
                const include = if (params.context) |ctx| ctx.includeDeclaration else false;
                for (idx.occurrences.items) |ref| if (ref.symbol == s and (include or !ref.declaration)) try refs.append(a, ref.location);
                try send(a, w, id, refs.items);
                return true;
            },
            .@"textDocument/documentHighlight" => {
                var marks: List(struct { range: nav.Range, kind: u8 }) = .empty;
                for (idx.occurrences.items) |ref| if (ref.symbol == s and eql(u8, ref.location.uri, canonical)) try marks.append(a, .{ .range = ref.location.range, .kind = if (ref.declaration) 3 else 2 });
                try send(a, w, id, marks.items);
                return true;
            },
            .@"textDocument/prepareCallHierarchy" => {
                if (s.kind != .function) {
                    try send(a, w, id, null);
                    return true;
                }
                try send(a, w, id, &[_]Item{Item.of(s)});
                return true;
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
                if (incoming) try send(a, w, id, calls.items) else try send(a, w, id, targets.items);
                return true;
            },
            else => unreachable,
        }
    }
    return false;
}

pub fn respond(io: std.Io, a: A, w: *Writer, projects: anytype, id: Value, method: Method, raw: Value) !void {
    const params = std.json.parseFromValueLeaky(Params, a, raw, .{ .ignore_unknown_fields = true }) catch return wire.send(a, w, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32602, .message = "Invalid params" } });
    const uri = if (params.item) |item| item.uri else if (params.textDocument) |doc| doc.uri else "";
    const path = if (wire.filePath(a, uri)) |raw_path| try std.fs.path.resolveAlloc(a, &.{raw_path}) else |_| "";
    const canonical = if (path.len != 0) try wire.fileUri(a, path) else "";
    const scope: nav.Scope = switch (method) {
        .@"textDocument/foldingRange", .@"textDocument/completion" => .outline,
        .@"textDocument/documentSymbol" => .symbols,
        .@"textDocument/prepareRename", .@"textDocument/rename", .@"textDocument/references" => .search,
        .@"textDocument/semanticTokens/full", .@"textDocument/definition", .@"textDocument/documentHighlight" => .direct,
        .@"textDocument/inlayHint", .@"textDocument/hover", .@"textDocument/typeDefinition", .@"textDocument/signatureHelp" => .typed,
        else => .workspace,
    };
    var matches: List(Search) = .empty;
    // A document in one open root must not warm every other project's
    // index. Installed library sources and C headers have no owning root.
    var owner: ?Str = null;
    if (method != .@"workspace/symbol") {
        var dir = std.fs.path.dirname(path);
        while (dir) |parent| : (dir = std.fs.path.dirname(parent)) {
            if (projects.contains(parent)) {
                owner = parent;
                break;
            }
        }
    }
    var it = projects.iterator();
    while (it.next()) |entry| {
        const p = entry.value_ptr;
        const root = entry.key_ptr.*;
        if (owner) |parent| if (!eql(u8, root, parent)) continue;
        const relative = if (owner != null) std.mem.trimStart(u8, path[root.len..], "/") else "";
        const focus = if (scope != .workspace and std.mem.startsWith(u8, relative, "src/") and std.mem.endsWith(u8, relative, ".fl")) relative[4 .. relative.len - 3] else null;
        const idx = p.index(root, a, focus, scope) catch continue;
        if (method == .@"workspace/symbol") {
            for (idx.symbols.items) |s| {
                if (s.external or s.kind == .variable or s.kind == .module or std.ascii.findIgnoreCase(s.name, params.query) == null) continue;
                try matches.append(a, .{ .name = s.name, .kind = @backingInt(s.kind), .location = s.location, .containerName = s.module });
            }
            continue;
        }
        if (try dispatch(a, w, id, method, params, idx, canonical, focus, p, root)) return;
    }
    if (method != .@"workspace/symbol" and owner == null and path.len != 0) {
        if (try nav.libraryModuleForPath(a, io, path)) |mod_name| {
            var lib_idx = nav.buildLibrary(a, io, mod_name, wire.fileUri) catch null;
            if (lib_idx) |*idx| {
                if (try dispatch(a, w, id, method, params, idx, canonical, null, null, "")) return;
            }
        }
    }
    switch (method) {
        .@"workspace/symbol" => try send(a, w, id, matches.items),
        .@"textDocument/prepareRename", .@"textDocument/rename" => try send(a, w, id, null),
        .@"textDocument/semanticTokens/full" => try send(a, w, id, null),
        .@"textDocument/signatureHelp", .@"textDocument/definition", .@"textDocument/typeDefinition", .@"textDocument/hover", .@"textDocument/prepareCallHierarchy" => try send(a, w, id, null),
        else => try send(a, w, id, &[_]nav.Location{}),
    }
}
