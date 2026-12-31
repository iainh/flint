//! `flint lint`: rules that report likely mistakes in checked programs.
//! Syntax rules read the parsed project modules. Typed rules read facts the
//! checker records during inference (specialize.LintFacts), once per source
//! body. Lint levels never change which programs `flint check` accepts.
const std = @import("std");
const m = @import("model.zig");
const specialize = @import("specialize.zig");
const Str = m.Str;
const A = std.mem.Allocator;
const fmt = std.fmt.allocPrint;

fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}

pub const Level = enum { allow, warn, deny };

pub const Id = enum { discarded_result, discarded_update, unused_import, wildcard_variant, missing_annotation, unqualified_value_import };

pub const Rule = struct { id: Id, group: Str, default: Level, title: Str, summary: Str };

// Keep in sync with compiler/src/lint.fl and the README rule table.
pub const rules = [_]Rule{
    .{ .id = .discarded_result, .group = "correctness", .default = .warn, .title = "DISCARDED RESULT", .summary = "A statement computes a Result and ignores it, so an Error goes unhandled." },
    .{ .id = .discarded_update, .group = "correctness", .default = .warn, .title = "DISCARDED UPDATE", .summary = "A statement ignores the collection returned by array.set_or_keep or dict.insert." },
    .{ .id = .unused_import, .group = "unused", .default = .warn, .title = "UNUSED IMPORT", .summary = "An import or selective binding has no uses." },
    .{ .id = .wildcard_variant, .group = "pedantic", .default = .allow, .title = "WILDCARD VARIANT", .summary = "A final '_' stands for exactly one remaining constructor." },
    .{ .id = .missing_annotation, .group = "pedantic", .default = .allow, .title = "MISSING ANNOTATION", .summary = "A module function omits a parameter or return type." },
    .{ .id = .unqualified_value_import, .group = "pedantic", .default = .allow, .title = "UNQUALIFIED IMPORT", .summary = "A function or constant is imported without its module qualifier." },
};
pub const groups = [_]Str{ "correctness", "unused", "pedantic" };

pub fn rule(id: Id) Rule {
    return rules[@intFromEnum(id)];
}

pub fn parseLevel(text: Str) ?Level {
    return std.meta.stringToEnum(Level, text);
}

pub const Policy = struct {
    levels: [rules.len]Level = blk: {
        var out: [rules.len]Level = undefined;
        for (rules, &out) |r, *l| l.* = r.default;
        break :blk out;
    },

    pub fn level(p: Policy, id: Id) Level {
        return p.levels[@intFromEnum(id)];
    }

    /// `warnings` changes every rule that currently warns, so
    /// `--deny warnings` never enables an allowed rule.
    pub fn set(p: *Policy, name: Str, to: Level) bool {
        if (eq(name, "warnings")) {
            for (&p.levels) |*l| if (l.* == .warn) {
                l.* = to;
            };
            return true;
        }
        var found = false;
        for (rules, &p.levels) |r, *l| if (eq(r.group, name) or eq(@tagName(r.id), name)) {
            l.* = to;
            found = true;
        };
        return found;
    }

    pub fn isGroup(name: Str) bool {
        if (eq(name, "warnings")) return true;
        for (groups) |g| if (eq(g, name)) return true;
        return false;
    }

    /// Defaults, then manifest groups, then manifest rules. Command-line
    /// overrides follow in argument order.
    pub fn fromManifest(d: *m.Diagnostic, settings: anytype) !Policy {
        var p: Policy = .{};
        for ([_]bool{ true, false }) |group_pass| for (settings) |s| {
            if (isGroup(s.key) != group_pass) continue;
            const to = parseLevel(s.value) orelse return d.failWith(s.loc, "invalid_lint_config", "Use \"allow\", \"warn\" or \"deny\".", "invalid lint level '{s}' for '{s}'", .{ s.value, s.key });
            if (!p.set(s.key, to)) return d.failWith(s.loc, "invalid_lint_config", try known(d.allocator), "unknown lint rule or group '{s}'", .{s.key});
        };
        return p;
    }

    pub fn known(a: A) !Str {
        var names: std.ArrayList(Str) = .empty;
        for (groups) |g| try names.append(a, g);
        try names.append(a, "warnings");
        for (rules) |r| try names.append(a, @tagName(r.id));
        return fmt(a, "Known groups and rules: {s}.", .{try std.mem.join(a, ", ", names.items)});
    }
};

pub const File = struct { path: Str, text: Str };
/// Replace bytes [start, end) of the file with text.
pub const Edit = struct { start: usize, end: usize, text: Str };
pub const Finding = struct {
    id: Id,
    level: Level = .warn,
    path: Str,
    line: u32,
    column: u32,
    end_line: u32,
    end_column: u32,
    message: Str,
    hint: Str,
    fix: ?Edit = null,

    fn less(_: void, x: Finding, y: Finding) bool {
        const order = std.mem.order(u8, x.path, y.path);
        if (order != .eq) return order == .lt;
        if (x.line != y.line) return x.line < y.line;
        if (x.column != y.column) return x.column < y.column;
        return std.mem.order(u8, @tagName(x.id), @tagName(y.id)) == .lt;
    }
};

/// Session.compile fills one collector per request: the syntax pass after
/// parsing and the facts during inference. `checked` means the whole check
/// succeeded, so the typed facts are complete.
pub const Collector = struct {
    policy: Policy = .{},
    facts: specialize.LintFacts = .{},
    files: []const File = &.{},
    syntax: std.ArrayList(Finding) = .empty,
    checked: bool = false,

    pub fn reset(c: *Collector) void {
        c.* = .{ .policy = c.policy };
    }

    fn text(c: *const Collector, path: Str) ?Str {
        for (c.files) |f| if (eq(f.path, path)) return f.text;
        return null;
    }

    fn add(c: *Collector, a: A, out: *std.ArrayList(Finding), id: Id, loc: m.Loc, end: ?usize, message: Str, hint: Str, fix: ?Edit) !void {
        const source = c.text(loc.path) orelse return;
        const start = offsetOf(source, loc.line, loc.column) orelse return;
        const stop = end orelse identEnd(source, start);
        const last = positionOf(source, @max(stop, start));
        try out.append(a, .{ .id = id, .path = loc.path, .line = loc.line, .column = loc.column, .end_line = last.line, .end_column = last.column, .message = message, .hint = hint, .fix = fix });
    }

    /// Syntax rules on parsed project modules, before name resolution.
    pub fn collectSyntax(c: *Collector, a: A, modules: []const m.Module) !void {
        for (modules) |mod| {
            if (!std.mem.startsWith(u8, mod.path, "src/")) continue;
            const source = c.text(mod.path) orelse continue;
            var uses = Uses{ .a = a };
            try uses.module(mod);
            for (mod.imports) |imp| {
                const q = imp.qualifier();
                const qualified = if (q) |name| uses.qualifiers.contains(name) else false;
                var any = qualified;
                for (imp.members) |item| any = any or uses.member(item);
                if (!any and (q != null or imp.members.len != 0)) {
                    const range = importRange(source, imp.loc);
                    try c.add(a, &c.syntax, .unused_import, range.loc, range.end, try fmt(a, "'{s}' is imported but never used", .{imp.name}), "Remove the import.", range.fix);
                    continue;
                }
                for (imp.members) |item| {
                    if (uses.member(item)) continue;
                    try c.add(a, &c.syntax, .unused_import, item.loc, null, try fmt(a, "'{s}' is imported from '{s}' but never used", .{ item.alias, imp.name }), "Remove it from the import list.", null);
                }
                for (imp.members) |item| {
                    if (item.is_type or std.ascii.isUpper(item.name[0])) continue;
                    const prefix = q orelse std.fs.path.basename(imp.name);
                    try c.add(a, &c.syntax, .unqualified_value_import, item.loc, null, try fmt(a, "'{s}' is imported from '{s}' without its module qualifier", .{ item.alias, imp.name }), try fmt(a, "Call it as '{s}.{s}' and remove it from the import list.", .{ prefix, item.name }), null);
                }
            }
            for (mod.functions) |f| {
                if (f.constant) continue;
                for (f.params) |p| if (p.ty == null)
                    try c.add(a, &c.syntax, .missing_annotation, p.loc, null, try fmt(a, "parameter '{s}' of '{s}' has no type annotation", .{ p.name, f.name }), "Annotate the parameter with its type.", null);
                if (f.result == null)
                    try c.add(a, &c.syntax, .missing_annotation, f.loc, null, try fmt(a, "'{s}' has no return type annotation", .{f.name}), "Annotate the function with its return type.", null);
            }
        }
    }

    /// Every finding the policy enables, sorted by path, position and ID.
    pub fn finish(c: *Collector, a: A) ![]Finding {
        var out: std.ArrayList(Finding) = .empty;
        try out.appendSlice(a, c.syntax.items);
        if (c.checked) try c.typed(a, &out);
        var kept: std.ArrayList(Finding) = .empty;
        for (out.items) |f| {
            var item = f;
            item.level = c.policy.level(f.id);
            if (item.level == .allow) continue;
            try kept.append(a, item);
        }
        std.mem.sort(Finding, kept.items, {}, Finding.less);
        // Report each source occurrence once.
        var unique: std.ArrayList(Finding) = .empty;
        for (kept.items) |f| {
            if (unique.getLastOrNull()) |prev| if (prev.id == f.id and prev.line == f.line and prev.column == f.column and eq(prev.path, f.path)) continue;
            try unique.append(a, f);
        }
        return unique.items;
    }

    fn typed(c: *Collector, a: A, out: *std.ArrayList(Finding)) !void {
        for (c.facts.discarded.items) |fact| {
            const source = c.text(fact.loc.path) orelse continue;
            const start = offsetOf(source, fact.loc.line, fact.loc.column) orelse continue;
            const end = exprEnd(source, start);
            if (fact.result) {
                try c.add(a, out, .discarded_result, fact.loc, end, "this Result is discarded, so an Error is silently ignored", "Use a case expression to handle both Ok(value) and Error(reason), return the Result to the caller, or write 'let _ =' to discard it on purpose.", null);
            } else {
                try c.add(a, out, .discarded_update, fact.loc, end, try fmt(a, "'{s}' returns the updated collection, but this statement discards it", .{fact.update}), "Bind the result with 'let' and use it in place of the original collection.", null);
            }
        }
        for (c.facts.wildcards.items) |fact| {
            var pattern: Str = fact.constructor;
            if (fact.fields != 0) {
                var holes: std.ArrayList(u8) = .empty;
                for (0..fact.fields) |i| try holes.appendSlice(a, if (i == 0) "_" else ", _");
                pattern = try fmt(a, "{s}({s})", .{ fact.constructor, holes.items });
            }
            try c.add(a, out, .wildcard_variant, fact.loc, null, try fmt(a, "'_' matches only the remaining '{s}' constructor '{s}'", .{ fact.type_name, fact.constructor }), try fmt(a, "Replace '_' with '{s}' so a new '{s}' constructor is reported as a missing case.", .{ pattern, fact.type_name }), null);
        }
        // Attach inferred annotations to the syntax findings they answer.
        for (c.facts.signatures.items) |sig| {
            const source = c.text(sig.loc.path) orelse continue;
            for (out.items) |*f| {
                if (f.id != .missing_annotation or !eq(f.path, sig.loc.path)) continue;
                const at = offsetOf(source, f.line, f.column) orelse continue;
                if (f.line == sig.loc.line and f.column == sig.loc.column) {
                    const ty = sig.result orelse continue;
                    const close = signatureEnd(source, at) orelse continue;
                    f.hint = try fmt(a, "Add the inferred return type '-> {s}'.", .{ty});
                    f.fix = .{ .start = close, .end = close, .text = try fmt(a, " -> {s}", .{ty}) };
                    continue;
                }
                for (sig.params) |p| {
                    if (p.loc.line != f.line or p.loc.column != f.column) continue;
                    const ty = p.ty orelse break;
                    const end = identEnd(source, at);
                    f.hint = try fmt(a, "Add the inferred type ': {s}'.", .{ty});
                    f.fix = .{ .start = end, .end = end, .text = try fmt(a, ": {s}", .{ty}) };
                }
            }
        }
    }
};

// Imports reachable from the module's own declarations. A local binding
// shadows an unqualified import and turns `x.y` into a field selection.
const Uses = struct {
    a: A,
    qualifiers: std.StringHashMapUnmanaged(void) = .empty,
    values: std.StringHashMapUnmanaged(void) = .empty,
    types: std.StringHashMapUnmanaged(void) = .empty,
    locals: std.ArrayList(Str) = .empty,

    fn member(u: *Uses, item: m.Import.Member) bool {
        return (if (item.is_type) u.types else u.values).contains(item.alias);
    }

    fn local(u: *Uses, text: Str) bool {
        for (u.locals.items) |n| if (eq(n, text)) return true;
        return false;
    }

    fn name(u: *Uses, n: Str) !void {
        // Compiler-generated names such as access$, echo$ and bits$.read_int.
        if (n.len == 0 or n[0] == '0' or std.mem.findScalar(u8, n, '$') != null) return;
        if (std.mem.findScalar(u8, n, '.')) |dot| {
            if (!u.local(n[0..dot])) try u.qualifiers.put(u.a, n[0..dot], {});
        } else if (!u.local(n)) try u.values.put(u.a, n, {});
    }

    fn typeRef(u: *Uses, r: m.TypeRef) !void {
        if (std.mem.findScalar(u8, r.name, '.')) |dot| {
            try u.qualifiers.put(u.a, r.name[0..dot], {});
        } else try u.types.put(u.a, r.name, {});
        for (r.args) |arg| try u.typeRef(arg);
    }

    fn module(u: *Uses, mod: m.Module) !void {
        for (mod.types) |t| {
            if (t.alias) |r| try u.typeRef(r);
            for (t.variants) |v| for (v.fields) |f| try u.typeRef(f);
        }
        for (mod.functions) |f| try u.function(f.params, f.result, f.body);
    }

    fn function(u: *Uses, params: []const m.Param, result: ?m.TypeRef, body: *const m.Expr) anyerror!void {
        const base = u.locals.items.len;
        defer u.locals.shrinkRetainingCapacity(base);
        for (params) |p| {
            if (p.ty) |r| try u.typeRef(r);
            try u.locals.append(u.a, p.name);
        }
        if (result) |r| try u.typeRef(r);
        try u.expr(body);
    }

    fn pattern(u: *Uses, p: m.Pattern) anyerror!void {
        switch (p.data) {
            .name => |n| if (std.ascii.isUpper(n[0]) or std.mem.findScalar(u8, n, '.') != null) try u.name(n) else try u.locals.append(u.a, n),
            .constructor => |k| {
                try u.name(k.name);
                if (k.bit_size) |size| try u.expr(size);
                for (k.args) |arg| try u.pattern(arg);
            },
            else => {},
        }
    }

    fn expr(u: *Uses, e: *const m.Expr) anyerror!void {
        switch (e.data) {
            .int, .float, .string => {},
            .name => |n| try u.name(n),
            .call => |k| {
                try u.name(k.name);
                if (k.failure_result) |r| try u.typeRef(r);
                for (k.args) |arg| try u.expr(arg);
            },
            .neg, .unsafe_block => |x| try u.expr(x),
            .binary => |x| {
                try u.expr(x.lhs);
                try u.expr(x.rhs);
            },
            .lambda => |f| try u.function(f.params, f.result, f.body),
            .block => |stmts| {
                const base = u.locals.items.len;
                defer u.locals.shrinkRetainingCapacity(base);
                for (stmts) |s| {
                    try u.expr(s.value);
                    if (s.ty) |r| try u.typeRef(r);
                    if (s.binding) |n| try u.locals.append(u.a, n);
                }
            },
            .match => |x| {
                try u.expr(x.value);
                for (x.arms, 0..) |arm, i| {
                    const base = u.locals.items.len;
                    defer u.locals.shrinkRetainingCapacity(base);
                    try u.pattern(arm.pattern);
                    // Alternatives share one body.
                    if (i + 1 < x.arms.len and x.arms[i + 1].body == arm.body) continue;
                    try u.expr(arm.body);
                }
            },
        }
    }
};

/// Byte offset of a 1-based line and scalar column.
pub fn offsetOf(text: Str, line: u32, column: u32) ?usize {
    var pos: usize = 0;
    var row: u32 = 1;
    while (row < line) : (row += 1) pos = (std.mem.findScalarPos(u8, text, pos, '\n') orelse return null) + 1;
    var col: u32 = 1;
    while (col < column) : (col += 1) {
        if (pos >= text.len or text[pos] == '\n') return null;
        pos += std.unicode.utf8ByteSequenceLength(text[pos]) catch 1;
    }
    return pos;
}

pub const Position = struct { line: u32, column: u32 };

/// 1-based line and scalar column of a byte offset.
pub fn positionOf(text: Str, offset: usize) Position {
    var p = Position{ .line = 1, .column = 1 };
    var i: usize = 0;
    while (i < offset and i < text.len) {
        if (text[i] == '\n') {
            p.line += 1;
            p.column = 1;
            i += 1;
        } else {
            p.column += 1;
            i += std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        }
    }
    return p;
}

/// 0-based line and UTF-16 character of a byte offset, as LSP expects.
pub fn utf16At(text: Str, offset: usize) struct { line: u32, character: u32 } {
    var line: u32 = 0;
    var character: u32 = 0;
    var i: usize = 0;
    while (i < offset and i < text.len) {
        if (text[i] == '\n') {
            line += 1;
            character = 0;
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        character += if (n == 4) 2 else 1;
        i += n;
    }
    return .{ .line = line, .character = character };
}

fn identEnd(text: Str, start: usize) usize {
    var i = start;
    while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) i += 1;
    return if (i == start) @min(start + 1, text.len) else i;
}

fn skipString(text: Str, start: usize) usize {
    var i = start + 1;
    while (i < text.len and text[i] != '"') : (i += 1) {
        if (text[i] == '\\') i += 1;
    }
    return @min(i + 1, text.len);
}

/// End of the expression statement starting at `start`: the first newline
/// outside brackets that doesn't continue a pipeline, or the closing brace
/// of the enclosing block. Trailing comments and spaces are excluded.
pub fn exprEnd(text: Str, start: usize) usize {
    var i = start;
    var depth: usize = 0;
    var end = start;
    while (i < text.len) {
        const ch = text[i];
        if (ch == '"') {
            i = skipString(text, i);
            end = i;
            continue;
        }
        if (ch == '/' and i + 1 < text.len and text[i + 1] == '/') {
            while (i < text.len and text[i] != '\n') i += 1;
            continue;
        }
        if (ch == '\n') {
            if (depth == 0) {
                const rest = std.mem.trimStart(u8, text[i + 1 ..], " \t\r");
                if (!std.mem.startsWith(u8, rest, "|>")) break;
            }
            i += 1;
            continue;
        }
        // A completed call or block followed by another operand on the
        // same line starts the next statement, as in `{ f(x) Nil }`.
        if ((ch == ' ' or ch == '\t') and depth == 0 and end > start and std.mem.findScalar(u8, ")]}\"", text[end - 1]) != null) {
            const rest = std.mem.trimStart(u8, text[i..], " \t");
            if (rest.len != 0 and (std.ascii.isAlphanumeric(rest[0]) or std.mem.findScalar(u8, "_\"#[", rest[0]) != null)) break;
        }
        if (std.mem.findScalar(u8, "([{", ch) != null) depth += 1;
        if (std.mem.findScalar(u8, ")]}", ch) != null) {
            if (depth == 0) break;
            depth -= 1;
        }
        i += 1;
        if (ch != ' ' and ch != '\t' and ch != '\r') end = i;
    }
    return end;
}

// The closing parenthesis of a function's parameter list, from its name.
fn signatureEnd(text: Str, start: usize) ?usize {
    var i = std.mem.findScalarPos(u8, text, start, '(') orelse return null;
    var depth: usize = 0;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '"' => i = skipString(text, i) - 1,
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) return i + 1;
            },
            '{' => return null,
            else => {},
        }
    }
    return null;
}

// The whole `import` statement. Remove its line only when nothing else
// shares the line and it has no comment the edit would lose.
fn importRange(text: Str, loc: m.Loc) struct { loc: m.Loc, end: ?usize, fix: ?Edit } {
    const at = offsetOf(text, loc.line, loc.column) orelse return .{ .loc = loc, .end = null, .fix = null };
    const line_start = if (std.mem.findScalarLast(u8, text[0..at], '\n')) |nl| nl + 1 else 0;
    const keyword = std.mem.findLast(u8, text[line_start..at], "import") orelse return .{ .loc = loc, .end = null, .fix = null };
    var start_loc = loc;
    start_loc.column = positionOf(text, line_start + keyword).column;
    var i = at;
    while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_' or text[i] == '/')) i += 1;
    if (std.mem.startsWith(u8, text[i..], ".{")) {
        i = (std.mem.findScalarPos(u8, text, i, '}') orelse return .{ .loc = start_loc, .end = null, .fix = null }) + 1;
    }
    const after_alias = std.mem.trimStart(u8, text[i..], " \t");
    if (std.mem.startsWith(u8, after_alias, "as ")) {
        i = text.len - after_alias.len + 3;
        while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
        i = identEnd(text, i);
    }
    const end = i;
    const line_end = std.mem.findScalarPos(u8, text, end, '\n') orelse text.len;
    const prefix = std.mem.trim(u8, text[line_start .. line_start + keyword], " \t");
    const suffix = std.mem.trim(u8, text[end..line_end], " \t\r");
    const single_line = std.mem.findScalar(u8, text[at..end], '\n') == null;
    const fix: ?Edit = if (prefix.len == 0 and suffix.len == 0 and single_line)
        .{ .start = line_start, .end = @min(line_end + 1, text.len), .text = "" }
    else
        null;
    return .{ .loc = start_loc, .end = end, .fix = fix };
}

/// Apply non-overlapping edits in order. Later edits that overlap an
/// earlier one are skipped and returned in `skipped`.
pub fn apply(a: A, text: Str, edits: []const Edit) !struct { text: Str, applied: usize } {
    const sorted = try a.dupe(Edit, edits);
    std.mem.sort(Edit, sorted, {}, struct {
        fn less(_: void, x: Edit, y: Edit) bool {
            return x.start < y.start or (x.start == y.start and x.end < y.end);
        }
    }.less);
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    var applied: usize = 0;
    for (sorted) |e| {
        if (e.start < pos or e.end < e.start or e.end > text.len) continue;
        try out.appendSlice(a, text[pos..e.start]);
        try out.appendSlice(a, e.text);
        pos = e.end;
        applied += 1;
    }
    try out.appendSlice(a, text[pos..]);
    return .{ .text = out.items, .applied = applied };
}

test "policy applies groups before rules and never enables allowed rules for warnings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d = m.Diagnostic{ .allocator = arena.allocator() };
    const S = struct { loc: m.Loc, key: Str, value: Str };
    const loc = m.Loc{ .path = "flint.toml", .line = 3, .column = 1 };
    var p = try Policy.fromManifest(&d, &[_]S{ .{ .loc = loc, .key = "missing_annotation", .value = "deny" }, .{ .loc = loc, .key = "pedantic", .value = "warn" } });
    try std.testing.expectEqual(.deny, p.level(.missing_annotation));
    try std.testing.expectEqual(.warn, p.level(.wildcard_variant));
    p = .{};
    _ = p.set("warnings", .deny);
    try std.testing.expectEqual(.deny, p.level(.discarded_result));
    try std.testing.expectEqual(.allow, p.level(.wildcard_variant));
    try std.testing.expectError(error.InvalidProgram, Policy.fromManifest(&d, &[_]S{.{ .loc = loc, .key = "nope", .value = "warn" }}));
    try std.testing.expectError(error.InvalidProgram, Policy.fromManifest(&d, &[_]S{.{ .loc = loc, .key = "pedantic", .value = "loud" }}));
}
