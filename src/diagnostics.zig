//! Shared structured diagnostic model, lazy source-span recovery, and CLI/JSON/LSP
//! formatting. All classification, token scanning, and rendering run only on the
//! error or warning path so valid builds incur zero allocation or node-size cost.
const std = @import("std");
const m = @import("model.zig");
const Str = m.Str;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const find = std.mem.find;
const startsWith = std.mem.startsWith;

extern "c" fn isatty(fd: c_int) c_int;

pub const Severity = enum { @"error", warning };
pub const Format = enum { human, compact, json };
pub const Color = enum { auto, always, never };

pub const Info = struct {
    code: Str,
    title: Str,
    hint: Str = "",
};

pub const Label = struct {
    path: Str,
    line: u32,
    column: u32,
    length: u32 = 0,
    message: Str,
};

pub const SourceFile = struct {
    path: Str,
    text: Str,
};

pub const Entry = struct {
    code: Str = "",
    title: Str = "",
    severity: Severity = .@"error",
    path: Str = "",
    line: u32 = 0,
    column: u32 = 0,
    length: u32 = 0,
    message: Str = "",
    hint: Str = "",
    labels: []const Label = &.{},
    deprecated: bool = false,
};

pub const SourceSpan = struct {
    line_text: Str = "",
    line_found: bool = false,
    line_index: u32 = 0,
    scalar_len: u32 = 0,
    display_col: u32 = 0,
    display_width: u32 = 1,
    utf16_start: u32 = 0,
    utf16_end: u32 = 0,
};

pub fn parseFormat(text: Str) ?Format {
    if (eql(u8, text, "human")) return .human;
    if (eql(u8, text, "compact")) return .compact;
    if (eql(u8, text, "json")) return .json;
    return null;
}

pub fn parseColor(text: Str) ?Color {
    if (eql(u8, text, "auto")) return .auto;
    if (eql(u8, text, "always")) return .always;
    if (eql(u8, text, "never")) return .never;
    return null;
}

pub fn shouldColor(mode: Color) bool {
    return switch (mode) {
        .always => true,
        .never => false,
        .auto => blk: {
            if (isatty(2) == 0) break :blk false;
            if (std.c.getenv("NO_COLOR")) |val| if (val[0] != 0) break :blk false;
            if (std.c.getenv("TERM")) |val| if (eql(u8, std.mem.span(val), "dumb")) break :blk false;
            break :blk true;
        },
    };
}

fn contains(haystack: Str, needle: Str) bool {
    return find(u8, haystack, needle) != null;
}

pub fn titleFor(code: Str, severity: Severity) Str {
    if (eql(u8, code, "deprecated")) return "DEPRECATED";
    if (eql(u8, code, "todo_warning")) return "TODO";
    if (eql(u8, code, "warning")) return "WARNING";
    if (eql(u8, code, "native_only_in_worker")) return "WORKER PLACEMENT";
    if (eql(u8, code, "suspend_in_no_suspend")) return "SUSPENSION";
    if (eql(u8, code, "borrowed_escape")) return "BORROW ESCAPE";
    if (eql(u8, code, "unshareable_worker_data")) return "WORKER DATA";
    if (eql(u8, code, "task_right_error")) return "TASK RIGHTS";
    if (eql(u8, code, "c_export_error")) return "C EXPORT";
    if (eql(u8, code, "c_import_error")) return "C IMPORT";
    if (eql(u8, code, "type_mismatch")) return "TYPE MISMATCH";
    if (eql(u8, code, "non_exhaustive_case")) return "MISSING PATTERNS";
    if (eql(u8, code, "unreachable_arm")) return "UNREACHABLE ARM";
    if (eql(u8, code, "invalid_guard")) return "CASE GUARD";
    if (eql(u8, code, "false_assertion")) return "FALSE ASSERTION";
    if (eql(u8, code, "inconsistent_bindings")) return "INCONSISTENT BINDINGS";
    if (eql(u8, code, "duplicate_declaration")) return "DUPLICATE DECLARATION";
    if (eql(u8, code, "duplicate_type")) return "DUPLICATE TYPE";
    if (eql(u8, code, "duplicate_name")) return "DUPLICATE NAME";
    if (eql(u8, code, "import_cycle")) return "IMPORT CYCLE";
    if (eql(u8, code, "unknown_module")) return "UNKNOWN MODULE";
    if (eql(u8, code, "unknown_type")) return "UNKNOWN TYPE";
    if (eql(u8, code, "field_error")) return "RECORD ERROR";
    if (eql(u8, code, "argument_mismatch")) return "ARGUMENT MISMATCH";
    if (eql(u8, code, "private_access")) return "PRIVATE ACCESS";
    if (eql(u8, code, "unknown_name")) return "UNKNOWN NAME";
    if (eql(u8, code, "constant_error")) return "CONSTANT ERROR";
    if (eql(u8, code, "missing_main")) return "MISSING MAIN";
    if (eql(u8, code, "syntax_error")) return "SYNTAX ERROR";
    return if (severity == .warning) "WARNING" else "ERROR";
}

pub fn classify(reason: Str, severity: Severity, deprecated: bool) Info {
    if (severity == .warning) {
        if (deprecated) return .{ .code = "deprecated", .title = "DEPRECATED" };
        if (contains(reason, "todo")) return .{ .code = "todo_warning", .title = "TODO" };
        return .{ .code = "warning", .title = "WARNING" };
    }
    if (contains(reason, "requires @native_only placement") or
        contains(reason, "cannot erase @native_only placement") or
        contains(reason, "native-only callback") or
        contains(reason, "worker-safe"))
        return .{
            .code = "native_only_in_worker",
            .title = "WORKER PLACEMENT",
            .hint = "Run native-only work on the caller before starting the worker, then pass the result.",
        };
    if (contains(reason, "may suspend in a @no_suspend context"))
        return .{
            .code = "suspend_in_no_suspend",
            .title = "SUSPENSION",
            .hint = "A @no_suspend callback cannot wait. Move the suspending call outside the callback.",
        };
    if (contains(reason, "borrowed or @noescape value") or contains(reason, "scoped callback must @borrow"))
        return .{
            .code = "borrowed_escape",
            .title = "BORROW ESCAPE",
            .hint = "The value is valid only during this call. Do not store it or return it in a closure.",
        };
    if (contains(reason, "must be shareable") or contains(reason, "proven shareable captures"))
        return .{
            .code = "unshareable_worker_data",
            .title = "WORKER DATA",
            .hint = "Pass immutable data with shareable fields. Keep native handles and unverified callbacks on the caller.",
        };
    if (contains(reason, "task handle") or contains(reason, "task right") or
        contains(reason, "task.start") or contains(reason, "task.scope") or
        contains(reason, "flint/task") or contains(reason, "opaque task constructor"))
        return .{ .code = "task_right_error", .title = "TASK RIGHTS" };
    if (contains(reason, "C export") or contains(reason, "C context") or
        contains(reason, "managed C") or contains(reason, "@export(c") or
        contains(reason, "reserved host runtime symbol"))
        return .{ .code = "c_export_error", .title = "C EXPORT" };
    if (contains(reason, "raw C imports") or contains(reason, "C header") or
        contains(reason, "C dependency") or contains(reason, "C module") or
        contains(reason, "external libraries"))
        return .{ .code = "c_import_error", .title = "C IMPORT" };
    if (contains(reason, "type mismatch") or contains(reason, "infinite type") or
        contains(reason, "cannot infer") or contains(reason, "unresolved closure type") or
        contains(reason, "type inference too deep") or contains(reason, "expanding recursive type") or
        contains(reason, "cyclic type alias") or contains(reason, "type alias expansion too deep") or
        contains(reason, "wrong number of type arguments") or contains(reason, "takes no type arguments") or
        contains(reason, "unbound type variable") or contains(reason, "Result requires two type arguments") or
        contains(reason, "equality is not defined") or contains(reason, "equality schema"))
        return .{ .code = "type_mismatch", .title = "TYPE MISMATCH", .hint = typeHint(reason) };
    if (contains(reason, "non-exhaustive case"))
        return .{ .code = "non_exhaustive_case", .title = "MISSING PATTERNS", .hint = "Add arms for the missing patterns, or a catch-all '_' arm." };
    if (contains(reason, "unreachable case arm"))
        return .{ .code = "unreachable_arm", .title = "UNREACHABLE ARM" };
    if (contains(reason, "case guard") and !startsWith(u8, reason, "unexpected "))
        return .{ .code = "invalid_guard", .title = "CASE GUARD" };
    if (contains(reason, "assertion is always false") or contains(reason, "assertion pattern can never match"))
        return .{ .code = "false_assertion", .title = "FALSE ASSERTION" };
    if (contains(reason, "inconsistent alternative bindings"))
        return .{ .code = "inconsistent_bindings", .title = "INCONSISTENT BINDINGS" };
    if (contains(reason, "duplicate declaration") or contains(reason, "duplicate binding"))
        return .{ .code = "duplicate_declaration", .title = "DUPLICATE DECLARATION" };
    if (contains(reason, "duplicate type"))
        return .{ .code = "duplicate_type", .title = "DUPLICATE TYPE" };
    if (contains(reason, "duplicate "))
        return .{ .code = "duplicate_name", .title = "DUPLICATE NAME" };
    if (contains(reason, "import cycle"))
        return .{ .code = "import_cycle", .title = "IMPORT CYCLE" };
    if (contains(reason, "unknown module"))
        return .{ .code = "unknown_module", .title = "UNKNOWN MODULE" };
    if (contains(reason, "unknown type"))
        return .{ .code = "unknown_type", .title = "UNKNOWN TYPE" };
    if (contains(reason, "unknown field") or contains(reason, "not common to all variants") or
        contains(reason, "record update") or contains(reason, "tuple index") or
        contains(reason, "expected a tuple"))
        return .{ .code = "field_error", .title = "RECORD ERROR" };
    if (contains(reason, "unknown label") or contains(reason, "missing argument") or
        contains(reason, "too many arguments") or contains(reason, "unexpected argument") or
        contains(reason, "expects ") or contains(reason, "wrong number of fields") or
        contains(reason, "labelled arguments") or contains(reason, "positional field after labelled") or
        contains(reason, "positional argument after labelled") or contains(reason, "rest pattern"))
        return .{ .code = "argument_mismatch", .title = "ARGUMENT MISMATCH", .hint = argumentHint(reason) };
    if (contains(reason, "private "))
        return .{ .code = "private_access", .title = "PRIVATE ACCESS" };
    if (contains(reason, "unknown name") or contains(reason, "unknown variable") or
        contains(reason, "unknown function") or contains(reason, "unknown declaration") or
        contains(reason, "is not callable") or contains(reason, "expected a constructor") or
        contains(reason, "expected a function"))
        return .{ .code = "unknown_name", .title = "UNKNOWN NAME" };
    if (contains(reason, "cyclic constant") or contains(reason, "constant"))
        return .{ .code = "constant_error", .title = "CONSTANT ERROR" };
    if (contains(reason, "missing main") or contains(reason, "missing pub fn main") or
        contains(reason, "expected pub fn main"))
        return .{ .code = "missing_main", .title = "MISSING MAIN" };
    if (contains(reason, "expected ") or contains(reason, "unexpected ") or
        contains(reason, "unterminated ") or contains(reason, "invalid ") or
        contains(reason, "nesting too deep") or contains(reason, "out of range") or
        contains(reason, "not valid UTF-8") or contains(reason, "bit array") or
        contains(reason, "variant names") or contains(reason, "function names") or
        contains(reason, "opaque types") or contains(reason, "type aliases") or
        contains(reason, "@internal") or contains(reason, "at most 64") or
        contains(reason, "a type needs") or contains(reason, "already deprecated") or
        contains(reason, "unused type parameter") or contains(reason, "missing "))
        return .{ .code = "syntax_error", .title = "SYNTAX ERROR" };
    return .{ .code = "compiler_error", .title = "ERROR" };
}

const TypeMismatch = struct {
    context: Str,
    expected: Str,
    actual: Str,
    rigid: bool = false,
    arity: bool = false,
};

fn trimTypeSuffix(raw: Str) Str {
    var s = raw;
    if (find(u8, s, "; local '")) |i| s = s[0..i];
    if (std.mem.endsWith(u8, s, " (rigid type variable)")) s = s[0 .. s.len - " (rigid type variable)".len];
    if (std.mem.endsWith(u8, s, " (different arity)")) s = s[0 .. s.len - " (different arity)".len];
    if (find(u8, s, " (arity ")) |i| {
        if (std.mem.endsWith(u8, s, ")")) s = s[0..i];
    }
    return s;
}

fn parseTypeMismatch(reason: Str) ?TypeMismatch {
    if (!startsWith(u8, reason, "type mismatch")) return null;
    var rest = reason["type mismatch".len..];
    var context: Str = "";
    if (startsWith(u8, rest, " in ")) {
        const marker = find(u8, rest, ": expected ") orelse return null;
        context = rest[" in ".len..marker];
        rest = rest[marker + ": expected ".len ..];
    } else if (startsWith(u8, rest, ": expected ")) {
        rest = rest[": expected ".len..];
    } else {
        return null;
    }
    const split = find(u8, rest, ", got ") orelse return null;
    const raw_exp = rest[0..split];
    const raw_act = rest[split + ", got ".len ..];
    return .{
        .context = context,
        .expected = trimTypeSuffix(raw_exp),
        .actual = trimTypeSuffix(raw_act),
        .rigid = contains(reason, "(rigid type variable)"),
        .arity = contains(reason, "(arity ") or contains(reason, "(different arity)"),
    };
}

fn unwrapResultOk(t: Str) ?Str {
    if (!startsWith(u8, t, "Result(") or !std.mem.endsWith(u8, t, ")")) return null;
    const inner = t["Result(".len .. t.len - 1];
    var depth: usize = 0;
    for (inner, 0..) |ch, i| {
        if (ch == '(') depth += 1 else if (ch == ')') {
            if (depth == 0) return null;
            depth -= 1;
        } else if (ch == ',' and depth == 0) {
            return std.mem.trim(u8, inner[0..i], " ");
        }
    }
    return null;
}

fn unwrapOptionInner(t: Str) ?Str {
    const prefix: Str = if (startsWith(u8, t, "Option("))
        "Option("
    else if (startsWith(u8, t, "flint/option.Option("))
        "flint/option.Option("
    else
        return null;
    if (!std.mem.endsWith(u8, t, ")")) return null;
    return std.mem.trim(u8, t[prefix.len .. t.len - 1], " ");
}

fn unwrapZeroArgFn(t: Str) ?Str {
    if (!startsWith(u8, t, "fn() -> ")) return null;
    return t["fn() -> ".len..];
}

fn argumentHint(reason: Str) Str {
    if (contains(reason, "positional field after labelled") or contains(reason, "positional argument after labelled"))
        return "Put all positional arguments before any labelled arguments (label: value).";
    if (contains(reason, "unknown label"))
        return "Check the parameter labels in the function or constructor definition.";
    if (contains(reason, "has no labelled arguments"))
        return "Pass arguments positionally without 'label:' prefixes.";
    return "";
}

fn typeHint(reason: Str) Str {
    const tm = parseTypeMismatch(reason) orelse return "";
    if (tm.rigid)
        return "A type parameter annotated in a function signature is rigid and cannot be specialized to a concrete type inside its body.";
    if (tm.arity)
        return "Change the function's parameter list to match the expected number of arguments.";
    if (eql(u8, tm.expected, "Int") and eql(u8, tm.actual, "Float")) {
        if (eql(u8, tm.context, "'+' expression")) return "Use '+.' for Float addition, or convert with float.truncate or float.round.";
        if (eql(u8, tm.context, "'-' expression")) return "Use '-.' for Float subtraction, or convert with float.truncate or float.round.";
        if (eql(u8, tm.context, "'*' expression")) return "Use '*.' for Float multiplication, or convert with float.truncate or float.round.";
        if (eql(u8, tm.context, "'/' expression")) return "Use '/.' for Float division, or convert with float.truncate or float.round.";
        if (eql(u8, tm.context, "'<' expression")) return "Use '<.' for Float comparisons, or convert with float.truncate or float.round.";
        if (eql(u8, tm.context, "'<=' expression")) return "Use '<=.' for Float comparisons, or convert with float.truncate or float.round.";
        if (eql(u8, tm.context, "'>' expression")) return "Use '>.' for Float comparisons, or convert with float.truncate or float.round.";
        if (eql(u8, tm.context, "'>=' expression")) return "Use '>=.' for Float comparisons, or convert with float.truncate or float.round.";
        return "Flint does not implicitly convert between Int and Float. Use float.truncate or float.round to convert to Int.";
    }
    if (eql(u8, tm.expected, "Float") and eql(u8, tm.actual, "Int")) {
        if (eql(u8, tm.context, "'+.' expression")) return "Use '+' for Int addition, or convert with int.to_float.";
        if (eql(u8, tm.context, "'-.' expression")) return "Use '-' for Int subtraction, or convert with int.to_float.";
        if (eql(u8, tm.context, "'*.' expression")) return "Use '*' for Int multiplication, or convert with int.to_float.";
        if (eql(u8, tm.context, "'/.' expression")) return "Use '/' for Int division, or convert with int.to_float.";
        if (eql(u8, tm.context, "'<.' expression")) return "Use '<' for Int comparisons, or convert with int.to_float.";
        if (eql(u8, tm.context, "'<=.' expression")) return "Use '<=' for Int comparisons, or convert with int.to_float.";
        if (eql(u8, tm.context, "'>.' expression")) return "Use '>' for Int comparisons, or convert with int.to_float.";
        if (eql(u8, tm.context, "'>=.' expression")) return "Use '>=' for Int comparisons, or convert with int.to_float.";
        return "Flint does not implicitly convert between Int and Float. Use int.to_float to convert to Float.";
    }
    if (eql(u8, tm.context, "'+' expression") and eql(u8, tm.expected, "Int") and eql(u8, tm.actual, "String"))
        return "Use '<>' to concatenate String values instead of '+'.";
    if (unwrapZeroArgFn(tm.actual)) |ret| {
        if (eql(u8, ret, tm.expected)) return "This is a function value, not its result. Add '()' to call it.";
    }
    if (startsWith(u8, tm.expected, "fn(") and !startsWith(u8, tm.actual, "fn("))
        return "Wrap this expression in an anonymous function, such as fn(...) { ... }.";
    if (unwrapResultOk(tm.actual)) |ok_t| {
        if (eql(u8, ok_t, tm.expected)) return "This expression produces a Result. Handle it with 'case' or unwrap with 'result.try' or 'result.unwrap'.";
    }
    if (unwrapResultOk(tm.expected)) |ok_t| {
        if (eql(u8, ok_t, tm.actual)) return "Wrap this value in Ok(...) to produce a Result.";
    }
    if (unwrapOptionInner(tm.actual)) |inner| {
        if (eql(u8, inner, tm.expected)) return "This expression produces an Option. Handle it with 'case' or 'option.unwrap'.";
    }
    if (unwrapOptionInner(tm.expected)) |inner| {
        if (eql(u8, inner, tm.actual)) return "Wrap this value in Some(...) to produce an Option.";
    }
    if (eql(u8, tm.expected, "String") and eql(u8, tm.actual, "Int"))
        return "Convert an Int to a String with int.to_string.";
    if (eql(u8, tm.expected, "String") and eql(u8, tm.actual, "Float"))
        return "Convert a Float to a String with float.to_string.";
    if (eql(u8, tm.expected, "String") and eql(u8, tm.actual, "Bool"))
        return "Convert a Bool to a String with bool.to_string.";
    if (eql(u8, tm.expected, "Int") and eql(u8, tm.actual, "String"))
        return "Parse a String into an Int with int.parse (which returns a Result).";
    if (eql(u8, tm.expected, "Float") and eql(u8, tm.actual, "String"))
        return "Parse a String into a Float with float.parse (which returns a Result).";
    if (eql(u8, tm.context, "case branch"))
        return "Every branch of a 'case' expression must evaluate to the same type.";
    if (eql(u8, tm.context, "case guard"))
        return "A case guard after 'if' must evaluate to a Bool.";
    if (eql(u8, tm.context, "list element"))
        return "Every element of a list must have the same type.";
    return "";
}

const TypeNode = struct {
    kind: enum { app, tuple, arrow },
    name: Str = "",
    start: usize,
    end: usize,
    children: []const TypeNode = &.{},
};

const TypeParser = struct {
    a: Allocator,
    text: Str,
    pos: usize = 0,

    fn skipSpace(p: *TypeParser) void {
        while (p.pos < p.text.len and p.text[p.pos] == ' ') p.pos += 1;
    }

    fn parseList(p: *TypeParser, close: u8) !?[]const TypeNode {
        var items: std.ArrayList(TypeNode) = .empty;
        p.skipSpace();
        if (p.pos < p.text.len and p.text[p.pos] == close) {
            p.pos += 1;
            return items.items;
        }
        while (true) {
            const item = (try p.parse()) orelse return null;
            try items.append(p.a, item);
            p.skipSpace();
            if (p.pos >= p.text.len) return null;
            if (p.text[p.pos] == close) {
                p.pos += 1;
                return items.items;
            }
            if (p.text[p.pos] != ',') return null;
            p.pos += 1;
        }
    }

    fn parse(p: *TypeParser) Allocator.Error!?TypeNode {
        p.skipSpace();
        if (p.pos >= p.text.len) return null;
        const start = p.pos;
        if (startsWith(u8, p.text[p.pos..], "#(")) {
            p.pos += 2;
            const elems = (try p.parseList(')')) orelse return null;
            return .{ .kind = .tuple, .start = start, .end = p.pos, .children = elems };
        }
        if (startsWith(u8, p.text[p.pos..], "fn(")) {
            p.pos += 3;
            const params = (try p.parseList(')')) orelse return null;
            p.skipSpace();
            if (!startsWith(u8, p.text[p.pos..], "->")) return null;
            p.pos += 2;
            const ret = (try p.parse()) orelse return null;
            var all = try p.a.alloc(TypeNode, params.len + 1);
            @memcpy(all[0..params.len], params);
            all[params.len] = ret;
            return .{ .kind = .arrow, .start = start, .end = p.pos, .children = all };
        }
        const name_start = p.pos;
        while (p.pos < p.text.len) {
            const ch = p.text[p.pos];
            if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '.' or ch == '/') {
                p.pos += 1;
            } else break;
        }
        if (p.pos == name_start) return null;
        const name = p.text[name_start..p.pos];
        p.skipSpace();
        if (p.pos < p.text.len and p.text[p.pos] == '(') {
            p.pos += 1;
            const args = (try p.parseList(')')) orelse return null;
            return .{ .kind = .app, .name = name, .start = start, .end = p.pos, .children = args };
        }
        return .{ .kind = .app, .name = name, .start = start, .end = p.pos };
    }
};

fn parseFullType(a: Allocator, text: Str) !?TypeNode {
    var parser = TypeParser{ .a = a, .text = text };
    const node = (try parser.parse()) orelse return null;
    parser.skipSpace();
    if (parser.pos != text.len) return null;
    return node;
}

fn markTypeDiff(e: TypeNode, act: TypeNode, exp_mask: []u8, act_mask: []u8) void {
    if (e.kind == act.kind and eql(u8, e.name, act.name) and e.children.len == act.children.len and e.children.len > 0) {
        for (e.children, act.children) |ec, ac| markTypeDiff(ec, ac, exp_mask, act_mask);
        return;
    }
    if (e.kind == act.kind and eql(u8, e.name, act.name) and e.children.len == 0 and act.children.len == 0) return;
    @memset(exp_mask[e.start..e.end], '^');
    @memset(act_mask[act.start..act.end], '^');
}

fn writeDiffLine(w: *std.Io.Writer, label: Str, text: Str, mask: Str, caret_color: Str, use_color: bool) !void {
    if (use_color) try w.writeAll("\x1b[2m");
    try w.print("  {s} ", .{label});
    if (use_color) try w.writeAll("\x1b[0m");
    try w.writeAll(text);
    try w.writeByte('\n');
    const trimmed = std.mem.trimEnd(u8, mask, " ");
    if (trimmed.len == 0) return;
    try writeRepeat(w, ' ', 2 + label.len + 1);
    var i: usize = 0;
    while (i < trimmed.len) {
        if (trimmed[i] == '^') {
            const start = i;
            while (i < trimmed.len and trimmed[i] == '^') : (i += 1) {}
            if (use_color) try w.writeAll(caret_color);
            try w.writeAll(trimmed[start..i]);
            if (use_color) try w.writeAll("\x1b[0m");
        } else {
            try w.writeByte(trimmed[i]);
            i += 1;
        }
    }
    try w.writeByte('\n');
}

fn writeTypeDiff(a: Allocator, w: *std.Io.Writer, reason: Str, use_color: bool) !void {
    const tm = parseTypeMismatch(reason) orelse return;
    if (!contains(tm.expected, "(") and !contains(tm.actual, "(")) return;
    const e_node = (try parseFullType(a, tm.expected)) orelse return;
    const a_node = (try parseFullType(a, tm.actual)) orelse return;
    const exp_mask = try a.alloc(u8, tm.expected.len);
    const act_mask = try a.alloc(u8, tm.actual.len);
    @memset(exp_mask, ' ');
    @memset(act_mask, ' ');
    markTypeDiff(e_node, a_node, exp_mask, act_mask);
    if (find(u8, exp_mask, "^") == null and find(u8, act_mask, "^") == null) return;
    try w.writeByte('\n');
    try writeDiffLine(w, "Expected:", tm.expected, exp_mask, "\x1b[36m", use_color);
    try writeDiffLine(w, "Found:   ", tm.actual, act_mask, "\x1b[1;31m", use_color);
}

pub const std_modules = [_]Str{
    "flint/actor",
    "flint/args",
    "flint/array",
    "flint/bit_array",
    "flint/bool",
    "flint/bytes",
    "flint/bytes_tree",
    "flint/channel",
    "flint/dict",
    "flint/dynamic",
    "flint/dynamic/decode",
    "flint/float",
    "flint/fs",
    "flint/function",
    "flint/int",
    "flint/io",
    "flint/list",
    "flint/lookup",
    "flint/option",
    "flint/order",
    "flint/pair",
    "flint/path",
    "flint/process",
    "flint/result",
    "flint/select",
    "flint/set",
    "flint/string",
    "flint/string_tree",
    "flint/supervisor",
    "flint/task",
    "flint/uri",
    "flint/writer",
};

pub fn moduleBasename(path: Str) Str {
    return if (std.mem.findScalarLast(u8, path, '/')) |slash| path[slash + 1 ..] else path;
}

pub fn stdModuleForAlias(alias: Str) ?Str {
    for (std_modules) |mod| {
        if (eql(u8, moduleBasename(mod), alias)) return mod;
    }
    return null;
}

pub fn stdModuleForType(name: Str) ?Str {
    if (eql(u8, name, "Option")) return "flint/option";
    if (eql(u8, name, "Order")) return "flint/order";
    if (eql(u8, name, "Dict")) return "flint/dict";
    if (eql(u8, name, "Set")) return "flint/set";
    if (eql(u8, name, "Bytes")) return "flint/bytes";
    if (eql(u8, name, "BytesTree")) return "flint/bytes_tree";
    if (eql(u8, name, "StringTree")) return "flint/string_tree";
    if (eql(u8, name, "Writer")) return "flint/writer";
    if (eql(u8, name, "Uri")) return "flint/uri";
    if (eql(u8, name, "Dynamic")) return "flint/dynamic";
    if (eql(u8, name, "Decoder") or eql(u8, name, "DecodeError")) return "flint/dynamic/decode";
    if (eql(u8, name, "Array")) return "flint/array";
    return null;
}

pub fn stdModuleForValue(name: Str) ?Str {
    if (eql(u8, name, "Some") or eql(u8, name, "None")) return "flint/option";
    if (eql(u8, name, "Lt") or eql(u8, name, "Eq") or eql(u8, name, "Gt")) return "flint/order";
    return null;
}

pub fn isInternalName(name: Str) bool {
    if (name.len == 0) return true;
    if (name[0] == '0' or name[0] == '$' or name[0] == '?' or name[0] == '_') return true;
    if (std.mem.findScalar(u8, name, '$') != null) return true;
    if (startsWith(u8, name, "0:")) return true;
    return false;
}

pub fn maxEditDistance(len: usize) usize {
    if (len <= 1) return 0;
    if (len <= 4) return 1;
    if (len <= 8) return 2;
    return 3;
}

fn asciiEqlIgnoreCase(a: Str, b: Str) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

/// Bounded Damerau-Levenshtein (optimal string alignment) distance.
/// Returns `max_dist + 1` when the distance exceeds `max_dist`.
pub fn editDistance(a: Str, b: Str, max_dist: usize) usize {
    if (eql(u8, a, b)) return 0;
    if (max_dist == 0) return 1;
    const diff = if (a.len > b.len) a.len - b.len else b.len - a.len;
    if (diff > max_dist) return max_dist + 1;
    if (a.len > 128 or b.len > 128) return max_dist + 1;
    var prev2: [129]usize = undefined;
    var prev1: [129]usize = undefined;
    var curr: [129]usize = undefined;
    for (0..b.len + 1) |j| prev1[j] = j;
    for (0..a.len) |i| {
        curr[0] = i + 1;
        var row_min = curr[0];
        for (0..b.len) |j| {
            const cost: usize = if (a[i] == b[j]) 0 else 1;
            var best = @min(prev1[j + 1] + 1, curr[j] + 1);
            best = @min(best, prev1[j] + cost);
            if (i > 0 and j > 0 and a[i] == b[j - 1] and a[i - 1] == b[j]) {
                best = @min(best, prev2[j - 1] + 1);
            }
            curr[j + 1] = best;
            if (best < row_min) row_min = best;
        }
        if (row_min > max_dist) return max_dist + 1;
        @memcpy(prev2[0 .. b.len + 1], prev1[0 .. b.len + 1]);
        @memcpy(prev1[0 .. b.len + 1], curr[0 .. b.len + 1]);
    }
    return prev1[b.len];
}

pub const BestMatch = struct {
    target: Str,
    limit: usize,
    name: Str = "",
    score: usize = std.math.maxInt(usize),

    pub fn init(target: Str) BestMatch {
        return .{ .target = target, .limit = maxEditDistance(target.len) };
    }

    pub fn consider(self: *BestMatch, candidate: Str) void {
        if (isInternalName(candidate) or eql(u8, self.target, candidate)) return;
        const score: usize = if (asciiEqlIgnoreCase(self.target, candidate))
            1
        else blk: {
            if (self.limit == 0) return;
            const d = editDistance(self.target, candidate, self.limit);
            if (d > self.limit) return;
            break :blk d * 2;
        };
        if (score < self.score or (score == self.score and std.mem.order(u8, candidate, self.name) == .lt)) {
            self.score = score;
            self.name = candidate;
        }
    }

    pub fn result(self: BestMatch) ?Str {
        return if (self.name.len > 0) self.name else null;
    }
};

pub fn stripPrefix(message: Str, loc: ?m.Loc) Str {
    const at = loc orelse return message;
    if (!startsWith(u8, message, at.path)) return message;
    var rest = message[at.path.len..];
    if (rest.len == 0 or rest[0] != ':') return message;
    rest = rest[1..];
    var i: usize = 0;
    while (i < rest.len and std.ascii.isDigit(rest[i])) : (i += 1) {}
    if (i == 0 or i >= rest.len or rest[i] != ':') return message;
    i += 1;
    const col_start = i;
    while (i < rest.len and std.ascii.isDigit(rest[i])) : (i += 1) {}
    if (i == col_start or i + 1 >= rest.len or rest[i] != ':' or rest[i + 1] != ' ') return message;
    return rest[i + 2 ..];
}

pub fn resolveEntry(raw: Entry) Entry {
    var out = raw;
    const info = classify(out.message, out.severity, out.deprecated);
    if (out.code.len == 0) out.code = info.code;
    if (out.title.len == 0) out.title = titleFor(out.code, out.severity);
    if (out.hint.len == 0) out.hint = info.hint;
    return out;
}

pub fn lspMessage(a: Allocator, entry: Entry) !Str {
    const resolved = resolveEntry(entry);
    if (resolved.hint.len == 0) return resolved.message;
    return std.fmt.allocPrint(a, "{s}\n{s}", .{ resolved.message, resolved.hint });
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isIdentCont(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn tokenByteLength(s: Str) usize {
    if (s.len == 0) return 0;
    const c = s[0];
    if (c == '@' and s.len > 1 and isIdentStart(s[1])) {
        var i: usize = 2;
        while (i < s.len and isIdentCont(s[i])) : (i += 1) {}
        return i;
    }
    if (isIdentStart(c)) {
        var i: usize = 1;
        while (i < s.len and isIdentCont(s[i])) : (i += 1) {}
        return i;
    }
    if (std.ascii.isDigit(c)) {
        var i: usize = 1;
        while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_')) : (i += 1) {}
        if (i + 1 < s.len and s[i] == '.' and std.ascii.isDigit(s[i + 1])) {
            i += 1;
            while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_')) : (i += 1) {}
        }
        if (i > 0 and (s[i - 1] == 'e' or s[i - 1] == 'E') and i + 1 < s.len and (s[i] == '+' or s[i] == '-') and std.ascii.isDigit(s[i + 1])) {
            i += 1;
            while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '_')) : (i += 1) {}
        }
        return i;
    }
    if (c == '"') {
        var i: usize = 1;
        while (i < s.len) {
            if (s[i] == '\\' and i + 1 < s.len) {
                i += 2;
                continue;
            }
            if (s[i] == '"') return i + 1;
            const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            i += @min(n, s.len - i);
        }
        return s.len;
    }
    if (s.len >= 3 and (eql(u8, s[0..3], "<=.") or eql(u8, s[0..3], ">=."))) return 3;
    if (s.len >= 2) {
        const two = s[0..2];
        inline for (.{ "->", "|>", "<-", "<>", "==", "!=", "<=", ">=", "&&", "||", "..", "<<", ">>", "+.", "-.", "*.", "/.", "<.", ">.", "#(" }) |op| {
            if (eql(u8, two, op)) return 2;
        }
    }
    const n = std.unicode.utf8ByteSequenceLength(c) catch return 1;
    return @min(n, s.len);
}

pub fn spanAt(source: Str, line: u32, column: u32, explicit_len: u32) SourceSpan {
    if (source.len == 0 or line == 0) {
        return .{ .scalar_len = explicit_len, .display_width = @max(explicit_len, 1) };
    }
    var lines = std.mem.splitScalar(u8, source, '\n');
    var idx: u32 = 0;
    var row = lines.next().?;
    var found = true;
    while (idx + 1 < line) : (idx += 1) {
        if (lines.next()) |next| {
            row = next;
        } else {
            found = false;
            break;
        }
    }
    row = std.mem.trimEnd(u8, row, "\r");
    var pos: usize = 0;
    var scalar: u32 = 1;
    var utf16: u32 = 0;
    var display_col: u32 = 0;
    while (pos < row.len and scalar < column) : (scalar += 1) {
        const n = std.unicode.utf8ByteSequenceLength(row[pos]) catch break;
        if (pos + n > row.len) break;
        utf16 += if (n == 4) 2 else 1;
        display_col += if (row[pos] == '\t') 2 else 1;
        pos += n;
    }
    if (pos >= row.len) {
        return .{
            .line_text = row,
            .line_found = found,
            .line_index = idx,
            .scalar_len = 0,
            .display_col = display_col,
            .display_width = 1,
            .utf16_start = utf16,
            .utf16_end = utf16,
        };
    }
    const end_byte: usize = if (explicit_len > 0) blk: {
        var cur = pos;
        var count: u32 = 0;
        while (cur < row.len and count < explicit_len) : (count += 1) {
            const n = std.unicode.utf8ByteSequenceLength(row[cur]) catch break;
            if (cur + n > row.len) break;
            cur += n;
        }
        break :blk cur;
    } else pos + tokenByteLength(row[pos..]);
    var cur = pos;
    var scalar_len: u32 = 0;
    var display_width: u32 = 0;
    var utf16_end = utf16;
    while (cur < end_byte and cur < row.len) {
        const n = std.unicode.utf8ByteSequenceLength(row[cur]) catch break;
        if (cur + n > row.len) break;
        scalar_len += 1;
        display_width += if (row[cur] == '\t') 2 else 1;
        utf16_end += if (n == 4) 2 else 1;
        cur += n;
    }
    return .{
        .line_text = row,
        .line_found = found,
        .line_index = idx,
        .scalar_len = scalar_len,
        .display_col = display_col,
        .display_width = @max(display_width, 1),
        .utf16_start = utf16,
        .utf16_end = utf16_end,
    };
}

fn findSource(path: Str, sources: []const SourceFile, manifest: Str) ?Str {
    if (path.len == 0) return null;
    if (eql(u8, path, "flint.toml") and manifest.len > 0) return manifest;
    for (sources) |s| if (eql(u8, s.path, path)) return s.text;
    return null;
}

fn writeExpanded(w: *std.Io.Writer, line: Str) !void {
    for (line) |ch| {
        if (ch == '\t') try w.writeAll("  ") else try w.writeByte(ch);
    }
}

fn writeRepeat(w: *std.Io.Writer, ch: u8, count: usize) !void {
    var i: usize = 0;
    while (i < count) : (i += 1) try w.writeByte(ch);
}

fn digitCount(n: u32) usize {
    var v = n;
    var count: usize = 1;
    while (v >= 10) : (v /= 10) count += 1;
    return count;
}

fn writeSnippet(
    w: *std.Io.Writer,
    source: Str,
    line: u32,
    column: u32,
    explicit_len: u32,
    marker: u8,
    marker_color: Str,
    use_color: bool,
) !void {
    const span = spanAt(source, line, column, explicit_len);
    if (!span.line_found) return;
    const gutter = digitCount(line);
    if (use_color) try w.writeAll("\x1b[2m");
    try w.print("{d} |", .{line});
    if (use_color) try w.writeAll("\x1b[0m");
    if (span.line_text.len > 0) {
        try w.writeByte(' ');
        try writeExpanded(w, span.line_text);
    }
    try w.writeByte('\n');
    if (use_color) try w.writeAll("\x1b[2m");
    try writeRepeat(w, ' ', gutter);
    try w.writeAll(" |");
    if (use_color) try w.writeAll("\x1b[0m");
    try w.writeByte(' ');
    try writeRepeat(w, ' ', span.display_col);
    if (use_color) try w.writeAll(marker_color);
    try writeRepeat(w, marker, span.display_width);
    if (use_color) try w.writeAll("\x1b[0m");
    try w.writeByte('\n');
}

pub fn render(
    a: Allocator,
    raw: Entry,
    sources: []const SourceFile,
    manifest: Str,
    format: Format,
    use_color: bool,
) !Str {
    const entry = resolveEntry(raw);
    var out = std.Io.Writer.Allocating.init(a);
    const w = &out.writer;
    switch (format) {
        .compact => {
            if (entry.path.len > 0 and entry.line > 0) {
                if (entry.severity == .warning) {
                    try w.print("{s}:{d}:{d}: warning: {s}\n", .{ entry.path, entry.line, entry.column, entry.message });
                } else {
                    try w.print("{s}:{d}:{d}: {s}\n", .{ entry.path, entry.line, entry.column, entry.message });
                }
            } else if (entry.severity == .warning) {
                try w.print("warning: {s}\n", .{entry.message});
            } else {
                try w.print("{s}\n", .{entry.message});
            }
        },
        .json => {
            const JsonLabel = struct {
                path: Str,
                line: u32,
                column: u32,
                length: u32,
                message: Str,
            };
            const primary_len: u32 = if (entry.length > 0) entry.length else if (findSource(entry.path, sources, manifest)) |src|
                spanAt(src, entry.line, entry.column, 0).scalar_len
            else
                0;
            const labels = try a.alloc(JsonLabel, entry.labels.len);
            for (entry.labels, labels) |lbl, *dst| {
                const len: u32 = if (lbl.length > 0) lbl.length else if (findSource(lbl.path, sources, manifest)) |src|
                    spanAt(src, lbl.line, lbl.column, 0).scalar_len
                else
                    0;
                dst.* = .{ .path = lbl.path, .line = lbl.line, .column = lbl.column, .length = len, .message = lbl.message };
            }
            const payload = .{
                .code = entry.code,
                .severity = if (entry.severity == .warning) "warning" else "error",
                .title = entry.title,
                .path = entry.path,
                .line = entry.line,
                .column = entry.column,
                .length = primary_len,
                .message = entry.message,
                .hint = entry.hint,
                .labels = labels,
            };
            try std.json.Stringify.value(payload, .{}, w);
            try w.writeByte('\n');
        },
        .human => {
            const header_color: Str = if (entry.severity == .warning) "\x1b[33m" else "\x1b[36m";
            const caret_color: Str = if (entry.severity == .warning) "\x1b[1;33m" else "\x1b[1;31m";
            const head_prefix = try std.fmt.allocPrint(a, "-- {s} [{s}] ", .{ entry.title, entry.code });
            const loc_str = if (entry.path.len > 0 and entry.line > 0)
                try std.fmt.allocPrint(a, "{s}:{d}:{d}", .{ entry.path, entry.line, entry.column })
            else
                "";
            const target: usize = 76;
            const used = head_prefix.len + (if (loc_str.len > 0) 1 + loc_str.len else 0);
            const dashes: usize = if (used + 2 < target) target - used else 2;
            if (use_color) try w.writeAll(header_color);
            try w.writeAll(head_prefix);
            try writeRepeat(w, '-', dashes);
            if (loc_str.len > 0) {
                try w.writeByte(' ');
                try w.writeAll(loc_str);
            }
            if (use_color) try w.writeAll("\x1b[0m");
            try w.writeAll("\n\n");
            try w.writeAll(entry.message);
            try w.writeByte('\n');
            if (entry.severity == .@"error") try writeTypeDiff(a, w, entry.message, use_color);
            if (entry.line > 0) if (findSource(entry.path, sources, manifest)) |src| {
                try w.writeByte('\n');
                try writeSnippet(w, src, entry.line, entry.column, entry.length, '^', caret_color, use_color);
            };
            for (entry.labels) |lbl| {
                try w.writeByte('\n');
                if (use_color) try w.writeAll("\x1b[1;36m");
                try w.writeAll("Note:");
                if (use_color) try w.writeAll("\x1b[0m");
                if (lbl.path.len > 0 and lbl.line > 0) {
                    try w.print(" {s} ({s}:{d}:{d})\n", .{ lbl.message, lbl.path, lbl.line, lbl.column });
                    if (findSource(lbl.path, sources, manifest)) |src| {
                        try writeSnippet(w, src, lbl.line, lbl.column, lbl.length, '-', "\x1b[36m", use_color);
                    }
                } else {
                    try w.print(" {s}\n", .{lbl.message});
                }
            }
            if (entry.hint.len > 0) {
                try w.writeByte('\n');
                if (use_color) try w.writeAll("\x1b[1;36m");
                try w.writeAll("Hint:");
                if (use_color) try w.writeAll("\x1b[0m");
                try w.print(" {s}\n", .{entry.hint});
            }
        },
    }
    return out.written();
}

test "classify assigns stable slugs and contract hints" {
    const placement = classify("'helper' requires @native_only placement in a worker-safe context", .@"error", false);
    try std.testing.expectEqualStrings("native_only_in_worker", placement.code);
    try std.testing.expectEqualStrings("WORKER PLACEMENT", placement.title);
    try std.testing.expect(placement.hint.len > 0);

    const mismatch = classify("type mismatch: expected Int, got Bool", .@"error", false);
    try std.testing.expectEqualStrings("type_mismatch", mismatch.code);
    try std.testing.expectEqualStrings("TYPE MISMATCH", mismatch.title);

    const dep = classify("'old' is deprecated: Use new", .warning, true);
    try std.testing.expectEqualStrings("deprecated", dep.code);
    try std.testing.expectEqualStrings("DEPRECATED", dep.title);
}

test "spanAt handles identifiers, operators, UTF-8 scalars, astral emoji, and tabs" {
    const src = "pub fn main() -> Int {\n  let label = \"é🪨\" missing + other\n\t1.5e-2 <=. 2.0\n}\n";
    // Line 2: "  let label = \"é🪨\" missing + other"
    // Scalars before "missing": 19 chars (2 spaces + 12 + '"' + 'é' + '🪨' + '"' + ' ')
    const s = spanAt(src, 2, 20, 0);
    try std.testing.expectEqual(@as(u32, 7), s.scalar_len);
    try std.testing.expectEqual(@as(u32, 19), s.display_col);
    // UTF-16: '🪨' takes 2 code units, so 19 scalars = 20 UTF-16 units
    try std.testing.expectEqual(@as(u32, 20), s.utf16_start);
    try std.testing.expectEqual(@as(u32, 27), s.utf16_end);

    // Line 3: "\t1.5e-2 <=. 2.0"
    const num = spanAt(src, 3, 2, 0);
    try std.testing.expectEqual(@as(u32, 6), num.scalar_len);
    try std.testing.expectEqual(@as(u32, 2), num.display_col);

    const op = spanAt(src, 3, 9, 0);
    try std.testing.expectEqual(@as(u32, 3), op.scalar_len);
}

test "render produces deterministic human, compact, and json formats" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_]SourceFile{.{
        .path = "src/main.fl",
        .text = "fn cost() -> Int { 1 }\nfn cost() -> Int { 2 }\n",
    }};
    const entry = Entry{
        .path = "src/main.fl",
        .line = 2,
        .column = 4,
        .message = "duplicate declaration 'cost'",
        .labels = &.{.{ .path = "src/main.fl", .line = 1, .column = 4, .message = "first declared here" }},
    };

    const compact = try render(a, entry, &files, "", .compact, false);
    try std.testing.expectEqualStrings("src/main.fl:2:4: duplicate declaration 'cost'\n", compact);

    const human = try render(a, entry, &files, "", .human, false);
    try std.testing.expectEqualStrings(
        "-- DUPLICATE DECLARATION [duplicate_declaration] ----------- src/main.fl:2:4\n" ++
            "\n" ++
            "duplicate declaration 'cost'\n" ++
            "\n" ++
            "2 | fn cost() -> Int { 2 }\n" ++
            "  |    ^^^^\n" ++
            "\n" ++
            "Note: first declared here (src/main.fl:1:4)\n" ++
            "1 | fn cost() -> Int { 1 }\n" ++
            "  |    ----\n",
        human,
    );

    const json = try render(a, entry, &files, "", .json, false);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("duplicate_declaration", obj.get("code").?.string);
    try std.testing.expectEqualStrings("error", obj.get("severity").?.string);
    try std.testing.expectEqual(@as(i64, 4), obj.get("length").?.integer);
    try std.testing.expectEqual(@as(usize, 1), obj.get("labels").?.array.items.len);
}

test "render highlights innermost differing type and emits targeted hints" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_]SourceFile{.{
        .path = "src/main.fl",
        .text = "pub fn load() -> Result(Int, String) { Ok(1) }\n",
    }};
    const nested = try render(a, .{
        .path = "src/main.fl",
        .line = 1,
        .column = 40,
        .message = "type mismatch in return value of 'load': expected Result(Int, String), got Result(Int, Bool)",
    }, &files, "", .human, false);
    try std.testing.expect(contains(nested, "  Expected: Result(Int, String)\n                        ^^^^^^\n"));
    try std.testing.expect(contains(nested, "  Found:    Result(Int, Bool)\n                        ^^^^\n"));

    const float_op = classify("type mismatch in '+' expression: expected Int, got Float", .@"error", false);
    try std.testing.expect(contains(float_op.hint, "+."));

    const result_unwrap = classify("type mismatch in return value of 'main': expected Int, got Result(Int, String)", .@"error", false);
    try std.testing.expect(contains(result_unwrap.hint, "result.try"));

    const zero_fn = classify("type mismatch in return value of 'main': expected Int, got fn() -> Int", .@"error", false);
    try std.testing.expect(contains(zero_fn.hint, "Add '()'"));
}

test "editDistance and BestMatch handle transpositions, casing, thresholds, and tie-breaking" {
    try std.testing.expectEqual(@as(usize, 1), editDistance("totla", "total", 2));
    try std.testing.expectEqual(@as(usize, 1), editDistance("flint/stirng", "flint/string", 3));
    try std.testing.expectEqual(@as(usize, 3), editDistance("abc", "xyz", 2));

    var match = BestMatch.init("true");
    match.consider("tree");
    match.consider("True");
    try std.testing.expectEqualStrings("True", match.result().?);

    var tied = BestMatch.init("bar");
    tied.consider("car");
    tied.consider("bat");
    try std.testing.expectEqualStrings("bat", tied.result().?);

    var skipped = BestMatch.init("x");
    skipped.consider("y");
    try std.testing.expect(skipped.result() == null);
}
