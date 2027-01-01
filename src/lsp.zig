//! LSP 3.17, full document synchronization. Each project has one resident
//! checker and a lazy navigation index for the current revision.
const std = @import("std");
const flint = @import("flint");
const wire = @import("lsp_wire.zig");
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Value = std.json.Value;
const eql = std.mem.eql;
const heap = std.heap.c_allocator;

const nav = @import("lsp_navigation.zig");
const actions = @import("actions.zig");
const diag = flint.diagnostics;
const Position = flint.navigation.Position;
const Related = struct { location: flint.navigation.Location, message: Str };

const Diagnostic = struct {
    range: flint.navigation.Range,
    severity: u8 = 1,
    code: Str = "",
    deprecated: bool = false,
    source: Str = "flint",
    message: Str,
    relatedInformation: []const Related = &.{},

    pub fn jsonStringify(d: Diagnostic, out: *std.json.Stringify) !void {
        if (d.deprecated) return out.write(.{ .range = d.range, .severity = d.severity, .code = d.code, .source = d.source, .message = d.message, .tags = [_]u32{2} });
        if (d.relatedInformation.len == 0) return out.write(.{ .range = d.range, .severity = d.severity, .code = d.code, .source = d.source, .message = d.message });
        try out.write(.{ .range = d.range, .severity = d.severity, .code = d.code, .source = d.source, .message = d.message, .relatedInformation = d.relatedInformation });
    }
};

fn tokenRange(text: Str, line: u32, column: u32, explicit_len: u32) flint.navigation.Range {
    const span = diag.spanAt(text, line, column, explicit_len);
    return .{
        .start = .{ .line = span.line_index, .character = span.utf16_start },
        .end = .{ .line = span.line_index, .character = span.utf16_end },
    };
}

fn diagnostic(a: Allocator, text: Str, line: u32, column: u32, explicit_len: u32, raw: diag.Entry) !Diagnostic {
    const resolved = diag.resolveEntry(raw);
    return .{
        .range = tokenRange(text, line, column, explicit_len),
        .severity = if (resolved.severity == .warning) 2 else 1,
        .code = resolved.code,
        .deprecated = resolved.deprecated,
        .message = try diag.lspMessage(a, resolved),
    };
}

const Document = struct {
    uri: Str,
    version: i64,
    text: Str,

    fn free(doc: Document) void {
        heap.free(doc.uri);
        heap.free(doc.text);
    }
};

// Keep only scalars and static labels: the compiler report and cache events
// borrow the check's request arena. Navigation may also replace syntax slots.
const CheckStats = struct {
    elapsedNs: i64 = 0,
    ok: bool = false,
    parsedFiles: usize = 0,
    checked: usize = 0,
    unit: Str = "functions",
    reason: Str = "snapshot failed",
};

const Project = struct {
    session: flint.Session,
    stats: ?CheckStats = null,
    docs: std.StringHashMapUnmanaged(Document) = .empty,
    previous: std.ArrayList(Str) = .empty,
    related: bool,
    navigation: ?flint.navigation.Index = null,
    manifest: ?Str = null,
    scope: flint.navigation.Scope = .workspace,
    focus: ?Str = null,
    storage: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    // Lint edits from the last completed check, for code actions.
    fixes: std.ArrayList(LintFix) = .empty,
    fix_storage: std.heap.ArenaAllocator = .init(std.heap.page_allocator),

    fn deinit(p: *Project) void {
        p.storage.deinit();
        p.fix_storage.deinit();
        if (p.manifest) |text| heap.free(text);
        var it = p.docs.iterator();
        while (it.next()) |entry| {
            heap.free(entry.key_ptr.*);
            entry.value_ptr.free();
        }
        p.docs.deinit(heap);
        for (p.previous.items) |path| heap.free(path);
        p.previous.deinit(heap);
        p.session.deinit();
    }

    fn publish(p: *Project, a: Allocator, w: *Writer, root: Str, path: Str, errors: []const Diagnostic) !void {
        const doc = p.docs.get(path);
        const uri = if (doc) |d| d.uri else try wire.fileUri(a, try std.fs.path.join(a, &.{ root, path }));
        const method = "textDocument/publishDiagnostics";
        if (doc) |d| {
            try wire.send(a, w, .{ .jsonrpc = "2.0", .method = method, .params = .{ .uri = uri, .version = d.version, .diagnostics = errors } });
        } else {
            try wire.send(a, w, .{ .jsonrpc = "2.0", .method = method, .params = .{ .uri = uri, .diagnostics = errors } });
        }
    }

    fn snapshot(p: *Project, a: Allocator, root: Str) !flint.Snapshot {
        // Project I/O and Clang's relative header search both use cwd.
        // Checks run serially and join all parser jobs before switching.
        try std.process.setCurrentPath(p.session.io, root);
        var buffers: std.StringHashMapUnmanaged(Str) = .empty;
        var it = p.docs.iterator();
        while (it.next()) |entry| try buffers.put(a, entry.key_ptr.*, entry.value_ptr.text);
        return flint.Snapshot.readWithBuffers(a, p.session.io, buffers);
    }

    pub fn index(p: *Project, root: Str, scratch: Allocator, focus: ?Str, requested: flint.navigation.Scope) !*flint.navigation.Index {
        const scope = if (focus == null) .workspace else requested;
        if (p.navigation != null and (p.scope == .workspace or
            (eql(u8, p.focus.?, focus orelse "") and p.scope.covers(scope)))) return &p.navigation.?;

        // Discard links before parsing can replace any backing file arena.
        p.navigation = null;
        _ = p.storage.reset(.free_all);
        const a = p.storage.allocator();
        if (p.manifest == null) {
            // Refresh once on first use, including changes on disk since the
            // check. The syntax slots now own the merged source snapshot.
            const current = try p.snapshot(scratch, root);
            try current.parse(scratch, p.session.io, &p.session.syntax);
            p.manifest = try heap.dupe(u8, current.manifest);
        } else try std.process.setCurrentPath(p.session.io, root);
        p.scope = scope;
        p.focus = if (focus) |name| try a.dupe(u8, name) else null;
        p.navigation = try flint.navigation.build(a, scratch, &p.session, p.manifest.?, root, focus, scope, wire.fileUri);
        return &p.navigation.?;
    }

    fn check(p: *Project, a: Allocator, w: *Writer, root: Str, changed: ?Str) !void {
        p.navigation = null;
        // Until this check completes, no version has current fixes.
        p.fixes = .empty;
        _ = p.fix_storage.reset(.retain_capacity);
        var fixes: std.ArrayList(LintFix) = .empty;
        _ = p.storage.reset(.free_all);
        if (p.manifest) |text| heap.free(text);
        p.manifest = null;
        var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(Diagnostic)) = .empty;
        const start = std.Io.Timestamp.now(p.session.io, .awake);
        var stats: CheckStats = .{};
        if (p.docs.count() != 0) {
            if (p.snapshot(a, root)) |current| {
                var api = false;
                var main = false;
                for (current.files) |file| {
                    if (eql(u8, file.path, "src/api.fl")) api = true;
                    if (eql(u8, file.path, "src/main.fl")) main = true;
                }
                p.session.library = api and !main;
                // Lint settings come from the (possibly unsaved) manifest.
                // Invalid settings fall back to the defaults and report there.
                var lint_d = flint.Diagnostic{ .allocator = a };
                var config_error: ?Diagnostic = null;
                const policy = if (flint.parseManifest(&lint_d, current.manifest)) |manifest|
                    flint.lint.Policy.fromManifest(&lint_d, manifest.lint) catch blk: {
                        const loc = lint_d.location.?;
                        config_error = try diagnostic(a, current.manifest, loc.line, loc.column, 0, .{ .code = lint_d.code, .message = lint_d.reason, .hint = lint_d.hint });
                        break :blk flint.lint.Policy{};
                    }
                else |_|
                    flint.lint.Policy{};
                var collector = flint.lint.Collector{ .policy = policy };
                p.session.lint = &collector;
                defer p.session.lint = null;
                const result = p.session.compile(a, current, .check, .{}) catch |err| switch (err) {
                    error.Superseded => return,
                    else => return err,
                };
                stats.ok = result.ok;
                if (!result.ok) {
                    const fallback_issues = [_]flint.Issue{.{
                        .message = result.diagnostic,
                        .code = result.code,
                        .reason = if (result.reason.len != 0) result.reason else result.diagnostic,
                        .hint = result.hint,
                        .location = result.location,
                        .original = result.original,
                        .original_message = result.original_message,
                        .labels = result.labels,
                    }};
                    const issues = if (result.issues.len != 0) result.issues else fallback_issues[0..];
                    for (issues) |issue| {
                        const reason = if (issue.reason.len != 0) issue.reason else issue.message;
                        var issue_path: Str = "flint.toml";
                        var problem: Diagnostic = undefined;
                        if (issue.location) |loc| {
                            var text = current.manifest;
                            for (current.files) |file| if (eql(u8, file.path, loc.path)) {
                                issue_path = file.path;
                                text = file.text;
                                break;
                            };
                            problem = try diagnostic(a, text, loc.line, loc.column, 0, .{
                                .code = issue.code,
                                .message = reason,
                                .hint = issue.hint,
                            });
                            if (p.related) {
                                var rels: std.ArrayList(Related) = .empty;
                                if (issue.original) |first| if (first.path.len != 0 and first.path[0] != '<' and first.line > 0) {
                                    const uri = if (p.docs.get(first.path)) |doc| doc.uri else try wire.fileUri(a, try std.fs.path.join(a, &.{ root, first.path }));
                                    var orig_text = text;
                                    if (!eql(u8, first.path, loc.path)) {
                                        orig_text = "";
                                        for (current.files) |file| if (eql(u8, file.path, first.path)) {
                                            orig_text = file.text;
                                            break;
                                        };
                                    }
                                    const range = tokenRange(orig_text, first.line, first.column, 0);
                                    const rel_msg = if (issue.original_message.len != 0) issue.original_message else "First declared here";
                                    try rels.append(a, .{ .location = .{ .uri = uri, .range = range }, .message = rel_msg });
                                };
                                for (issue.labels) |lbl| {
                                    if (lbl.loc.path.len == 0 or lbl.loc.path[0] == '<' or lbl.loc.line == 0) continue;
                                    const uri = if (p.docs.get(lbl.loc.path)) |doc| doc.uri else try wire.fileUri(a, try std.fs.path.join(a, &.{ root, lbl.loc.path }));
                                    var lbl_text = text;
                                    if (!eql(u8, lbl.loc.path, loc.path)) {
                                        lbl_text = "";
                                        for (current.files) |file| if (eql(u8, file.path, lbl.loc.path)) {
                                            lbl_text = file.text;
                                            break;
                                        };
                                    }
                                    const range = tokenRange(lbl_text, lbl.loc.line, lbl.loc.column, 0);
                                    try rels.append(a, .{ .location = .{ .uri = uri, .range = range }, .message = lbl.message });
                                }
                                if (rels.items.len != 0) problem.relatedInformation = rels.items;
                            }
                        } else problem = try diagnostic(a, "", 1, 1, 0, .{ .code = issue.code, .message = reason, .hint = issue.hint });
                        const group = try groups.getOrPutValue(a, issue_path, .empty);
                        try group.value_ptr.append(a, problem);
                    }
                }
                if (config_error) |item| {
                    const group = try groups.getOrPutValue(a, "flint.toml", .empty);
                    try group.value_ptr.append(a, item);
                }
                for (try collector.finish(a)) |finding| {
                    for (current.files) |file| {
                        if (!eql(u8, file.path, finding.path)) continue;
                        var note = try diagnostic(a, file.text, finding.line, finding.column, 0, .{
                            .code = @tagName(finding.id),
                            .severity = if (finding.level == .deny) .@"error" else .warning,
                            .message = finding.message,
                            .hint = finding.hint,
                        });
                        note.range.end = tokenRange(file.text, finding.end_line, finding.end_column, 0).start;
                        note.source = "flint lint";
                        const group = try groups.getOrPutValue(a, file.path, .empty);
                        try group.value_ptr.append(a, note);
                        break;
                    }
                }
                // Actions offer fixes for rules the policy allows too, such
                // as inferred annotations, with the same edits as --fix.
                var every = collector;
                every.policy = .{ .levels = @splat(.warn) };
                for (try every.finish(a)) |finding| {
                    const edit = finding.fix orelse continue;
                    const doc = p.docs.get(finding.path) orelse continue;
                    const text = for (current.files) |file| {
                        if (eql(u8, file.path, finding.path)) break file.text;
                    } else continue;
                    const first = tokenRange(text, finding.line, finding.column, 0).start;
                    const end = tokenRange(text, finding.end_line, finding.end_column, 0).start;
                    const from = flint.lint.utf16At(text, edit.start);
                    const to = flint.lint.utf16At(text, edit.end);
                    try fixes.append(a, .{
                        .id = finding.id,
                        .version = doc.version,
                        .path = finding.path,
                        .range = .{ .start = first, .end = end },
                        .edit = .{ .range = .{ .start = .{ .line = from.line, .character = from.character }, .end = .{ .line = to.line, .character = to.character } }, .newText = edit.text },
                        .name = if (finding.id == .unused_import) importName(text[edit.start..edit.end]) else "",
                        .enabled = collector.policy.level(finding.id) != .allow,
                    });
                }
                for (result.warnings) |warning| {
                    const loc = warning.loc;
                    for (current.files) |file| {
                        if (!eql(u8, file.path, loc.path)) continue;
                        const note = try diagnostic(a, file.text, loc.line, loc.column, @intCast(warning.width), .{
                            .severity = .warning,
                            .message = warning.message,
                            .deprecated = warning.deprecated,
                        });
                        const group = try groups.getOrPutValue(a, file.path, .empty);
                        try group.value_ptr.append(a, note);
                        break;
                    }
                }
                stats.parsedFiles = result.parsed;
                stats.checked = result.checked.len;
                stats.reason = if (stats.checked == 0)
                    (if (result.ok) "all function bodies reused" else "failed before checking new bodies")
                else if (p.stats == null)
                    "cold function cache"
                else
                    "no matching Core for body and dependencies";
            } else |err| {
                const group = try groups.getOrPutValue(a, "flint.toml", .empty);
                try group.value_ptr.append(a, try diagnostic(a, "", 1, 1, 0, .{ .message = @errorName(err) }));
            }
        }
        // Errors can leave a phase early. Check again before changing the
        // client's diagnostics or our record of the last published error.
        if (p.session.cancellation) |c| if (c.poll(c.context)) return;
        p.fixes = .empty;
        const keep = p.fix_storage.allocator();
        for (fixes.items) |fix| {
            var owned = fix;
            owned.path = try keep.dupe(u8, fix.path);
            owned.name = try keep.dupe(u8, fix.name);
            owned.edit.newText = try keep.dupe(u8, fix.edit.newText);
            try p.fixes.append(keep, owned);
        }
        stats.elapsedNs = @intCast(start.durationTo(std.Io.Timestamp.now(p.session.io, .awake)).toNanoseconds());
        p.stats = stats;
        // Publication replaces all diagnostics for a file, including warnings
        // added or removed by an edit to a different module.
        for (p.previous.items) |old| {
            if (!groups.contains(old) and !eql(u8, old, changed orelse "")) try p.publish(a, w, root, old, &.{});
        }
        for (p.previous.items) |old| heap.free(old);
        p.previous.clearRetainingCapacity();
        try p.previous.ensureTotalCapacity(heap, groups.count());
        for (groups.keys(), groups.values()) |name, group| {
            try p.publish(a, w, root, name, group.items);
            p.previous.appendAssumeCapacity(try heap.dupe(u8, name));
        }
        if (changed) |name| if (!groups.contains(name)) try p.publish(a, w, root, name, &.{});
    }
};

const refactor = @import("refactor.zig");
const LintFix = refactor.LintFix;

// The module named by a removed `import` line.
fn importName(line: Str) Str {
    var rest = std.mem.trim(u8, line, " \t\r\n");
    if (std.mem.startsWith(u8, rest, "import")) rest = std.mem.trimStart(u8, rest["import".len..], " \t");
    const end = std.mem.findAny(u8, rest, " \t.{") orelse rest.len;
    return rest[0..end];
}

const Projects = std.StringHashMapUnmanaged(Project);
const Action = enum { didOpen, didChange, didSave, didClose };
const Params = struct {
    textDocument: struct { uri: Str, version: ?i64 = null, text: ?Str = null },
    contentChanges: []const struct { text: Str, range: ?Value = null } = &.{},
};

fn newer(open: *const Document, params: Params) bool {
    const version = params.textDocument.version orelse return false;
    if (version <= open.version or params.contentChanges.len == 0) return false;
    return params.contentChanges[params.contentChanges.len - 1].range == null;
}

fn replace(open: *Document, params: Params) !bool {
    if (!newer(open, params)) return false;
    const last = params.contentChanges[params.contentChanges.len - 1];
    const text = try heap.dupe(u8, last.text);
    heap.free(open.text);
    open.text = text;
    open.version = params.textDocument.version.?;
    return true;
}

const Pending = struct {
    input: *std.Io.Reader,
    uri: Str,
    open: *Document,
    barrier: bool = false,

    fn poll(context: *anyopaque) bool {
        const self: *Pending = @ptrCast(@alignCast(context));
        return self.scan(false) catch false;
    }

    // Before checking, apply all queued replacements. During a check leave
    // the first newer frame for normal dispatch, without mutating the snapshot.
    fn scan(self: *Pending, apply: bool) !bool {
        if (self.barrier) return false;
        while (wire.queued(self.input) catch null) |frame| {
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            const a = scratch.allocator();
            const next = std.json.parseFromSliceLeaky(Value, a, frame.body, .{}) catch break;
            if (next != .object or next.object.contains("id")) break;
            const method = next.object.get("method") orelse break;
            if (method != .string or !eql(u8, method.string, "textDocument/didChange")) break;
            const change = std.json.parseFromValueLeaky(Params, a, next.object.get("params") orelse break, .{ .ignore_unknown_fields = true }) catch break;
            if (!eql(u8, change.textDocument.uri, self.uri)) break;
            if (apply) {
                _ = try replace(self.open, change);
            } else if (newer(self.open, change)) return true;
            self.input.toss(frame.size);
        } else return false;
        self.barrier = true;
        return false;
    }
};

fn update(io: std.Io, a: Allocator, input: *std.Io.Reader, w: *Writer, projects: *Projects, action: Action, params: Params, related: bool) !void {
    const doc = params.textDocument;
    const raw = wire.filePath(a, doc.uri) catch return;
    const absolute = try std.fs.path.resolveAlloc(a, &.{raw});
    var root = std.fs.path.dirname(absolute) orelse return;
    while (!projects.contains(root)) {
        const manifest = try std.fs.path.join(a, &.{ root, "flint.toml" });
        std.Io.Dir.accessAbsolute(io, manifest, .{}) catch {
            root = std.fs.path.dirname(root) orelse return;
            continue;
        };
        break;
    }
    const path = std.mem.trimStart(u8, absolute[root.len..], "/");
    if (!eql(u8, path, "flint.toml") and !flint.validSourcePath(path)) return;
    if (!projects.contains(root)) {
        if (action != .didOpen or doc.version == null or doc.text == null) return;
        try projects.put(heap, try heap.dupe(u8, root), .{ .session = flint.Session.init(io, true), .related = related });
    }
    const p = projects.getPtr(root).?;
    switch (action) {
        .didOpen => {
            if (p.docs.contains(path)) return;
            const version = doc.version orelse return;
            const text = doc.text orelse return;
            try p.docs.put(heap, try heap.dupe(u8, path), .{ .version = version, .uri = try heap.dupe(u8, doc.uri), .text = try heap.dupe(u8, text) });
        },
        .didChange => {
            const open = p.docs.getPtr(path) orelse return;
            if (!try replace(open, params)) return;
        },
        .didClose => {
            const removed = p.docs.fetchRemove(path) orelse return;
            heap.free(removed.key);
            removed.value.free();
        },
        .didSave => {},
    }
    if (p.docs.getPtr(path)) |open| {
        var pending = Pending{ .input = input, .uri = doc.uri, .open = open };
        if (action == .didChange) _ = try pending.scan(true);
        p.session.cancellation = .{ .context = &pending, .poll = Pending.poll };
        defer p.session.cancellation = null;
        return p.check(a, w, root, path);
    }
    try p.check(a, w, root, path);
    if (p.docs.count() == 0) {
        p.deinit();
        heap.free(projects.fetchRemove(root).?.key);
    }
}

fn checkStats(a: Allocator, projects: *const Projects, raw: Value) !?CheckStats {
    const params = std.json.parseFromValueLeaky(Params, a, raw, .{ .ignore_unknown_fields = true }) catch return null;
    const path = wire.filePath(a, params.textDocument.uri) catch return null;
    const absolute = try std.fs.path.resolveAlloc(a, &.{path});
    var dir = std.fs.path.dirname(absolute);
    while (dir) |root| : (dir = std.fs.path.dirname(root)) {
        const project = projects.getPtr(root) orelse continue;
        const file = std.mem.trimStart(u8, absolute[root.len..], "/");
        if (project.docs.contains(file)) return project.stats;
    }
    return null;
}

fn codeActions(a: Allocator, projects: *Projects, raw: Value) ![]const actions.Action {
    const params = std.json.parseFromValueLeaky(struct {
        textDocument: struct { uri: Str },
        range: flint.navigation.Range,
        context: struct { only: ?[]const Str = null } = .{},
    }, a, raw, .{ .ignore_unknown_fields = true }) catch return &.{};
    const path = wire.filePath(a, params.textDocument.uri) catch return &.{};
    const absolute = try std.fs.path.resolveAlloc(a, &.{path});
    var dir = std.fs.path.dirname(absolute);
    while (dir) |root| : (dir = std.fs.path.dirname(root)) {
        const project = projects.getPtr(root) orelse continue;
        const relative = std.mem.trimStart(u8, absolute[root.len..], "/");
        if (!project.docs.contains(relative) or !std.mem.endsWith(u8, relative, ".fl")) return &.{};
        const name = relative[4 .. relative.len - 3];
        const idx = project.index(root, a, name, .actions) catch return &.{};
        const file = idx.files.get(name) orelse return &.{};
        // Fixes from an older version would edit the wrong text.
        const version = project.docs.get(relative).?.version;
        var fixes: std.ArrayList(LintFix) = .empty;
        for (project.fixes.items) |fix| if (fix.version == version and eql(u8, fix.path, relative)) try fixes.append(a, fix);
        return refactor.collect(a, idx, file, params.range, params.context.only, fixes.items);
    }
    return &.{};
}

fn formatting(a: Allocator, projects: *const Projects, raw: Value) ![]const actions.Edit {
    const params = std.json.parseFromValueLeaky(Params, a, raw, .{ .ignore_unknown_fields = true }) catch return &.{};
    const path = wire.filePath(a, params.textDocument.uri) catch return &.{};
    const absolute = try std.fs.path.resolveAlloc(a, &.{path});
    if (!std.mem.endsWith(u8, absolute, ".fl")) return &.{};
    var dir = std.fs.path.dirname(absolute);
    while (dir) |root| : (dir = std.fs.path.dirname(root)) {
        const project = projects.getPtr(root) orelse continue;
        const file = std.mem.trimStart(u8, absolute[root.len..], "/");
        const doc = project.docs.get(file) orelse return &.{};
        var problem = flint.Diagnostic{ .allocator = a };
        const formatted = flint.format(a, &problem, file, doc.text) catch return &.{};
        if (eql(u8, formatted, doc.text)) return &.{};

        var line: usize = 0;
        var start: usize = 0;
        while (std.mem.findAnyPos(u8, doc.text, start, "\r\n")) |i| {
            line += 1;
            start = i + 1;
            if (doc.text[i] == '\r' and start < doc.text.len and doc.text[start] == '\n') start += 1;
        }
        const edits = try a.alloc(actions.Edit, 1);
        edits[0] = .{ .newText = formatted, .range = .{
            .start = .{ .line = 0, .character = 0 },
            .end = .{ .line = line, .character = try std.unicode.calcUtf16LeLen(doc.text[start..]) },
        } };
        return edits;
    }
    return &.{};
}

fn reject(a: Allocator, w: *Writer, id: ?Value, code: i32, message: Str) !void {
    try wire.send(a, w, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = message } });
}

pub fn serve(io: std.Io) !u8 {
    const in_buf = try heap.alloc(u8, wire.max_frame);
    defer heap.free(in_buf);
    var out_buf: [4096]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(io, in_buf);
    var output = std.Io.File.stdout().writerStreaming(io, &out_buf);
    const w = &output.interface;
    var projects: Projects = .empty;
    defer {
        var it = projects.iterator();
        while (it.next()) |entry| {
            heap.free(entry.key_ptr.*);
            entry.value_ptr.deinit();
        }
        projects.deinit(heap);
    }
    var state: enum { fresh, running, shutdown } = .fresh;
    var register_watch = false;
    var related = false;
    while (true) {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const body = try wire.read(a, &input.interface) orelse return 0;
        const msg = std.json.parseFromSliceLeaky(Value, a, body, .{}) catch {
            try reject(a, w, null, -32700, "Parse error");
            continue;
        };
        if (msg != .object) {
            try reject(a, w, null, -32600, "Invalid request");
            continue;
        }
        const id = msg.object.get("id");
        const name = msg.object.get("method") orelse continue;
        if (name != .string) {
            try reject(a, w, id, -32600, "Invalid method");
            continue;
        }
        const method = name.string;
        if (id != null) {
            if (state == .fresh and eql(u8, method, "initialize")) {
                state = .running;
                var capability = msg;
                for ([_]Str{ "params", "capabilities", "workspace", "didChangeWatchedFiles", "dynamicRegistration" }) |key| {
                    if (capability != .object) break;
                    capability = capability.object.get(key) orelse break;
                } else register_watch = capability == .bool and capability.bool;
                capability = msg;
                for ([_]Str{ "params", "capabilities", "textDocument", "publishDiagnostics", "relatedInformation" }) |key| {
                    if (capability != .object) break;
                    capability = capability.object.get(key) orelse break;
                } else related = capability == .bool and capability.bool;
                try wire.send(a, w, .{ .jsonrpc = "2.0", .id = id, .result = .{ .capabilities = .{
                    .positionEncoding = "utf-16",
                    .textDocumentSync = .{ .openClose = true, .change = 1, .save = true },
                    .completionProvider = .{ .triggerCharacters = .{ ".", "/" } },
                    .signatureHelpProvider = .{ .triggerCharacters = .{ "(", "," } },
                    .hoverProvider = true,
                    .inlayHintProvider = true,
                    .semanticTokensProvider = .{ .legend = .{ .tokenTypes = .{ "type", "enumMember", "function", "variable", "namespace" }, .tokenModifiers = .{"declaration"} }, .full = true },
                    .definitionProvider = true,
                    .typeDefinitionProvider = true,
                    .referencesProvider = true,
                    .documentHighlightProvider = true,
                    .documentSymbolProvider = true,
                    .documentFormattingProvider = true,
                    .renameProvider = .{ .prepareProvider = true },
                    .codeActionProvider = .{ .codeActionKinds = .{ "quickfix", "refactor.extract", "refactor.rewrite", "source.fixAll.flint" } },
                    .workspaceSymbolProvider = true,
                    .callHierarchyProvider = true,
                    .foldingRangeProvider = true,
                } } });
            } else if (state == .fresh) {
                try reject(a, w, id, -32002, "Server not initialized");
            } else if (state == .shutdown or eql(u8, method, "initialize")) {
                try reject(a, w, id, -32600, "Invalid request");
            } else if (eql(u8, method, "shutdown")) {
                state = .shutdown;
                try wire.send(a, w, .{ .jsonrpc = "2.0", .id = id, .result = null });
            } else if (eql(u8, method, "flint/checkStats")) {
                const stats = try checkStats(a, &projects, msg.object.get("params") orelse .null);
                try wire.send(a, w, .{ .jsonrpc = "2.0", .id = id, .result = stats });
            } else if (eql(u8, method, "textDocument/codeAction")) {
                const result = try codeActions(a, &projects, msg.object.get("params") orelse .null);
                try wire.send(a, w, .{ .jsonrpc = "2.0", .id = id, .result = result });
            } else if (eql(u8, method, "textDocument/formatting")) {
                const edits = try formatting(a, &projects, msg.object.get("params") orelse .null);
                try wire.send(a, w, .{ .jsonrpc = "2.0", .id = id, .result = edits });
            } else if (std.meta.stringToEnum(nav.Method, method)) |request| {
                try nav.respond(io, a, w, &projects, id.?, request, msg.object.get("params") orelse .null);
            } else try reject(a, w, id, -32601, "Method not found");
            continue;
        }
        if (eql(u8, method, "exit")) return if (state == .shutdown) 0 else 1;
        if (state != .running) continue;
        if (register_watch and eql(u8, method, "initialized")) {
            register_watch = false;
            try wire.send(a, w, .{ .jsonrpc = "2.0", .id = "watch", .method = "client/registerCapability", .params = .{ .registrations = .{.{
                .id = "flint-project",
                .method = "workspace/didChangeWatchedFiles",
                // check validates C recipe sources, so their creation and removal matter.
                .registerOptions = .{ .watchers = .{ .{ .globPattern = "**/flint.toml" }, .{ .globPattern = "**/src/**/*.fl" }, .{ .globPattern = "**/*.h" }, .{ .globPattern = "**/*.c" } } },
            }} } });
        } else if (eql(u8, method, "workspace/didChangeWatchedFiles")) {
            var it = projects.iterator();
            while (it.next()) |entry| try entry.value_ptr.check(a, w, entry.key_ptr.*, null);
        } else if (std.mem.cutPrefix(u8, method, "textDocument/")) |suffix| {
            const action = std.meta.stringToEnum(Action, suffix) orelse continue;
            const params = std.json.parseFromValueLeaky(Params, a, msg.object.get("params") orelse continue, .{ .ignore_unknown_fields = true }) catch continue;
            try update(io, a, &input.interface, w, &projects, action, params, related);
        }
    }
}
