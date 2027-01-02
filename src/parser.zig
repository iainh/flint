//! Flint syntax (DESIGN §§2, 14, 15). The caller owns the source and
//! build arena. Tokens borrow source bytes; only escaped strings need decoding.
const std = @import("std");
const model = @import("model.zig");
const Str = model.Str;
const Loc = model.Loc;
const Expr = model.Expr;
const Error = error{ InvalidProgram, OutOfMemory };
const List = std.ArrayListUnmanaged;
const eql = std.mem.eql;

pub const Token = struct {
    loc: Loc,
    text: Str,
    after_newline: bool,
    kind: enum { name, number, string, symbol, eof },

    fn isFloat(t: Token) bool {
        return t.kind == .number and std.mem.findScalar(u8, t.text, '.') != null;
    }
};

fn radix(text: Str) u8 {
    if (text.len < 2 or text[0] != '0') return 10;
    return switch (std.ascii.toLower(text[1])) {
        'x' => 16,
        'b' => 2,
        'o' => 8,
        else => 10,
    };
}

// Starts at the 'u'. Only 1–6 hex digits (no separators) and scalar values.
fn unicodeEscape(text: Str) ?struct { scalar: u21, len: usize } {
    if (!std.mem.startsWith(u8, text, "u{")) return null;
    var scalar: u24 = 0;
    for (text[2..], 2..) |c, i| {
        if (c == '}') {
            if (i == 2 or scalar > 0x10ffff or !std.unicode.utf8ValidCodepoint(@intCast(scalar))) return null;
            return .{ .scalar = @intCast(scalar), .len = i + 1 };
        }
        if (i == 8) return null;
        scalar = scalar * 16 + (std.fmt.charToDigit(c, 16) catch return null);
    }
    return null;
}

pub const Lexer = struct {
    rest: Str,
    loc: Loc,
    d: *model.Diagnostic,
    after_dot: bool = false,
    trivia: Str = "",

    // A separator must be followed by a digit, even just after a prefix,
    // decimal point or exponent marker.
    fn digits(l: *Lexer, base: u8, required: bool) Error!void {
        const start = l.rest.len;
        while (l.rest.len != 0) {
            const separator = l.rest[0] == '_';
            if (separator) try l.skip();
            if (l.rest.len == 0 or (std.fmt.charToDigit(l.rest[0], base) catch null) == null) {
                if (separator) return l.d.fail(l.loc, "expected a digit after '_'", .{});
                break;
            }
            try l.skip();
        }
        if (required and l.rest.len == start) return l.d.fail(l.loc, "expected a digit", .{});
    }

    // Advance by one scalar, including in comments, so columns don't depend
    // on how many bytes a character takes in UTF-8.
    fn skip(l: *Lexer) Error!void {
        const width = std.unicode.utf8ByteSequenceLength(l.rest[0]) catch return l.d.fail(l.loc, "source is not valid UTF-8", .{});
        if (width > 1 and (width > l.rest.len or !std.unicode.utf8ValidateSlice(l.rest[0..width])))
            return l.d.fail(l.loc, "source is not valid UTF-8", .{});
        if (l.rest[0] == '\n') {
            l.loc.line += 1;
            l.loc.column = 1;
        } else l.loc.column += 1;
        l.rest = l.rest[width..];
    }

    fn asciiRun(l: *Lexer, n: usize) void {
        l.loc.column += @intCast(n);
        l.rest = l.rest[n..];
    }

    pub fn next(l: *Lexer) Error!Token {
        const previous_line = l.loc.line;
        const before = l.rest;
        l.trivia = "";
        while (l.rest.len != 0) {
            if (std.mem.startsWith(u8, l.rest, "//")) {
                // As in compiler/src/lexer.fl, only ASCII runs can advance
                // byte offset and scalar column by the same amount.
                while (l.rest.len != 0 and l.rest[0] != '\n') {
                    var n: usize = 0;
                    // Bolfa (2024), cited in compiler/src/lexer.fl. Skip only
                    // whole ASCII blocks. The first mixed block may contain
                    // malformed UTF-8, so keep the scalar decoder in charge.
                    const Block = @Vector(16, u8);
                    while (l.rest.len - n >= 16) : (n += 16) {
                        const x: Block = l.rest[n..][0..16].*;
                        const lf: u16 = @bitCast(x == @as(Block, @splat('\n')));
                        const high: u16 = @bitCast(x >= @as(Block, @splat(128)));
                        if (lf | high != 0) {
                            n += @ctz(lf | high);
                            break;
                        }
                    }
                    while (n < l.rest.len and l.rest[n] < 128 and l.rest[n] != '\n') n += 1;
                    if (n == 0) try l.skip() else l.asciiRun(n);
                }
                l.trivia = before[0 .. before.len - l.rest.len];
            } else if (l.rest[0] == ' ') {
                var n: usize = 1;
                while (n < l.rest.len and l.rest[n] == ' ') n += 1;
                l.asciiRun(n);
            } else if (std.ascii.isWhitespace(l.rest[0])) try l.skip() else break;
        }
        const start = l.rest;
        var t = Token{ .loc = l.loc, .text = "", .kind = .symbol, .after_newline = l.loc.line != previous_line };
        if (start.len == 0) {
            t.kind = .eof;
            return t;
        }
        try l.skip();
        switch (start[0]) {
            'a'...'z', 'A'...'Z', '_' => {
                var n: usize = 0;
                while (n < l.rest.len and (std.ascii.isAlphanumeric(l.rest[n]) or l.rest[n] == '_')) n += 1;
                l.asciiRun(n);
                t.kind = .name;
                inline for (.{ "import", "pub", "opaque", "type", "const", "fn", "case", "let", "assert", "use", "unsafe", "panic", "todo", "if", "as", "echo", "auto", "delegate", "derive", "else", "implement", "macro", "test" }) |word| {
                    if (eql(u8, start[0 .. start.len - l.rest.len], word)) t.kind = .symbol;
                }
            },
            '0'...'9' => {
                t.kind = .number;
                const base = radix(start);
                if (base != 10) try l.skip();
                try l.digits(base, base != 10);
                // In t.0.1 the two indices are separate projections.
                if (!l.after_dot and base == 10 and l.rest.len != 0 and l.rest[0] == '.' and !std.mem.startsWith(u8, l.rest, "..")) {
                    try l.skip();
                    try l.digits(10, false);
                    if (l.rest.len != 0 and l.rest[0] == 'e') {
                        try l.skip();
                        if (l.rest.len != 0 and l.rest[0] == '-') try l.skip();
                        try l.digits(10, true);
                    }
                }
                if (l.rest.len != 0 and std.ascii.isAlphanumeric(l.rest[0]))
                    return l.d.fail(l.loc, "unexpected character after integer", .{});
            },
            '"' => {
                t.kind = .string;
                while (l.rest.len != 0 and l.rest[0] != '"') {
                    if (l.rest[0] == '\\') {
                        const escape = l.loc;
                        try l.skip();
                        if (l.rest.len != 0 and l.rest[0] == 'u') {
                            const code = unicodeEscape(l.rest) orelse return l.d.fail(escape, "invalid Unicode escape", .{});
                            for (0..code.len) |_| try l.skip();
                            continue;
                        }
                        if (l.rest.len == 0 or std.mem.indexOfScalar(u8, "nrt\\\"", l.rest[0]) == null)
                            return l.d.fail(escape, "invalid string escape", .{});
                    }
                    try l.skip();
                }
                if (l.rest.len == 0) {
                    l.d.original = l.loc;
                    l.d.original_message = "reached end of file without closing '\"'";
                    return l.d.failWith(t.loc, "syntax_error", "Add a closing '\"' to terminate this string literal.", "unterminated string", .{});
                }
                try l.skip();
            },
            '-', '=', '<', '>', '!' => {
                if (l.rest.len != 0 and switch (start[0]) {
                    '-' => l.rest[0] == '>',
                    '<' => std.mem.findScalar(u8, "=-<>", l.rest[0]) != null,
                    '>' => l.rest[0] == '=' or l.rest[0] == '>',
                    else => l.rest[0] == '=',
                }) try l.skip();
                if (l.rest.len != 0 and l.rest[0] == '.' and switch (start[0]) {
                    '-' => start.len - l.rest.len == 1,
                    '<', '>' => start.len - l.rest.len == 1 or start[1] == '=',
                    else => false,
                }) try l.skip();
            },
            '|' => if (l.rest.len != 0 and (l.rest[0] == '>' or l.rest[0] == '|')) try l.skip(),
            '&' => {
                if (l.rest.len == 0 or l.rest[0] != '&') return l.d.fail(t.loc, "expected '&&'", .{});
                try l.skip();
            },
            '.' => if (l.rest.len != 0 and l.rest[0] == '.') try l.skip(),
            '+', '*', '/' => if (l.rest.len != 0 and l.rest[0] == '.') try l.skip(),
            '#', '@', '(', ')', '{', '}', '[', ']', ',', ':', '%' => {},
            ';' => return l.d.failWith(t.loc, "syntax_error", "Flint does not use semicolons to terminate statements. Remove the ';'.", "unexpected ';'", .{}),
            else => return l.d.fail(t.loc, "unexpected character", .{}),
        }
        t.text = start[0 .. start.len - l.rest.len];
        l.after_dot = eql(u8, t.text, ".");
        return t;
    }

    // A bad lookahead after '}' must not discard the preceding declaration.
    // Return an invalid token, then resume after the offending line, even
    // when an unfinished string made the lexer read to EOF.
    pub fn nextRecovering(l: *Lexer) Error!Token {
        const before = l.*;
        return l.next() catch |err| {
            if (err != error.InvalidProgram) return err;
            const bad = l.d.location.?;
            l.* = before;
            while (l.loc.line <= bad.line) {
                const end = std.mem.findScalar(u8, l.rest, '\n') orelse {
                    l.rest = "";
                    break;
                };
                l.rest = l.rest[end + 1 ..];
                l.loc.line += 1;
                l.loc.column = 1;
            }
            return .{ .loc = bad, .text = "", .kind = .symbol, .after_newline = true };
        };
    }
};

pub fn parse(a: std.mem.Allocator, d: *model.Diagnostic, name: Str, path: Str, source: Str) !model.Module {
    return parseModuleInternal(a, d, name, path, source, false, true);
}

pub fn parseModule(a: std.mem.Allocator, d: *model.Diagnostic, name: Str, path: Str, source: Str, recover: bool) !model.Module {
    return parseModuleInternal(a, d, name, path, source, recover, false);
}

fn parseModuleInternal(a: std.mem.Allocator, d: *model.Diagnostic, name: Str, path: Str, source: Str, recover: bool, collect: bool) !model.Module {
    if (collect) {
        d.issues.clearRetainingCapacity();
        d.resetCurrent();
    }
    const start = Loc{ .path = path, .line = 1, .column = 1 };
    var p = Parser{ .a = a, .lexer = .{ .rest = source, .loc = start, .d = d }, .tok = undefined, .recover = recover };
    p.advance() catch |err| {
        if (!collect or err != error.InvalidProgram) return err;
        try d.recordCurrent();
        try p.resyncAfterInitial();
    };
    var decls: Declarations = .{};
    while (p.tok.kind != .eof) {
        const first = p.tok.loc;
        decls.parseOne(&p) catch |err| {
            if (err != error.InvalidProgram or (!recover and !collect)) return err;
            if (collect) try d.recordCurrent();
            p.depth = 0;
            p.frame_len = 0;
            p.in_attributes = false;
            p.docs.clearRetainingCapacity();
            try p.resync(first, collect);
        };
    }
    if (collect and d.hasIssues()) return d.finishIssues();
    return .{ .name = name, .path = path, .docs = try std.mem.join(a, "\n", p.module_docs.items), .imports = decls.imports.items, .types = decls.types.items, .functions = decls.functions.items, .named_args = p.named_args, .needs_bits = p.needs_bits, .needs_echo = p.needs_echo or std.mem.find(u8, source, "println_int") != null, .needs_equal = p.needs_equal, .todos = p.todos.items };
}

const Declarations = struct {
    imports: List(model.Import) = .empty,
    types: List(model.TypeDecl) = .empty,
    functions: List(model.FnDecl) = .empty,

    fn parseOne(decls: *Declarations, p: *Parser) Error!void {
        if (try p.take("import")) {
            const loc = p.tok.loc;
            const path_name = try p.qualified("/");
            var members: List(model.Import.Member) = .empty;
            if (try p.take(".")) {
                const open = p.tok.loc;
                try p.expectIn("{", "import list");
                p.push(.import_list, open);
                defer p.pop();
                while (!p.at("}")) {
                    if (p.tok.kind == .eof) return p.failClose(.none);
                    const is_type = try p.take("type");
                    const item = try p.identifier();
                    const alias = if (try p.take("as")) try p.identifier() else item;
                    if ((is_type and !std.ascii.isUpper(item.text[0])) or alias.text[0] == '_' or std.ascii.isUpper(item.text[0]) != std.ascii.isUpper(alias.text[0]))
                        return p.lexer.d.fail(alias.loc, "invalid import alias '{s}'", .{alias.text});
                    try members.append(p.a, .{ .loc = item.loc, .name = item.text, .alias = alias.text, .is_type = is_type });
                    if (!try p.take(",")) break;
                }
                try p.expectClose(.import_item);
            }
            const alias = if (try p.take("as")) try p.identifier() else null;
            if (alias) |n| if (std.ascii.isUpper(n.text[0])) return p.lexer.d.fail(n.loc, "invalid module alias '{s}'", .{n.text});
            try decls.imports.append(p.a, .{ .loc = loc, .name = path_name, .alias = if (alias) |n| n.text else null, .members = members.items });
            if (eql(u8, path_name, "flint/task") or p.tasks.len > 0) p.tasks = decls.imports.items;
            return;
        }
        const attrs = try p.attributes(true);
        const fn_only = attrs.native_only or attrs.no_suspend or attrs.export_name != null;
        const public = try p.take("pub");
        // Internal declarations are public within this package, not private.
        if (attrs.internal) |loc| if (!public) return p.lexer.d.fail(loc, "@internal requires a public declaration", .{});
        // DESIGN §15: only the defining module can open, close or unpack a
        // scoped handle, so its representation must already be hidden.
        if (attrs.scoped) |loc| if (fn_only or !p.at("opaque")) return p.lexer.d.fail(loc, "@scoped requires an opaque type declaration", .{});
        if (!fn_only and (p.at("opaque") or p.at("type"))) {
            const is_opaque = try p.take("opaque");
            try p.expect("type");
            var t = try p.typeDecl(public);
            if (is_opaque and t.alias != null) return p.lexer.d.fail(t.loc, "type aliases cannot be opaque", .{});
            t.is_opaque = is_opaque;
            t.scoped = attrs.scoped != null;
            t.deprecated = attrs.deprecated;
            t.internal = attrs.internal != null;
            t.docs = attrs.docs;
            try decls.types.append(p.a, t);
        } else if (!fn_only and try p.take("const")) {
            const name = try p.identifier();
            if (!std.ascii.isLower(name.text[0])) return p.lexer.d.fail(name.loc, "expected a lowercase constant name", .{});
            const ty = if (try p.take(":")) try p.typeRef() else null;
            try p.expectIn("=", "constant declaration");
            const body = try p.expression();
            try p.checkDepth(body, 0);
            try decls.functions.append(p.a, .{ .loc = name.loc, .name = name.text, .public = public, .internal = attrs.internal != null, .docs = attrs.docs, .deprecated = attrs.deprecated, .constant = true, .no_suspend = true, .params = &.{}, .result = ty, .body = body });
        } else if (try p.take("fn")) {
            const decl = try p.function(public, attrs);
            try p.checkDepth(decl.body, 0);
            try decls.functions.append(p.a, decl);
        } else if (p.at("if") or p.at("else")) {
            return p.lexer.d.failWith(p.tok.loc, "syntax_error", "Flint has no 'if'/'else' expressions; put conditional logic in a 'case' expression inside a function.", "expected a declaration", .{});
        } else return p.lexer.d.fail(p.tok.loc, "expected a declaration", .{});
    }
};

const ContextKind = enum {
    function,
    type_decl,
    case_expr,
    call_args,
    ctor_pattern,
    tuple,
    list,
    bit_array,
    import_list,
    block,
    task_group,
    parens,
    fn_params,
    type_params,
    type_args,
    variant_fields,
    fn_type,
    attr_args,

    fn label(k: ContextKind) Str {
        return switch (k) {
            .function => "function",
            .type_decl => "type declaration",
            .case_expr => "case expression",
            .call_args => "call arguments",
            .ctor_pattern => "constructor pattern",
            .tuple => "tuple",
            .list => "list",
            .bit_array => "bit array",
            .import_list => "import list",
            .block => "block",
            .task_group => "task group",
            .parens => "parenthesized expression",
            .fn_params => "function parameters",
            .type_params => "type parameters",
            .type_args => "type arguments",
            .variant_fields => "variant fields",
            .fn_type => "function type",
            .attr_args => "annotation",
        };
    }

    fn openDelim(k: ContextKind) Str {
        return switch (k) {
            .function, .type_decl, .case_expr, .import_list, .block, .task_group => "{",
            .call_args, .ctor_pattern, .tuple, .parens, .fn_params, .type_params, .type_args, .variant_fields, .fn_type, .attr_args => "(",
            .list => "[",
            .bit_array => "<<",
        };
    }

    fn closeDelim(k: ContextKind) Str {
        return switch (k) {
            .function, .type_decl, .case_expr, .import_list, .block, .task_group => "}",
            .call_args, .ctor_pattern, .tuple, .parens, .fn_params, .type_params, .type_args, .variant_fields, .fn_type, .attr_args => ")",
            .list => "]",
            .bit_array => ">>",
        };
    }

    fn itemPlural(k: ContextKind) Str {
        return switch (k) {
            .call_args => "arguments",
            .ctor_pattern => "pattern fields",
            .tuple => "tuple elements",
            .list => "list elements",
            .bit_array => "bit array segments",
            .import_list => "imported items",
            .task_group => "task expressions",
            .fn_params => "parameters",
            .type_params => "type parameters",
            .type_args => "type arguments",
            .variant_fields => "variant fields",
            .fn_type => "function parameter types",
            else => "",
        };
    }
};

const StarterKind = enum { none, expr, pattern, name_or_attr, type_ref, import_item };

const Frame = struct {
    kind: ContextKind,
    line: u32,
    column: u32,
};

const Parser = struct {
    a: std.mem.Allocator,
    lexer: Lexer,
    tok: Token,
    depth: usize = 0,
    tasks: []const model.Import = &.{},
    named_args: bool = false,
    needs_bits: bool = false,
    needs_echo: bool = false,
    needs_equal: bool = false,
    todos: List(Loc) = .empty,
    module_docs: List(Str) = .empty,
    docs: List(Str) = .empty,
    in_attributes: bool = false,
    recover: bool = false,
    frames: [max_depth + 32]Frame = undefined,
    frame_len: usize = 0,

    const max_depth = 256;

    fn push(p: *Parser, kind: ContextKind, open: Loc) void {
        if (p.frame_len < p.frames.len) {
            p.frames[p.frame_len] = .{ .kind = kind, .line = open.line, .column = open.column };
            p.frame_len += 1;
        }
    }

    fn pop(p: *Parser) void {
        if (p.frame_len > 0) p.frame_len -= 1;
    }

    fn topFrame(p: *const Parser) ?Frame {
        return if (p.frame_len > 0) p.frames[p.frame_len - 1] else null;
    }

    fn frameLoc(p: *const Parser, frame: Frame) Loc {
        return .{ .path = p.lexer.loc.path, .line = frame.line, .column = frame.column };
    }

    fn isClosingDelim(tok: Token) bool {
        return tok.kind == .eof or eql(u8, tok.text, "}") or eql(u8, tok.text, ")") or eql(u8, tok.text, "]") or eql(u8, tok.text, ">>");
    }

    fn atDeclSync(p: *Parser) bool {
        if (p.at("import") or p.at("pub") or p.at("opaque") or p.at("type") or p.at("const")) return true;
        if (p.at("fn")) {
            var copy = p.lexer;
            var dummy = model.Diagnostic{ .allocator = p.a };
            copy.d = &dummy;
            const next_tok = copy.next() catch return false;
            return next_tok.kind == .name;
        }
        if (p.at("@")) {
            var copy = p.lexer;
            var dummy = model.Diagnostic{ .allocator = p.a };
            copy.d = &dummy;
            const next_tok = copy.next() catch return false;
            return next_tok.kind == .name and !eql(u8, next_tok.text, "borrow") and !eql(u8, next_tok.text, "noescape");
        }
        return false;
    }

    fn advanceSync(p: *Parser, silent: bool) Error!void {
        if (!silent) {
            try p.advance();
            return;
        }
        const saved = p.lexer.d;
        var dummy = model.Diagnostic{ .allocator = p.a };
        p.lexer.d = &dummy;
        defer p.lexer.d = saved;
        p.tok = try p.lexer.nextRecovering();
    }

    fn resyncAfterInitial(p: *Parser) Error!void {
        try p.advanceSync(true);
        while (p.tok.kind != .eof and !p.atDeclSync()) try p.advanceSync(true);
    }

    fn resync(p: *Parser, first: Loc, silent: bool) Error!void {
        if (p.tok.loc.line == first.line and p.tok.loc.column == first.column) try p.advanceSync(silent);
        while (p.tok.kind != .eof and !p.atDeclSync()) try p.advanceSync(silent);
    }

    fn isDeclStart(tok: Token) bool {
        return eql(u8, tok.text, "pub") or eql(u8, tok.text, "import") or eql(u8, tok.text, "const") or eql(u8, tok.text, "opaque") or eql(u8, tok.text, "type") or eql(u8, tok.text, "fn");
    }

    fn startsItem(tok: Token, kind: StarterKind) bool {
        return switch (kind) {
            .none => false,
            .expr => tok.kind == .name or tok.kind == .number or tok.kind == .string or
                eql(u8, tok.text, "(") or eql(u8, tok.text, "[") or eql(u8, tok.text, "#") or
                eql(u8, tok.text, "<<") or eql(u8, tok.text, "{") or eql(u8, tok.text, "fn") or
                eql(u8, tok.text, "case") or eql(u8, tok.text, "!") or eql(u8, tok.text, "-") or
                eql(u8, tok.text, "unsafe") or eql(u8, tok.text, "panic") or eql(u8, tok.text, "todo") or
                eql(u8, tok.text, "echo") or eql(u8, tok.text, ".."),
            .pattern => tok.kind == .name or tok.kind == .number or tok.kind == .string or
                eql(u8, tok.text, "[") or eql(u8, tok.text, "#") or eql(u8, tok.text, "<<") or
                eql(u8, tok.text, "-") or eql(u8, tok.text, ".."),
            .name_or_attr => tok.kind == .name or eql(u8, tok.text, "@"),
            .type_ref => tok.kind == .name or eql(u8, tok.text, "#") or eql(u8, tok.text, "fn") or eql(u8, tok.text, "@"),
            .import_item => tok.kind == .name or eql(u8, tok.text, "type"),
        };
    }

    fn setOpenLabel(p: *Parser, open: Loc, delim: Str) Error!void {
        p.lexer.d.original = open;
        p.lexer.d.original_message = try std.fmt.allocPrint(p.lexer.d.allocator, "'{s}' opened here", .{delim});
    }

    fn expectIn(p: *Parser, text: Str, ctx: Str) Error!void {
        if (!try p.take(text)) return p.lexer.d.failWith(p.tok.loc, "syntax_error", "", "expected '{s}' in {s}", .{ text, ctx });
    }

    fn failClose(p: *Parser, starter: StarterKind) Error {
        const frame = p.topFrame() orelse return p.lexer.d.fail(p.tok.loc, "unexpected token", .{});
        const open_delim = frame.kind.openDelim();
        const close_delim = frame.kind.closeDelim();
        const ctx = frame.kind.label();
        const plural = frame.kind.itemPlural();
        p.setOpenLabel(p.frameLoc(frame), open_delim) catch |err| return err;
        const hint: Str = if (plural.len != 0 and startsItem(p.tok, starter))
            std.fmt.allocPrint(p.lexer.d.allocator, "Did you forget a ',' between {s}?", .{plural}) catch return error.OutOfMemory
        else if (isClosingDelim(p.tok) or isDeclStart(p.tok) or plural.len == 0)
            std.fmt.allocPrint(p.lexer.d.allocator, "Add a closing '{s}' to match the opening '{s}'.", .{ close_delim, open_delim }) catch return error.OutOfMemory
        else
            "";
        return p.lexer.d.failWith(p.tok.loc, "syntax_error", hint, "expected '{s}' in {s}", .{ close_delim, ctx });
    }

    fn expectClose(p: *Parser, starter: StarterKind) Error!void {
        const frame = p.topFrame() orelse return p.lexer.d.fail(p.tok.loc, "unexpected token", .{});
        if (try p.take(frame.kind.closeDelim())) return;
        return p.failClose(starter);
    }

    fn expectListCommaOrClose(p: *Parser, starter: StarterKind) Error!void {
        if (isClosingDelim(p.tok)) return p.failClose(.none);
        if (try p.take(",")) return;
        if (p.topFrame()) |frame| try p.setOpenLabel(p.frameLoc(frame), "[");
        const hint: Str = if (startsItem(p.tok, starter)) "Did you forget a ',' between list elements?" else "";
        return p.lexer.d.failWith(p.tok.loc, "syntax_error", hint, "expected ',' in list", .{});
    }

    fn expectListSpreadClose(p: *Parser) Error!void {
        if (try p.take("]")) return;
        if (p.topFrame()) |frame| try p.setOpenLabel(p.frameLoc(frame), "[");
        const hint: Str = if (isClosingDelim(p.tok))
            "Add a closing ']' to match the opening '['."
        else
            "The '..' spread must be the final item in a list.";
        return p.lexer.d.failWith(p.tok.loc, "syntax_error", hint, "expected ']' in list", .{});
    }

    fn expectCaseArrow(p: *Parser) Error!void {
        if (try p.take("->")) return;
        const hint: Str = if (p.at("="))
            "Use '->' instead of '=' to separate a case pattern from its body."
        else
            "Separate each case pattern from its body with '->'.";
        return p.lexer.d.failWith(p.tok.loc, "syntax_error", hint, "expected '->' in case arm", .{});
    }

    fn lowercaseFirst(a: std.mem.Allocator, name: Str) Error!Str {
        const out = try a.dupe(u8, name);
        if (out.len > 0) out[0] = std.ascii.toLower(out[0]);
        return out;
    }

    fn uppercaseFirst(a: std.mem.Allocator, name: Str) Error!Str {
        const out = try a.dupe(u8, name);
        if (out.len > 0) out[0] = std.ascii.toUpper(out[0]);
        return out;
    }

    fn enter(p: *Parser) Error!void {
        if (p.depth >= max_depth) return p.lexer.d.fail(p.tok.loc, "nesting too deep", .{});
        p.depth += 1;
    }

    // Parser recursion misses left folds (+ and |>) and implicit nodes from
    // use. Bound the actual tree before handing it to recursive passes.
    fn checkDepth(p: *Parser, e: *const Expr, depth: usize) Error!void {
        if (depth > max_depth) return p.lexer.d.fail(e.loc, "nesting too deep", .{});
        switch (e.data) {
            .int, .float, .string, .name => {},
            .neg, .unsafe_block => |child| try p.checkDepth(child, depth + 1),
            .lambda => |f| try p.checkDepth(f.body, depth + 1),
            .call => |call| for (call.args) |arg| try p.checkDepth(arg, depth + 1),
            .block => |stmts| for (stmts) |stmt| try p.checkDepth(stmt.value, depth + 1),
            .binary => |op| {
                try p.checkDepth(op.lhs, depth + 1);
                try p.checkDepth(op.rhs, depth + 1);
            },
            .match => |m| {
                try p.checkDepth(m.value, depth + 1);
                for (m.arms) |arm| try p.checkDepth(arm.body, depth + 1);
            },
        }
    }

    fn advance(p: *Parser) Error!void {
        p.tok = if (p.recover) try p.lexer.nextRecovering() else try p.lexer.next();
        if (!p.in_attributes) p.docs.clearRetainingCapacity();
        if (p.lexer.trivia.len == 0) return;
        var lines = std.mem.tokenizeScalar(u8, p.lexer.trivia, '\n');
        while (lines.next()) |line| {
            const text = std.mem.trimStart(u8, line, &std.ascii.whitespace);
            if (text.len == 0) continue;
            const module = std.mem.startsWith(u8, text, "////");
            if (!std.mem.startsWith(u8, text, "///")) {
                p.docs.clearRetainingCapacity();
                continue;
            }
            const body = std.mem.trimEnd(u8, text[if (module) @as(usize, 4) else 3..], "\r");
            const target = if (module) &p.module_docs else &p.docs;
            try target.append(p.a, if (std.mem.startsWith(u8, body, " ")) body[1..] else body);
        }
    }

    fn at(p: *Parser, text: Str) bool {
        return eql(u8, p.tok.text, text);
    }

    fn take(p: *Parser, text: Str) Error!bool {
        if (!p.at(text)) return false;
        try p.advance();
        return true;
    }

    fn expect(p: *Parser, text: Str) Error!void {
        if (!try p.take(text)) return p.lexer.d.fail(p.tok.loc, "expected '{s}'", .{text});
    }

    fn identifier(p: *Parser) Error!Token {
        const t = p.tok;
        if (t.kind != .name) return p.lexer.d.fail(t.loc, "expected a name", .{});
        try p.advance();
        return t;
    }

    fn qualified(p: *Parser, sep: Str) Error!Str {
        const first = try p.identifier();
        if (!p.at(sep)) return first.text;
        var buf: List(u8) = .empty;
        try buf.appendSlice(p.a, first.text);
        while (try p.take(sep)) {
            try buf.appendSlice(p.a, sep);
            try buf.appendSlice(p.a, (try p.identifier()).text);
        }
        return buf.items;
    }

    // All parenthesized lists use the same comma and trailing-comma rules.
    fn args(p: *Parser, comptime T: type, comptime item: fn (*Parser) Error!T, kind: ContextKind, starter: StarterKind) Error![]const T {
        const open = p.tok.loc;
        try p.expectIn("(", kind.label());
        p.push(kind, open);
        defer p.pop();
        var items: List(T) = .empty;
        while (!p.at(")")) {
            if (p.tok.kind == .eof) return p.failClose(.none);
            try items.append(p.a, try item(p));
            if (!try p.take(",")) break;
        }
        try p.expectClose(starter);
        return items.items;
    }

    const Attributes = struct { native_only: bool = false, no_suspend: bool = false, export_name: ?Str = null, deprecated: ?Str = null, internal: ?Loc = null, scoped: ?Loc = null, docs: Str = "" };

    // DESIGN §15 and the suspension and placement contracts apply to both
    // functions and callback slots. Only declarations can name a C export.
    fn attributes(p: *Parser, declaration: bool) Error!Attributes {
        var attrs: Attributes = .{};
        p.in_attributes = declaration;
        defer p.in_attributes = false;
        while (p.at("@")) {
            const start = p.tok.loc;
            try p.advance();
            const attr = try p.identifier();
            if (eql(u8, attr.text, "native_only") and !attrs.native_only) {
                attrs.native_only = true;
            } else if (eql(u8, attr.text, "no_suspend") and !attrs.no_suspend) {
                attrs.no_suspend = true;
            } else if (declaration and eql(u8, attr.text, "internal") and attrs.internal == null) {
                attrs.internal = start;
            } else if (declaration and eql(u8, attr.text, "scoped") and attrs.scoped == null) {
                attrs.scoped = start;
            } else if (declaration and eql(u8, attr.text, "deprecated") and attrs.deprecated == null) {
                const open = p.tok.loc;
                try p.expectIn("(", "annotation");
                p.push(.attr_args, open);
                defer p.pop();
                if (p.tok.kind != .string) return p.lexer.d.fail(p.tok.loc, "expected a deprecation message", .{});
                attrs.deprecated = try p.string();
                try p.expectClose(.none);
            } else if (declaration and eql(u8, attr.text, "export") and attrs.export_name == null) {
                const open = p.tok.loc;
                try p.expectIn("(", "annotation");
                p.push(.attr_args, open);
                defer p.pop();
                try p.expectIn("c", "annotation");
                try p.expectIn(",", "annotation");
                if (p.tok.kind != .string) return p.lexer.d.fail(p.tok.loc, "expected an export name string", .{});
                attrs.export_name = try p.string();
                _ = try p.take(",");
                try p.expectClose(.none);
            } else return p.lexer.d.fail(attr.loc, "invalid or repeated function annotation '@{s}'", .{attr.text});
        }
        if (declaration) attrs.docs = try std.mem.join(p.a, "\n", p.docs.items);
        return attrs;
    }

    fn typeRef(p: *Parser) Error!model.TypeRef {
        try p.enter();
        defer p.depth -= 1;
        const loc = p.tok.loc;
        if (try p.take("#")) return p.tuple(loc, model.TypeRef, try p.args(model.TypeRef, typeRef, .tuple, .type_ref));
        if (p.at("@") or p.at("fn")) {
            const attrs = try p.attributes(false);
            try p.expect("fn");
            const params = try p.args(model.TypeRef, typeRef, .fn_type, .type_ref);
            try p.expectIn("->", "function type");
            const types = try std.mem.concat(p.a, model.TypeRef, &.{ params, &.{try p.typeRef()} });
            return .{ .loc = loc, .name = "fn", .args = types, .native_only = attrs.native_only, .no_suspend = attrs.no_suspend };
        }
        const name = try p.qualified(".");
        if (eql(u8, name, "BitArray") or eql(u8, name, "UtfCodepoint")) p.needs_bits = true;
        const params = if (p.at("(")) try p.args(model.TypeRef, typeRef, .type_args, .type_ref) else &.{};
        return .{ .loc = loc, .name = name, .args = params };
    }

    fn takeLabel(p: *Parser) Error!Str {
        var peek = p.lexer;
        if (p.tok.kind == .name and eql(u8, (try peek.next()).text, ":")) {
            const label = p.tok.text;
            if (!std.ascii.isLower(label[0])) return p.lexer.d.fail(p.tok.loc, "expected a lowercase label", .{});
            try p.advance();
            try p.advance();
            return label;
        }
        return "";
    }

    fn field(p: *Parser) Error!model.TypeRef {
        const label = try p.takeLabel();
        var ref = try p.typeRef();
        ref.label = label;
        return ref;
    }

    fn checkLabels(p: *Parser, items: anytype) Error!void {
        for (items, 0..) |item, i| {
            if (item.label.len == 0) {
                if (i > 0 and items[i - 1].label.len != 0) return p.lexer.d.fail(item.loc, "positional field after labelled field", .{});
                continue;
            }
            for (items[0..i]) |prev| if (eql(u8, item.label, prev.label)) return p.lexer.d.fail(item.loc, "duplicate label '{s}'", .{item.label});
        }
    }

    fn typeDecl(p: *Parser, public: bool) Error!model.TypeDecl {
        const name = try p.identifier();
        if (!std.ascii.isUpper(name.text[0])) {
            const hint: Str = if (std.ascii.isLower(name.text[0]))
                try std.fmt.allocPrint(p.lexer.d.allocator, "Type names must start with an uppercase letter (PascalCase). Try renaming '{s}' to '{s}'.", .{ name.text, try uppercaseFirst(p.lexer.d.allocator, name.text) })
            else
                "Type names must start with an uppercase letter (PascalCase).";
            return p.lexer.d.failWith(name.loc, "syntax_error", hint, "expected an uppercase type name", .{});
        }
        var params: std.StringArrayHashMapUnmanaged(void) = .empty;
        if (p.at("(")) {
            const open = p.tok.loc;
            try p.advance();
            p.push(.type_params, open);
            defer p.pop();
            while (true) {
                if (p.tok.kind == .eof) return p.failClose(.none);
                const t = p.tok;
                if (t.kind != .name or !std.ascii.isLower(t.text[0]))
                    return p.lexer.d.fail(t.loc, "expected a lowercase type parameter", .{});
                if ((try params.getOrPut(p.a, t.text)).found_existing)
                    return p.lexer.d.fail(t.loc, "duplicate type parameter '{s}'", .{t.text});
                try p.advance();
                if (!try p.take(",") or p.at(")")) break;
            }
            try p.expectClose(.name_or_attr);
        }
        if (try p.take("=")) {
            return .{ .loc = name.loc, .name = name.text, .public = public, .params = params.keys(), .variants = &.{}, .alias = try p.typeRef() };
        }
        const open = p.tok.loc;
        try p.expectIn("{", "type declaration");
        p.push(.type_decl, open);
        defer p.pop();
        var variants: List(model.Variant) = .empty;
        while (!p.at("}")) {
            if (p.tok.kind == .eof) return p.failClose(.none);
            const attrs = try p.attributes(true);
            if (attrs.native_only or attrs.no_suspend or attrs.export_name != null or attrs.internal != null or attrs.scoped != null)
                return p.lexer.d.fail(p.tok.loc, "invalid variant annotation", .{});
            const tag = try p.identifier();
            if (!std.ascii.isUpper(tag.text[0])) {
                const hint: Str = if (std.ascii.isLower(tag.text[0]))
                    try std.fmt.allocPrint(p.lexer.d.allocator, "Variant names must start with an uppercase letter (PascalCase); lowercase names are for functions and variables. Try renaming '{s}' to '{s}'.", .{ tag.text, try uppercaseFirst(p.lexer.d.allocator, tag.text) })
                else
                    "Variant names must start with an uppercase letter (PascalCase); lowercase names are for functions and variables.";
                return p.lexer.d.failWith(tag.loc, "syntax_error", hint, "variant names must start with an uppercase letter", .{});
            }
            const fields: []const model.TypeRef = if (p.at("(")) try p.args(model.TypeRef, field, .variant_fields, .type_ref) else &.{};
            try p.checkLabels(fields);
            try variants.append(p.a, .{ .loc = tag.loc, .name = tag.text, .fields = fields, .deprecated = attrs.deprecated, .docs = attrs.docs });
        }
        if (variants.items.len == 0) return p.lexer.d.fail(p.tok.loc, "expected a variant", .{});
        try p.advance();
        return .{ .loc = name.loc, .name = name.text, .public = public, .params = params.keys(), .variants = variants.items };
    }

    fn param(p: *Parser) Error!model.Param {
        return p.parameter(false);
    }

    fn namedParam(p: *Parser) Error!model.Param {
        return p.parameter(true);
    }

    fn parameter(p: *Parser, allow_label: bool) Error!model.Param {
        var borrowed = false;
        var noescape = false;
        while (try p.take("@")) {
            const attr = try p.identifier();
            if (eql(u8, attr.text, "borrow") and !borrowed) {
                borrowed = true;
            } else if (eql(u8, attr.text, "noescape") and !noescape) {
                noescape = true;
            } else return p.lexer.d.fail(attr.loc, "invalid or repeated parameter annotation '@{s}'", .{attr.text});
        }
        var name = try p.identifier();
        var label: Str = "";
        if (allow_label and p.tok.kind == .name) {
            if (!std.ascii.isLower(name.text[0])) return p.lexer.d.fail(name.loc, "expected a lowercase label", .{});
            label = name.text;
            name = try p.identifier();
        }
        const ty = if (try p.take(":")) try p.typeRef() else null;
        return .{ .loc = name.loc, .name = if (name.text[0] == '_') "_" else name.text, .label = label, .ty = ty, .borrowed = borrowed, .noescape = noescape };
    }

    fn function(p: *Parser, public: bool, attrs: Attributes) Error!model.FnDecl {
        const name = try p.identifier();
        if (std.ascii.isUpper(name.text[0])) {
            const hint = try std.fmt.allocPrint(p.lexer.d.allocator, "Function names must start with a lowercase letter; uppercase names are reserved for types and variants. Try renaming '{s}' to '{s}'.", .{ name.text, try lowercaseFirst(p.lexer.d.allocator, name.text) });
            return p.lexer.d.failWith(name.loc, "syntax_error", hint, "function names cannot start with an uppercase letter", .{});
        }
        const params = try p.args(model.Param, namedParam, .fn_params, .name_or_attr);
        try p.checkLabels(params);
        return .{
            .loc = name.loc,
            .name = name.text,
            .public = public,
            .internal = attrs.internal != null,
            .docs = attrs.docs,
            .deprecated = attrs.deprecated,
            .params = params,
            .result = if (try p.take("->")) try p.typeRef() else null,
            .body = try p.block(eql(u8, name.loc.path, "<flint/io>") or eql(u8, name.loc.path, "<flint/task>") or
                (!public and (model.actorPrimitive(name.loc.path, name.text) or model.supervisorPrimitive(name.loc.path, name.text))) or
                (!public and (eql(u8, name.loc.path, "<flint/channel>") or eql(u8, name.loc.path, "<flint/select>")) and std.mem.startsWith(u8, name.text, "chan_")) or
                attrs.no_suspend and ((!public and attrs.native_only) or
                (!public and eql(u8, name.loc.path, "<flint/list>") and (eql(u8, name.text, "restore") or eql(u8, name.text, "list_push"))) or
                (!public and eql(u8, name.loc.path, "<flint/dict>") and (eql(u8, name.text, "hash") or std.mem.startsWith(u8, name.text, "champ_"))) or
                model.runtimeModule(name.loc.path) != null or eql(u8, name.loc.path, "<flint/array>")), .function),
            .native_only = attrs.native_only,
            .no_suspend = attrs.no_suspend,
            .export_name = attrs.export_name,
        };
    }

    fn node(p: *Parser, loc: Loc, data: @FieldType(Expr, "data")) Error!*const Expr {
        const e = try p.a.create(Expr);
        e.* = .{ .loc = loc, .data = data };
        return e;
    }

    fn block(p: *Parser, allow_stub: bool, kind: ContextKind) Error!*const Expr {
        const loc = p.tok.loc;
        try p.expectIn("{", kind.label());
        p.push(kind, loc);
        defer p.pop();
        // Runtime declarations have no Flint body. The importer rejects stubs
        // from project sources before any trusted modules enter the program.
        if (allow_stub and try p.take("}")) return p.node(loc, .{ .block = &.{} });
        const body = try p.statements(loc);
        try p.expectClose(.none);
        return body;
    }

    // Only the failure arm evaluates the message. Keep the original spelling
    // of the failed test, including any operators lowered to calls or cases.
    fn assertionFailure(p: *Parser, loc: Loc, source: Str) Error!*const Expr {
        const length = source.len -| (p.lexer.rest.len + p.tok.text.len);
        const test_text = std.mem.trim(u8, source[0..length], " \t\r\n");
        return p.failureExpr(loc, "assert$", test_text, "");
    }

    fn failureExpr(p: *Parser, loc: Loc, name: Str, kind: Str, default_message: Str) Error!*const Expr {
        const message = if (try p.take("as")) try p.binary(9) else try p.node(loc, .{ .string = default_message });
        const values = try p.a.dupe(*const Expr, &.{ try p.node(loc, .{ .string = kind }), message });
        return p.node(loc, .{ .call = .{ .name = name, .args = values } });
    }

    fn statements(p: *Parser, loc: Loc) Error!*const Expr {
        var stmts: List(model.Statement) = .empty;
        while (!p.at("}")) {
            if (p.tok.kind == .eof) return p.failClose(.none);
            const start = p.tok.loc;
            const source = p.lexer.rest;
            if (try p.take("assert")) {
                const condition = try p.expression();
                const failure = try p.assertionFailure(start, source);
                const value = try p.logical(start, condition, try p.node(start, .{ .name = "Nil" }), failure);
                try stmts.append(p.a, .{ .loc = start, .binding = null, .value = value });
                continue;
            }
            // DESIGN §§14–15: use adds a final callback containing everything
            // up to the enclosing brace, including any subsequent use.
            if (try p.take("use")) {
                try p.enter();
                defer p.depth -= 1;
                var params: List(model.Param) = .empty;
                var patterns: List(struct { pattern: model.Pattern, name: Str }) = .empty;
                if (!p.at("<-")) while (true) {
                    if (p.at("@")) {
                        try params.append(p.a, try p.param());
                    } else {
                        const pat = try p.pattern();
                        const ty = if (try p.take(":")) try p.typeRef() else null;
                        const name = if (pat.data == .name and !std.ascii.isUpper(pat.data.name[0]) and std.mem.findScalar(u8, pat.data.name, '.') == null) pat.data.name else blk: {
                            const slot = try std.fmt.allocPrint(p.a, "0use{d}${d}", .{ pat.loc.line, pat.loc.column });
                            try patterns.append(p.a, .{ .pattern = pat, .name = slot });
                            break :blk slot;
                        };
                        try params.append(p.a, .{ .loc = pat.loc, .name = name, .ty = ty });
                    }
                    if (!try p.take(",")) break;
                };
                try p.expectIn("<-", "use statement");
                const provider = try p.expression();
                const target = if (provider.data == .name) try p.node(provider.loc, .{ .call = .{ .name = provider.data.name, .args = &.{} } }) else provider;
                if (target.data != .call or eql(u8, target.data.call.name, "panic$") or eql(u8, target.data.call.name, "echo$")) return p.lexer.d.fail(provider.loc, "expected a call after '<-'", .{});
                const call = target.data.call;
                var body = try p.statements(p.tok.loc);
                while (patterns.pop()) |item| {
                    const subject = try p.node(item.pattern.loc, .{ .name = item.name });
                    const arms = try p.a.dupe(model.Arm, &.{.{ .pattern = item.pattern, .body = body }});
                    body = try p.node(item.pattern.loc, .{ .match = .{ .value = subject, .arms = arms } });
                }
                const callback = try p.node(start, .{ .lambda = .{ .params = params.items, .body = body } });
                const values = try std.mem.concat(p.a, *const Expr, &.{ call.args, &.{callback} });
                const labels = if (call.labels.len == 0) call.labels else try std.mem.concat(p.a, Str, &.{ call.labels, &.{""} });
                const value = try p.node(provider.loc, .{ .call = .{ .name = call.name, .args = values, .labels = labels } });
                try stmts.append(p.a, .{ .loc = start, .binding = null, .value = value });
                break;
            }
            var binding: ?Str = null;
            var ty: ?model.TypeRef = null;
            if (try p.take("let")) {
                const assertion_source = p.lexer.rest;
                const asserted = try p.take("assert");
                const pat = try p.pattern();
                if (try p.take(":")) ty = try p.typeRef();
                try p.expectIn("=", "let binding");
                if (asserted or pat.data != .name or std.ascii.isUpper(pat.data.name[0]) or std.mem.findScalar(u8, pat.data.name, '.') != null) {
                    // A single case arm checks irrefutability and scopes the bindings.
                    try p.enter();
                    defer p.depth -= 1;
                    var rhs = try p.expression();
                    const failure = if (asserted) try p.assertionFailure(start, assertion_source) else null;
                    const final = p.at("}");
                    if (ty != null or final) {
                        try stmts.append(p.a, .{ .loc = start, .binding = "subject$", .ty = ty, .value = rhs });
                        rhs = try p.node(start, .{ .name = "subject$" });
                    }
                    const arms = try p.a.alloc(model.Arm, if (asserted) 2 else 1);
                    var body = if (final) rhs else try p.statements(p.tok.loc);
                    if (failure) |fail| {
                        // An irrefutable assertion is legal. Keep its failure
                        // arm type checked even when the optimizer removes it.
                        body = try p.node(start, .{ .block = try p.a.dupe(model.Statement, &.{
                            .{ .loc = start, .binding = "guard$", .value = try p.node(start, .{ .name = "True" }) },
                            .{ .loc = body.loc, .binding = null, .value = body },
                        }) });
                        arms[1] = .{ .pattern = .{ .loc = start, .data = .{ .name = "_" } }, .body = fail };
                    }
                    arms[0] = .{ .pattern = pat, .body = body };
                    const value = try p.node(start, .{ .match = .{ .value = rhs, .arms = arms } });
                    try stmts.append(p.a, .{ .loc = start, .binding = null, .value = value });
                    break;
                }
                binding = pat.data.name;
            }
            const value = try p.expression();
            try stmts.append(p.a, .{ .loc = start, .binding = binding, .ty = ty, .value = value });
        }
        if (stmts.items.len == 0)
            return p.lexer.d.fail(p.tok.loc, "expected a final expression", .{});
        return p.node(loc, .{ .block = stmts.items });
    }

    fn string(p: *Parser) Error!Str {
        const raw = p.tok.text[1 .. p.tok.text.len - 1];
        try p.advance();
        if (std.mem.findScalar(u8, raw, '\\') == null) return raw;
        const buf = try p.a.alloc(u8, raw.len);
        var n: usize = 0;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            if (raw[i] != '\\') {
                buf[n] = raw[i];
                n += 1;
                continue;
            }
            i += 1;
            if (raw[i] == 'u') {
                const code = unicodeEscape(raw[i..]).?; // Validated by Lexer.next.
                n += std.unicode.utf8Encode(code.scalar, buf[n..]) catch unreachable;
                i += code.len - 1;
                continue;
            }
            buf[n] = switch (raw[i]) {
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => raw[i],
            };
            n += 1;
        }
        return buf[0..n];
    }

    fn floatBits(p: *Parser, negative: bool) Error!i64 {
        const t = p.tok;
        const text = if (std.mem.findScalar(u8, t.text, '_') != null) blk: {
            const buf = try p.a.alloc(u8, t.text.len);
            var n: usize = 0;
            for (t.text) |ch| {
                if (ch == '_') continue;
                buf[n] = ch;
                n += 1;
            }
            break :blk buf[0..n];
        } else t.text;
        const value = std.fmt.parseFloat(f64, text) catch return p.lexer.d.fail(t.loc, "invalid Float literal", .{});
        if (!std.math.isFinite(value)) return p.lexer.d.fail(t.loc, "Float literal out of range", .{});
        try p.advance();
        return @bitCast(if (negative) -value else value);
    }

    fn integer(p: *Parser, negative: bool) Error!i64 {
        const t = p.tok;
        if (t.kind != .number or t.isFloat()) return p.lexer.d.fail(t.loc, "expected an integer", .{});
        const base = radix(t.text);
        const digits = if (base == 10) t.text else std.mem.trimStart(u8, t.text[2..], "_");
        const magnitude = std.fmt.parseUnsigned(u64, digits, base) catch return p.lexer.d.fail(t.loc, "Int literal out of range", .{});
        const signed: i128 = if (negative) -@as(i128, magnitude) else magnitude;
        const value = std.math.cast(i64, signed) orelse return p.lexer.d.fail(t.loc, "Int literal out of range", .{});
        try p.advance();
        return value;
    }

    // DESIGN, “Build immutable lists in forward order with bounded stack use”:
    // map matches and builds the same cells. Use names source can't spell,
    // keeping the head before the shared tail in ordinary argument order.
    fn list(p: *Parser, loc: Loc, comptime T: type, comptime item: fn (*Parser) Error!T) Error!T {
        if (p.tok.kind == .eof) return p.failClose(.none);
        if (try p.take("]")) {
            if (T == model.Pattern) return .{ .loc = loc, .data = .{ .constructor = .{ .name = "List$Nil", .args = &.{} } } };
            return p.node(loc, .{ .call = .{ .name = "List$Nil", .args = &.{} } });
        }
        const fields = try p.a.alloc(T, 2);
        fields[0] = try item(p);
        if (!p.at("]")) try p.expectListCommaOrClose(if (T == model.Pattern) .pattern else .expr);
        if (try p.take("..")) {
            fields[1] = if (T == model.Pattern and (p.at("]") or p.at(",")))
                .{ .loc = p.tok.loc, .data = .{ .name = "_" } }
            else
                try item(p);
            _ = try p.take(",");
            try p.expectListSpreadClose();
        } else {
            // Even a flat literal adds one AST level per cell to later passes.
            try p.enter();
            defer p.depth -= 1;
            fields[1] = try p.list(p.tok.loc, T, item);
        }
        if (T == model.Pattern) return .{ .loc = loc, .data = .{ .constructor = .{ .name = "List$Cons", .args = fields } } };
        return p.node(loc, .{ .call = .{ .name = "List$Cons", .args = fields } });
    }

    // Each arity has its own unspellable single-variant generic type.
    fn tuple(p: *Parser, loc: Loc, comptime T: type, fields: []const T) Error!T {
        if (fields.len > 64) return p.lexer.d.fail(loc, "at most 64 fields per tuple", .{});
        const name = try std.fmt.allocPrint(p.a, "Tuple${d}", .{fields.len});
        if (T == model.TypeRef) return .{ .loc = loc, .name = name, .args = fields };
        if (T == model.Pattern) return .{ .loc = loc, .data = .{ .constructor = .{ .name = name, .args = fields } } };
        return p.node(loc, .{ .call = .{ .name = name, .args = fields } });
    }

    const BitKind = enum { int, float, bits, string, codepoint };
    const BitOptions = struct { kind: BitKind, size: *const Expr, flags: i64 };

    // Pattern widths can only depend on integer arithmetic and names in
    // scope before the segment, never on an arbitrary effectful call.
    fn validWidth(e: *const Expr) bool {
        return switch (e.data) {
            .int, .name => true,
            .binary => |x| switch (x.op) {
                .add, .sub, .mul, .div, .rem => validWidth(x.lhs) and validWidth(x.rhs),
                else => false,
            },
            .block => |xs| xs.len == 1 and xs[0].binding == null and validWidth(xs[0].value),
            else => false,
        };
    }

    fn bitOptions(p: *Parser, loc: Loc, default: BitKind, matching: bool) Error!BitOptions {
        var kind: ?BitKind = null;
        var bytes = false;
        var encoding: i64 = 0;
        var little: ?bool = null;
        var signed: ?bool = null;
        var size: ?*const Expr = null;
        var unit: ?i64 = null;
        const d = p.lexer.d;
        if (try p.take(":")) while (true) {
            const at_opt = p.tok.loc;
            if (p.tok.kind == .number or p.at("size")) {
                if (size != null) return d.fail(at_opt, "duplicate bit array size", .{});
                if (try p.take("size")) {
                    const open = p.tok.loc;
                    try p.expectIn("(", "bit array");
                    p.push(.parens, open);
                    defer p.pop();
                    size = try p.expression();
                    try p.expectClose(.none);
                } else size = try p.node(at_opt, .{ .int = try p.integer(false) });
            } else if (try p.take("unit")) {
                if (unit != null) return d.fail(at_opt, "duplicate bit array unit", .{});
                const open = p.tok.loc;
                try p.expectIn("(", "bit array");
                p.push(.parens, open);
                defer p.pop();
                unit = try p.integer(false);
                if (unit.? < 1 or unit.? > 256) return d.fail(at_opt, "bit array unit must be between 1 and 256", .{});
                try p.expectClose(.none);
            } else if (p.at("big") or p.at("little") or p.at("native")) {
                if (little != null) return d.fail(at_opt, "conflicting bit array endianness", .{});
                little = !p.at("big"); // Both supported targets are little endian.
                try p.advance();
            } else if (p.at("signed") or p.at("unsigned")) {
                if (signed != null) return d.fail(at_opt, "conflicting bit array signedness", .{});
                signed = p.at("signed");
                try p.advance();
            } else {
                if (kind != null) return d.fail(at_opt, "conflicting bit array segment types", .{});
                bytes = p.at("bytes");
                if (p.at("int")) {
                    kind = .int;
                } else if (p.at("float")) {
                    kind = .float;
                } else if (p.at("bits") or bytes) {
                    kind = .bits;
                } else {
                    if (p.at("utf16") or p.at("utf16_codepoint")) {
                        encoding = 2048;
                    } else if (p.at("utf32") or p.at("utf32_codepoint")) {
                        encoding = 4096;
                    } else if (!p.at("utf8") and !p.at("utf8_codepoint")) {
                        return d.fail(at_opt, "unknown bit array option '{s}'", .{p.tok.text});
                    }
                    kind = if (std.mem.endsWith(u8, p.tok.text, "_codepoint")) .codepoint else .string;
                }
                try p.advance();
            }
            if (!try p.take("-")) break;
        };
        const k = kind orelse default;
        if (!matching and (signed != null or bytes)) return d.fail(loc, "signedness and bytes are only allowed in bit array patterns", .{});
        if (signed != null and k != .int) return d.fail(loc, "only integer segments allow signedness", .{});
        if (little != null and k != .int and k != .float and encoding == 0) return d.fail(loc, "invalid endianness for bit array segment", .{});
        if (unit != null and size == null) return d.fail(loc, "bit array unit requires a size", .{});
        if (matching and k == .string and default != .string) return d.fail(loc, "UTF string patterns require a string literal", .{});
        if (size) |n| {
            if (k == .string or k == .codepoint) return d.fail(loc, "UTF segments cannot have a size", .{});
            if (matching) {
                try p.checkDepth(n, p.depth);
                if (!validWidth(n)) return d.fail(n.loc, "expected an integer size expression in bit array pattern", .{});
                if (n.data == .int and n.data.int <= 0) return d.fail(n.loc, "bit array pattern size must be positive", .{});
            }
            if (k == .float and n.data == .int) switch (n.data.int) {
                16, 32, 64 => {},
                else => return d.fail(n.loc, "float segment size must be 16, 32 or 64", .{}),
            };
            if (k == .bits) size = try p.node(n.loc, .{ .call = .{ .name = model.bit_prefix ++ "explicit_size", .args = try p.a.dupe(*const Expr, &.{n}) } });
        } else {
            if (matching and k == .bits and p.at(",")) {
                var peek = p.lexer;
                if (!eql(u8, (try peek.next()).text, ">>")) return d.fail(loc, "non-final bit array pattern segment requires a size", .{});
            }
            size = try p.node(loc, .{ .int = switch (k) {
                .int => 8,
                .float => 64,
                .bits => -1,
                .string, .codepoint => 0,
            } });
        }
        var flags: i64 = unit orelse if (bytes) @as(i64, 8) else 1;
        if (little orelse false) flags += 512;
        if (signed orelse false) flags += 1024;
        return .{ .kind = k, .size = size.?, .flags = flags + encoding };
    }

    fn bitArray(p: *Parser, loc: Loc, comptime T: type) Error!T {
        p.needs_bits = true;
        p.push(.bit_array, loc);
        defer p.pop();
        const matching = T == model.Pattern;
        var segments: List(model.Pattern) = .empty;
        var acc = if (matching) {} else try p.node(loc, .{ .call = .{ .name = model.bit_prefix ++ "empty", .args = &.{} } });
        while (!p.at(">>")) {
            if (p.tok.kind == .eof) return p.failClose(.none);
            const start = p.tok.loc;
            if (matching and p.at("<<")) return p.lexer.d.fail(start, "nested bit array patterns are not allowed", .{});
            const value = if (matching) try p.pattern() else try p.expression();
            const inner = if (matching and value.data == .constructor and eql(u8, value.data.constructor.name, "Alias$")) value.data.constructor.args[0] else value;
            const default: BitKind = if (inner.data == .string) .string else if (inner.data == .float or (!matching and inner.data == .neg and inner.data.neg.data == .float)) .float else .int;
            const opt = try p.bitOptions(start, default, matching);
            const name = switch (opt.kind) {
                inline else => |kind| model.bit_prefix ++ (if (matching) "read_" else "push_") ++ @tagName(kind),
            };
            if (matching) {
                const fields = try p.a.dupe(model.Pattern, &.{ value, .{ .loc = start, .data = .{ .int = opt.flags } } });
                try segments.append(p.a, .{ .loc = start, .data = .{ .constructor = .{ .name = name, .args = fields, .bit_size = opt.size } } });
            } else {
                const flags = try p.node(start, .{ .int = opt.flags });
                const fields = try p.a.dupe(*const Expr, &.{ acc, value, opt.size, flags });
                acc = try p.node(start, .{ .call = .{ .name = name, .args = fields } });
            }
            if (!try p.take(",")) break;
        }
        try p.expectClose(if (matching) .pattern else .expr);
        if (matching) return .{ .loc = loc, .data = .{ .constructor = .{ .name = "Bits$", .args = segments.items } } };
        return acc;
    }

    fn pattern(p: *Parser) Error!model.Pattern {
        try p.enter();
        defer p.depth -= 1;
        const inner = try p.patternAtom();
        if (!try p.take("as")) return inner;
        const alias = try p.identifier();
        if (std.ascii.isUpper(alias.text[0])) return p.lexer.d.fail(alias.loc, "invalid alias", .{});
        const fields = try p.a.dupe(model.Pattern, &.{ inner, .{ .loc = alias.loc, .data = .{ .name = alias.text } } });
        return .{ .loc = inner.loc, .data = .{ .constructor = .{ .name = "Alias$", .args = fields } } };
    }

    fn patternAtom(p: *Parser) Error!model.Pattern {
        const loc = p.tok.loc;
        if (try p.take("<<")) return p.bitArray(loc, model.Pattern);
        if (try p.take("#")) return p.tuple(loc, model.Pattern, try p.args(model.Pattern, pattern, .tuple, .pattern));
        if (try p.take("[")) {
            p.push(.list, loc);
            defer p.pop();
            return p.list(loc, model.Pattern, pattern);
        }
        if (p.at("else"))
            return p.lexer.d.failWith(loc, "syntax_error", "Use '_' as the catch-all pattern in a case arm, not 'else'.", "unexpected 'else' in pattern", .{});
        if (p.tok.kind == .string) {
            const literal: model.Pattern = .{ .loc = loc, .data = .{ .string = try p.string() } };
            var lookahead = p.lexer;
            const left: ?model.Pattern = if (p.at("as") and (try lookahead.next()).kind == .name and eql(u8, (try lookahead.next()).text, "<>")) blk: {
                try p.advance();
                const alias = try p.identifier();
                if (!std.ascii.isLower(alias.text[0])) return p.lexer.d.fail(alias.loc, "invalid alias", .{});
                break :blk .{ .loc = alias.loc, .data = .{ .name = alias.text } };
            } else null;
            if (!try p.take("<>")) return literal;
            const suffix = try p.identifier();
            if (std.ascii.isUpper(suffix.text[0])) return p.lexer.d.fail(suffix.loc, "invalid suffix binding", .{});
            const fields = try p.a.alloc(model.Pattern, if (left == null) 2 else 3);
            fields[0] = literal;
            fields[1] = .{ .loc = suffix.loc, .data = .{ .name = if (suffix.text[0] == '_') "_" else suffix.text } };
            if (left) |binding| fields[2] = binding;
            return .{ .loc = loc, .data = .{ .constructor = .{ .name = "Prefix$", .args = fields } } };
        }
        const negative = try p.take("-");
        if (p.tok.isFloat()) return .{ .loc = loc, .data = .{ .float = try p.floatBits(negative) } };
        if (negative or p.tok.kind == .number) return .{ .loc = loc, .data = .{ .int = try p.integer(negative) } };
        const name = try p.qualified(".");
        // A named discard documents the ignored value but introduces no
        // binding, even when the same spelling appears twice in a pattern.
        if (!p.at("(")) return .{ .loc = loc, .data = .{ .name = if (name[0] == '_') "_" else name } };
        var labels: List(Str) = .empty;
        var rest = false;
        const fields = try p.arguments(model.Pattern, &labels, &rest);
        return .{ .loc = loc, .data = .{ .constructor = .{ .name = name, .args = fields, .labels = labels.items, .rest = rest } } };
    }

    fn subjects(p: *Parser, comptime T: type, comptime item: fn (*Parser) Error!T, count: *usize) Error!T {
        const loc = p.tok.loc;
        const first = try item(p);
        count.* = 1;
        if (!p.at(",")) return first;
        var fields: List(T) = .empty;
        try fields.append(p.a, first);
        while (try p.take(",")) try fields.append(p.a, try item(p));
        count.* = fields.items.len;
        return p.tuple(loc, T, fields.items);
    }

    // Check syntax that ordinary expression lowering erases before validGuard.
    fn caseGuard(p: *Parser) Error!*const Expr {
        var lexer = p.lexer;
        var token = p.tok;
        var can_call = false;
        while (token.kind != .eof and !eql(u8, token.text, "->")) : (token = try lexer.next()) {
            if (eql(u8, token.text, "|>") or (eql(u8, token.text, "(") and !can_call))
                return p.lexer.d.fail(token.loc, "invalid case guard", .{});
            can_call = token.kind == .name or eql(u8, token.text, "#");
        }
        return p.expression();
    }

    fn match(p: *Parser) Error!*const Expr {
        const loc = p.tok.loc;
        try p.advance();
        var arity: usize = undefined;
        const value = try p.subjects(*const Expr, expression, &arity);
        const open = p.tok.loc;
        try p.expectIn("{", "case expression");
        p.push(.case_expr, open);
        defer p.pop();
        var arms: List(model.Arm) = .empty;
        while (!p.at("}")) {
            if (p.tok.kind == .eof) return p.failClose(.none);
            const first = arms.items.len;
            while (true) {
                var count: usize = undefined;
                const pat = try p.subjects(model.Pattern, pattern, &count);
                if (count != arity) return p.lexer.d.fail(pat.loc, "wrong number of case patterns", .{});
                try arms.append(p.a, .{ .pattern = pat, .body = undefined });
                if (!try p.take("|")) break;
            }
            // Downstream passes visit the shared body once per alternative.
            // Limit nested expansion to ten doublings (see expr.arm_depth).
            const extra = 24 * @as(usize, std.math.log2_int_ceil(usize, arms.items.len - first));
            p.depth += extra;
            defer p.depth -= extra;
            const guard_loc = p.tok.loc;
            const condition = if (try p.take("if")) try p.caseGuard() else null;
            try p.expectCaseArrow();
            var body = try p.expression();
            if (condition) |test_expr| body = try p.node(guard_loc, .{ .block = try p.a.dupe(model.Statement, &.{
                .{ .loc = guard_loc, .binding = "guard$", .value = test_expr },
                .{ .loc = body.loc, .binding = null, .value = body },
            }) });
            for (arms.items[first..]) |*arm| arm.body = body;
        }
        if (arms.items.len == 0) return p.lexer.d.fail(p.tok.loc, "expected a case arm", .{});
        try p.advance();
        return p.node(loc, .{ .match = .{ .value = value, .arms = arms.items } });
    }

    fn taskMember(p: *Parser, name: Str) Str {
        for (p.tasks) |imp| {
            if (!eql(u8, imp.name, "flint/task")) continue;
            if (std.mem.findScalar(u8, name, '.')) |dot| {
                if (eql(u8, name[0..dot], imp.qualifier() orelse continue)) return name[dot + 1 ..];
            } else for (imp.members) |item| if (!item.is_type and eql(u8, item.alias, name)) return item.name;
        }
        return "";
    }

    fn arguments(p: *Parser, comptime T: type, labels: *List(Str), rest: ?*bool) Error![]const T {
        const kind: ContextKind = if (T == model.Pattern) .ctor_pattern else .call_args;
        const starter: StarterKind = if (T == model.Pattern) .pattern else .expr;
        const open = p.tok.loc;
        try p.expectIn("(", kind.label());
        p.push(kind, open);
        defer p.pop();
        var items: List(T) = .empty;
        while (!p.at(")")) {
            if (p.tok.kind == .eof) return p.failClose(.none);
            const loc = p.tok.loc;
            const spread = try p.take("..");
            if (spread) {
                p.named_args = true;
                if (rest) |r| {
                    r.* = true;
                    _ = try p.take(",");
                    break;
                }
                if (items.items.len != 0) return p.lexer.d.fail(loc, "record update base must come first", .{});
            }
            const label = if (spread) ".." else try p.takeLabel();
            if (label.len != 0) {
                p.named_args = true;
                if (labels.items.len == 0) try labels.appendNTimes(p.a, "", items.items.len);
                try labels.append(p.a, label);
            } else if (labels.items.len != 0) return p.lexer.d.fail(loc, "positional argument after labelled argument", .{});
            const shorthand = !spread and label.len != 0 and (p.at(",") or p.at(")"));
            const item: T = if (T == model.Pattern)
                (if (shorthand) .{ .loc = loc, .data = .{ .name = label } } else try p.pattern())
            else if (shorthand) try p.node(loc, .{ .name = label }) else try p.expression();
            try items.append(p.a, item);
            if (!try p.take(",")) break;
        }
        try p.expectClose(starter);
        return items.items;
    }

    fn callArgs(p: *Parser, name: Str, piped: bool, labels: *List(Str)) Error![]const *const Expr {
        const task = p.taskMember(name);
        if (!(eql(u8, task, "map_limit") or eql(u8, task, "try_map_limit")))
            return p.arguments(*const Expr, labels, null);
        // DESIGN §17 requires a labelled limit even when piping the list.
        const open = p.tok.loc;
        try p.expectIn("(", "call arguments");
        p.push(.call_args, open);
        defer p.pop();
        const values = try p.a.alloc(*const Expr, if (piped) 2 else 3);
        for (values[0 .. values.len - 1]) |*value| {
            value.* = try p.expression();
            try p.expectIn(",", "call arguments");
        }
        try p.expectIn("concurrency", "call arguments");
        try p.expectIn(":", "call arguments");
        values[values.len - 1] = try p.expression();
        _ = try p.take(",");
        try p.expectClose(.expr);
        return values;
    }

    // DESIGN §17: defer each expression until a worker claims its index.
    // All arms return the same type, so fixed groups can
    // share map's admission, cancellation and capture checks without a
    // second scheduler. The final arm covers the last generated index.
    // DESIGN §17: task.all { e1, e2 } becomes a scope that starts one child
    // per expression, in source order, and awaits them into a tuple:
    //
    //   task.scope(fn(0s) {
    //     let 0h0 = task.start(0s, fn() { e1 })
    //     let 0h1 = task.start(0s, fn() { e2 })
    //     #(task.await(0h0), task.await(0h1))
    //   })
    //
    // try_all wraps each child in fail_fast, which reports the first Error
    // the scope observes and stops admitting work. The body then returns
    // Result(#(..), TryTaskFailure(e)) so the scope can attach teardown
    // reports after joining. settle wraps any scope runtime failure.
    fn taskGroup(p: *Parser, loc: Loc, open: Loc, name: Str) Error!*const Expr {
        p.push(.task_group, open);
        defer p.pop();
        var items: List(*const Expr) = .empty;
        while (!p.at("}")) {
            if (p.tok.kind == .eof) return p.failClose(.none);
            try items.append(p.a, try p.expression());
            if (!try p.take(",")) break;
        }
        try p.expectClose(.expr);
        if (items.items.len == 0) return p.lexer.d.fail(loc, "expected a task expression", .{});
        const qualifier = name[0 .. std.mem.findScalarLast(u8, name, '.').? + 1];
        const fallible = std.mem.endsWith(u8, name, ".try_all");
        const member = struct {
            fn get(a: std.mem.Allocator, q: Str, m: Str) !Str {
                return std.mem.concat(a, u8, &.{ q, m });
            }
        }.get;
        const n = items.items.len;
        const handles = try p.a.alloc(Str, n);
        const stmts = try p.a.alloc(model.Statement, n + 1);
        const owner = try p.node(loc, .{ .name = "0group" });
        for (items.items, handles, stmts[0..n], 0..) |item, *h, *stmt, i| {
            h.* = try std.fmt.allocPrint(p.a, "0child{d}", .{i});
            const body = if (fallible)
                try p.node(loc, .{ .call = .{ .name = "0:flint/task.fail_fast", .args = try p.a.dupe(*const Expr, &.{item}) } })
            else
                item;
            const work = try p.node(loc, .{ .lambda = .{ .params = &.{}, .body = body } });
            stmt.* = .{ .loc = loc, .binding = h.*, .value = try p.node(loc, .{ .call = .{
                .name = try member(p.a, qualifier, "start"),
                .args = try p.a.dupe(*const Expr, &.{ owner, work }),
            } }) };
        }
        const await_name = try member(p.a, qualifier, "await");
        const tuple_name = try std.fmt.allocPrint(p.a, "Tuple${d}", .{n});
        var tail: *const Expr = undefined;
        if (!fallible) {
            const values = try p.a.alloc(*const Expr, n);
            for (values, handles) |*v, h|
                v.* = try p.node(loc, .{ .call = .{ .name = await_name, .args = try p.a.dupe(*const Expr, &.{try p.node(loc, .{ .name = h })}) } });
            tail = try p.node(loc, .{ .call = .{ .name = tuple_name, .args = values } });
        } else {
            // Synthesized nodes sit at the group token (see extract.zig).
            // Build the success tuple, then wrap it in one case per child
            // from the last to the first. Each Error arm discards the
            // handles that have not been awaited yet.
            const values = try p.a.alloc(*const Expr, n);
            for (values, 0..) |*v, i| v.* = try p.node(loc, .{ .name = try std.fmt.allocPrint(p.a, "0value{d}", .{i}) });
            tail = try p.node(loc, .{ .call = .{ .name = "Ok", .args = try p.a.dupe(*const Expr, &.{try p.node(loc, .{ .call = .{ .name = tuple_name, .args = values } })}) } });
            var i = n;
            while (i != 0) {
                i -= 1;
                                const err = try p.node(loc, .{ .call = .{ .name = "Error", .args = try p.a.dupe(*const Expr, &.{try p.node(loc, .{ .name = "0error" })}) } });
                const fail = try p.a.alloc(model.Statement, n - i);
                for (fail[0 .. n - i - 1], handles[i + 1 ..]) |*stmt, h| stmt.* = .{ .loc = loc, .binding = null, .value = try p.node(loc, .{ .call = .{
                    .name = try member(p.a, qualifier, "discard"),
                    .args = try p.a.dupe(*const Expr, &.{try p.node(loc, .{ .name = h })}),
                } }) };
                fail[n - i - 1] = .{ .loc = loc, .binding = null, .value = err };
                const ok = try p.a.dupe(model.Pattern, &.{.{ .loc = loc, .data = .{ .name = values[i].data.name } }});
                const bad = try p.a.dupe(model.Pattern, &.{.{ .loc = loc, .data = .{ .name = "0error" } }});
                const arms = try p.a.dupe(model.Arm, &.{
                    .{ .pattern = .{ .loc = loc, .data = .{ .constructor = .{ .name = "Ok", .args = ok } } }, .body = tail },
                    .{ .pattern = .{ .loc = loc, .data = .{ .constructor = .{ .name = "Error", .args = bad } } }, .body = try p.node(loc, .{ .block = fail }) },
                });
                const awaited = try p.node(loc, .{ .call = .{ .name = await_name, .args = try p.a.dupe(*const Expr, &.{try p.node(loc, .{ .name = handles[i] })}) } });
                tail = try p.node(loc, .{ .match = .{ .value = awaited, .arms = arms } });
            }
        }
        stmts[n] = .{ .loc = loc, .binding = null, .value = tail };
        const params = try p.a.dupe(model.Param, &.{.{ .loc = loc, .name = "0group", .ty = null }});
        const body = try p.node(loc, .{ .block = stmts });
        const lambda = try p.node(loc, .{ .lambda = .{ .params = params, .body = body } });
        const scope = try p.node(loc, .{ .call = .{ .name = try member(p.a, qualifier, "scope"), .args = try p.a.dupe(*const Expr, &.{lambda}) } });
        if (!fallible) return scope;
        return p.node(loc, .{ .call = .{ .name = "0:flint/task.settle", .args = try p.a.dupe(*const Expr, &.{scope}) } });
    }

    fn namedCall(p: *Parser, loc: Loc, name: Str, input: ?*const Expr) Error!*const Expr {
        var labels: List(Str) = .empty;
        const parens = p.at("(");
        const args_in = if (parens) try p.callArgs(name, input != null, &labels) else &.{};
        var hole: ?usize = null;
        for (args_in, 0..) |arg, i| {
            if (arg.data != .name or !eql(u8, arg.data.name, "_")) continue;
            if (hole != null) return p.lexer.d.fail(arg.loc, "only one capture hole is allowed", .{});
            hole = i;
        }
        const index = hole orelse {
            if (input != null and labels.items.len != 0) {
                // The input can move to a later slot, but its effects must
                // still precede the explicit arguments of the call.
                try labels.insert(p.a, 0, "|>");
                const values = try std.mem.concat(p.a, *const Expr, &.{ &.{try p.node(loc, .{ .name = "0capture" })}, args_in });
                const body = try p.node(loc, .{ .call = .{ .name = name, .args = values, .labels = labels.items, .piped = true } });
                return p.node(loc, .{ .block = try p.a.dupe(model.Statement, &.{
                    .{ .loc = loc, .binding = "0capture", .value = input.? },
                    .{ .loc = loc, .binding = null, .value = body },
                }) });
            }
            const values = if (input) |v| try std.mem.concat(p.a, *const Expr, &.{ &.{v}, args_in }) else args_in;
            return p.node(loc, .{ .call = .{ .name = name, .args = values, .labels = labels.items, .piped = input != null and parens } });
        };
        const at_hole = args_in[index].loc;
        const values = try p.a.dupe(*const Expr, args_in);
        const first = index == 0 and (labels.items.len == 0 or labels.items[0].len == 0);
        values[index] = if (first and input != null) input.? else try p.node(at_hole, .{ .name = "0capture" });
        const body = try p.node(loc, .{ .call = .{ .name = name, .args = values, .labels = labels.items } });
        if (input) |v| {
            if (first) return body;
            // DESIGN §14: even a reordered pipe evaluates its input first.
            return p.node(loc, .{ .block = try p.a.dupe(model.Statement, &.{
                .{ .loc = at_hole, .binding = "0capture", .value = v },
                .{ .loc = loc, .binding = null, .value = body },
            }) });
        }
        const params = try p.a.dupe(model.Param, &.{.{ .loc = at_hole, .name = "0capture", .ty = null }});
        return p.node(loc, .{ .lambda = .{ .params = params, .body = body } });
    }

    // The two Bool patterns constrain the subject and the constant branch
    // constrains the result. Only the selected branch evaluates its body.
    fn logical(p: *Parser, loc: Loc, subject: *const Expr, yes: *const Expr, no: *const Expr) Error!*const Expr {
        const arms = try p.a.dupe(model.Arm, &.{
            .{ .pattern = .{ .loc = loc, .data = .{ .name = "True" } }, .body = yes },
            .{ .pattern = .{ .loc = loc, .data = .{ .name = "False" } }, .body = no },
        });
        return p.node(loc, .{ .match = .{ .value = subject, .arms = arms } });
    }

    // Gleam parses the value as a full expression but the optional message
    // as one operand. A following pipe belongs to the value, not the message.
    fn echoExpr(p: *Parser, loc: Loc, value: *const Expr) Error!*const Expr {
        const args_out = if (try p.take("as"))
            try p.a.dupe(*const Expr, &.{ value, try p.binary(9) })
        else
            try p.a.dupe(*const Expr, &.{value});
        p.needs_echo = true;
        return p.node(loc, .{ .call = .{ .name = "echo$", .args = args_out } });
    }

    fn primary(p: *Parser) Error!*const Expr {
        const loc = p.tok.loc;
        if (try p.take("<<")) return p.bitArray(loc, *const Expr);
        if (p.at("panic") or p.at("todo")) {
            const kind = p.tok.text;
            const todo = p.at("todo");
            if (todo) try p.todos.append(p.a, loc);
            try p.advance();
            return p.failureExpr(loc, "panic$", kind, if (todo) "`todo` expression evaluated. This code has not yet been implemented." else "`panic` expression evaluated.");
        }
        if (try p.take("echo")) return p.echoExpr(loc, try p.expression());
        if (try p.take("#")) return p.tuple(loc, *const Expr, try p.args(*const Expr, expression, .tuple, .expr));
        if (try p.take("[")) {
            p.push(.list, loc);
            defer p.pop();
            return p.list(loc, *const Expr, expression);
        }
        if (try p.take("!")) return p.logical(loc, try p.binary(9), try p.node(loc, .{ .name = "False" }), try p.node(loc, .{ .name = "True" }));
        if (try p.take("-")) {
            // DESIGN §14: negation may trap. Keep the operator except for
            // minInt, whose positive magnitude has no Int representation.
            const child = if (p.tok.kind == .number) blk: {
                const digits = p.tok.loc;
                if (p.tok.isFloat()) break :blk try p.node(digits, .{ .float = try p.floatBits(false) });
                const signed = try p.integer(true);
                if (signed == std.math.minInt(i64)) return p.node(loc, .{ .int = signed });
                break :blk try p.node(digits, .{ .int = -signed });
            } else try p.binary(9);
            return p.node(loc, .{ .neg = child });
        }
        if (p.at("case")) return p.match();
        if (try p.take("unsafe")) return p.node(loc, .{ .unsafe_block = try p.block(false, .block) });
        if (try p.take("fn")) return p.node(loc, .{ .lambda = .{
            .params = try p.args(model.Param, param, .fn_params, .name_or_attr),
            .result = if (try p.take("->")) try p.typeRef() else null,
            .body = try p.block(false, .block),
        } });
        if (p.at("{")) return p.block(false, .block);
        if (try p.take("(")) {
            p.push(.parens, loc);
            defer p.pop();
            const e = try p.expression();
            try p.expectClose(.none);
            return e;
        }
        if (p.at("if"))
            return p.lexer.d.failWith(loc, "syntax_error", "Flint has no 'if'/'else' expressions; use 'case' instead (for example: case cond { True -> a False -> b }). 'if' is only used for guards in case arms.", "unexpected 'if' outside a case guard", .{});
        if (p.at("else"))
            return p.lexer.d.failWith(loc, "syntax_error", "Flint has no 'if'/'else' expressions; use 'case' with arms for each branch instead.", "unexpected 'else'", .{});
        switch (p.tok.kind) {
            .number => return p.node(loc, if (p.tok.isFloat()) .{ .float = try p.floatBits(false) } else .{ .int = try p.integer(false) }),
            .string => return p.node(loc, .{ .string = try p.string() }),
            .name => {
                var name = (try p.identifier()).text;
                if (p.at(".")) {
                    var peek = p.lexer;
                    if ((try peek.next()).kind == .name) {
                        try p.advance();
                        name = try std.mem.concat(p.a, u8, &.{ name, ".", (try p.identifier()).text });
                        p.named_args = true;
                    }
                }
                if (p.at("{") and std.mem.findScalar(u8, name, '.') != null) {
                    const task = p.taskMember(name);
                    if (eql(u8, task, "all") or eql(u8, task, "try_all")) {
                        const open = p.tok.loc;
                        try p.advance();
                        return p.taskGroup(loc, open, name);
                    }
                }
                if (!p.at("(")) return p.node(loc, .{ .name = name });
                return p.namedCall(loc, name, null);
            },
            else => return p.lexer.d.fail(loc, "expected an expression", .{}),
        }
    }

    fn expression(p: *Parser) Error!*const Expr {
        return p.binary(1);
    }

    // Precedence climbing (Norvell, "Parsing Expressions by Recursive
    // Descent"): requiring a tighter RHS leaves ties to this loop, so a/b/c
    // groups as (a/b)/c. Preserve the operator token for trap diagnostics.
    fn binary(p: *Parser, minimum: u8) Error!*const Expr {
        try p.enter();
        defer p.depth -= 1;
        var lhs = try p.primary();
        while (true) {
            if (p.at("(") and !p.tok.after_newline) {
                const loc = p.tok.loc;
                const call = try p.namedCall(loc, "0callee", null);
                // f(other(), _)(input()) has the same evaluation order as
                // input() |> f(other(), _). Bind the input before the body,
                // never splice it at the hole after other() has run.
                if (lhs.data == .lambda and lhs.data.lambda.params.len == 1 and
                    eql(u8, lhs.data.lambda.params[0].name, "0capture") and
                    call.data == .call and call.data.call.args.len == 1 and call.data.call.labels.len == 0)
                {
                    lhs = try Expr.applyPipe(p.a, call.data.call.args[0], lhs);
                    continue;
                }
                // Bind the callee outside any capture lambda: factory()(x, _)
                // calls factory once, but evaluates x on every invocation.
                lhs = try p.node(loc, .{ .block = try p.a.dupe(model.Statement, &.{
                    .{ .loc = loc, .binding = "0callee", .value = lhs },
                    .{ .loc = loc, .binding = null, .value = call },
                }) });
                continue;
            }
            if (try p.take(".")) {
                const key = p.tok;
                if (key.kind != .number and key.kind != .name) return p.lexer.d.fail(key.loc, "expected a field or tuple index", .{});
                try p.advance();
                const name = try std.mem.concat(p.a, u8, &.{ "access$", key.text });
                lhs = try p.node(key.loc, .{ .call = .{ .name = name, .args = try p.a.dupe(*const Expr, &.{lhs}) } });
                continue;
            }
            if (minimum <= 5 and p.at("<>")) {
                const loc = p.tok.loc;
                try p.advance();
                const rhs = try p.binary(6);
                lhs = try p.node(loc, .{ .call = .{ .name = "concat$", .args = try p.a.dupe(*const Expr, &.{ lhs, rhs }) } });
                continue;
            }
            // Gleam compiler-core/src/ast.rs: pipe binds above comparisons
            // but below addition. Bind non-name callees after the input.
            if (minimum <= 6 and try p.take("|>")) {
                const target = p.tok.loc;
                lhs = if (try p.take("echo")) try p.echoExpr(target, lhs) else if (p.at("fn") or p.at("{") or p.at("case") or p.at("(")) try Expr.applyPipe(p.a, lhs, try p.primary()) else try p.namedCall(target, try p.qualified("."), lhs);
                continue;
            }
            if (p.at("||") or p.at("&&")) {
                const at_op = p.tok.loc;
                const conjunction = p.at("&&");
                const precedence: u8 = if (conjunction) 2 else 1;
                if (precedence < minimum) break;
                try p.advance();
                const right = try p.binary(precedence + 1);
                const constant = try p.node(at_op, .{ .name = if (conjunction) "False" else "True" });
                lhs = if (conjunction) try p.logical(at_op, lhs, right, constant) else try p.logical(at_op, lhs, constant, right);
                continue;
            }
            const op = operators.get(p.tok.text) orelse break;
            const level: u8 = switch (op) {
                .eq, .ne => 3,
                .lt, .le, .gt, .ge, .flt, .fle, .fgt, .fge => 4,
                .add, .sub, .fadd, .fsub => 7,
                .mul, .div, .rem, .fmul, .fdiv => 8,
            };
            if (level < minimum) break;
            if (op == .sub) {
                // Gleam 1.19.2 compiler-core/src/parse/lexer.rs (consume_normal)
                // lexes `-1` after whitespace as a number. Flint uses this
                // boundary only across lines, preserving count()-1. Neither
                // `- 1` nor `-x` starts a number, so both continue subtraction.
                if (p.tok.after_newline and p.lexer.rest.len != 0 and std.ascii.isDigit(p.lexer.rest[0])) break;
                // A negative pattern can also follow an arm on the same line.
                var peek = p.lexer;
                if ((try peek.next()).kind == .number and eql(u8, (try peek.next()).text, "->")) break;
            }
            const loc = p.tok.loc;
            try p.advance();
            const rhs = try p.binary(level + 1);
            if (op == .eq or op == .ne) p.needs_equal = true;
            lhs = try p.node(loc, .{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs } });
        }
        return lhs;
    }

    const operators = std.StaticStringMap(model.Operator).initComptime(.{
        .{ "+", .add },  .{ "-", .sub },   .{ "*", .mul },   .{ "/", .div },   .{ "%", .rem },
        .{ "==", .eq },  .{ "!=", .ne },   .{ "<", .lt },    .{ "<=", .le },   .{ ">", .gt },
        .{ ">=", .ge },  .{ "+.", .fadd }, .{ "-.", .fsub }, .{ "*.", .fmul }, .{ "/.", .fdiv },
        .{ "<.", .flt }, .{ "<=.", .fle }, .{ ">.", .fgt },  .{ ">=.", .fge },
    });
};

const testing = std.testing;

test "Unicode escapes decode scalars in strings and patterns and diagnose the backslash" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = model.Diagnostic{ .allocator = a };
    const m = try parse(a, &d, "m", "m.fl",
        \\fn f() { case "\u{0}\u{1F600}\u{10ffff}" { "\u{000000}😀\u{10FFFF}" -> "\\u{41}" } }
    );
    const match = m.functions[0].body.data.block[0].value.data.match;
    try testing.expectEqualStrings("\x00😀\u{10ffff}", match.value.data.string);
    try testing.expectEqualStrings(match.value.data.string, match.arms[0].pattern.data.string);
    try testing.expectEqualStrings("\\u{41}", match.arms[0].body.data.string);
    for ([_]Str{ "1", "{}", "{D800}", "{dfff}", "{110000}", "{0000001}", "{1_2}", "{12" }) |bad| {
        const source = try std.mem.concat(a, u8, &.{ "const x = \"😀\\u", bad, "\"" });
        try testing.expectError(error.InvalidProgram, parse(a, &d, "m", "m.fl", source));
        try testing.expectEqualStrings("m.fl:1:13: invalid Unicode escape", d.message);
    }
}

test "module declarations, qualified names and braced case arms" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = model.Diagnostic{ .allocator = a };
    const m = try parse(a, &d, "main", "main.fl",
        \\import flint/io
        \\import pricing // local module
        \\pub type Amount { Cents(value: Int) Unknown }
        \\pub type Entry(value, key, tag,) { Entry(key, items: List(value)) }
        \\fn wrap(x) { Cents(x) }
        \\pub fn show(x: Result(Amount, String)) -> Nil {
        \\  case x {
        \\    Ok(Cents(n)) -> {
        \\      let tax = pricing.calculate_tax(n)
        \\      io.println("café\n\"tax\"")
        \\      Nil
        \\    }
        \\    Ok(Unknown) -> Nil
        \\    _ -> Nil
        \\  }
        \\}
    );
    try testing.expectEqualStrings("flint/io", m.imports[0].name);
    try testing.expectEqualStrings("pricing", m.imports[1].name);
    try testing.expectEqual(0, m.types[0].params.len);
    try testing.expectEqualStrings("Int", m.types[0].variants[0].fields[0].name);
    try testing.expectEqualDeep(@as([]const Str, &.{ "value", "key", "tag" }), m.types[1].params);
    try testing.expectEqualStrings("value", m.types[1].variants[0].fields[1].args[0].name);
    try testing.expect(!m.functions[0].public and m.functions[0].params[0].ty == null);
    const f = m.functions[1];
    try testing.expect(f.public);
    try testing.expectEqualStrings("String", f.params[0].ty.?.args[1].name);
    try testing.expectEqualStrings("Nil", f.result.?.name);
    const arms = f.body.data.block[0].value.data.match.arms;
    try testing.expectEqualStrings("Cents", arms[0].pattern.data.constructor.args[0].data.constructor.name);
    const body = arms[0].body.data.block;
    try testing.expectEqualStrings("tax", body[0].binding.?);
    try testing.expectEqualStrings("pricing.calculate_tax", body[0].value.data.call.name);
    try testing.expectEqualStrings("café\n\"tax\"", body[1].value.data.call.args[0].data.string);
    try testing.expectEqualStrings("Nil", body[2].value.data.name);
    try testing.expectEqualStrings("Unknown", arms[1].pattern.data.constructor.args[0].data.name);
    try testing.expectEqualStrings("_", arms[2].pattern.data.name);
}

test "operator precedence, associativity and trap locations" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = model.Diagnostic{ .allocator = a };
    const m = try parse(a, &d, "m", "m.fl", "fn f(x) {\r\n  -x + 8 / 4 % 3 >= 0 == True }");
    const eq = m.functions[0].body.data.block[0].value.data.binary;
    try testing.expectEqual(model.Operator.eq, eq.op);
    try testing.expectEqualStrings("True", eq.rhs.data.name);
    try testing.expectEqual(model.Operator.ge, eq.lhs.data.binary.op);
    const sum = eq.lhs.data.binary.lhs;
    try testing.expectEqual(model.Operator.add, sum.data.binary.op);
    try testing.expectEqual(2, sum.loc.line);
    try testing.expectEqual(6, sum.loc.column);
    try testing.expectEqual(3, sum.data.binary.lhs.loc.column);
    try testing.expectEqualStrings("x", sum.data.binary.lhs.data.neg.data.name);
    const rem = sum.data.binary.rhs.data.binary;
    try testing.expectEqual(model.Operator.rem, rem.op);
    try testing.expectEqual(model.Operator.div, rem.lhs.data.binary.op);
    try testing.expectEqual(10, rem.lhs.loc.column);
}

test "logical branches and reordered pipes respect precedence and evaluate the input first" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = model.Diagnostic{ .allocator = a };
    const m = try parse(a, &d, "m", "m.fl", "fn f(x) { !x || read() + 1 |> sub(other(), _) == 2 && check() }");
    const disjunction = m.functions[0].body.data.block[0].value.data.match;
    try testing.expectEqualStrings("x", disjunction.value.data.match.value.data.name);
    try testing.expectEqualStrings("True", disjunction.arms[0].body.data.name);
    const conjunction = disjunction.arms[1].body.data.match;
    try testing.expectEqualStrings("check", conjunction.arms[0].body.data.call.name);
    try testing.expectEqualStrings("False", conjunction.arms[1].body.data.name);
    const comparison = conjunction.value.data.binary;
    try testing.expectEqual(model.Operator.eq, comparison.op);
    const pipe = comparison.lhs.data.block;
    try testing.expectEqual(model.Operator.add, pipe[0].value.data.binary.op);
    const args = pipe[1].value.data.call.args;
    try testing.expectEqualStrings("other", args[0].data.call.name);
    try testing.expectEqualStrings(pipe[0].binding.?, args[1].data.name);
}

test "only a new line followed by a tight negative literal separates expressions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = model.Diagnostic{ .allocator = a };
    const m = try parse(a, &d, "m", "m.fl",
        \\fn f(x) {
        \\  count() // previous expression
        \\  -1
        \\  count()
        \\  - 1
        \\  count()
        \\  -x
        \\  count()-1
        \\  count
        \\  ()-1
        \\  + 2
        \\  |> id
        \\  let n = count()
        \\  -9223372036854775808
        \\}
    );
    const stmts = m.functions[0].body.data.block;
    try testing.expectEqual(8, stmts.len);
    try testing.expectEqualStrings("count", stmts[0].value.data.call.name);
    try testing.expectEqual(1, stmts[1].value.data.neg.data.int);
    for (stmts[2..5]) |stmt| try testing.expectEqual(model.Operator.sub, stmt.value.data.binary.op);
    const sum = stmts[5].value.data.call.args[0].data.binary;
    try testing.expectEqual(model.Operator.add, sum.op);
    try testing.expectEqual(model.Operator.sub, sum.lhs.data.binary.op);
    try testing.expectEqualStrings("count", sum.lhs.data.binary.lhs.data.call.name);
    try testing.expectEqual(std.math.minInt(i64), stmts[7].value.data.int);
}

test "signed Int boundaries in patterns and expressions, including negating minInt" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = model.Diagnostic{ .allocator = a };
    const m = try parse(a, &d, "m", "m.fl",
        \\fn f(x) { case x {
        \\  0 -> 9223372036854775807
        \\  -9223372036854775808 -> -(-9223372036854775808) -1 -> 0
        \\  _ -> x - 1
        \\} }
    );
    const arms = m.functions[0].body.data.block[0].value.data.match.arms;
    try testing.expectEqual(std.math.maxInt(i64), arms[0].body.data.int);
    try testing.expectEqual(std.math.minInt(i64), arms[1].pattern.data.int);
    try testing.expectEqual(std.math.minInt(i64), arms[1].body.data.neg.data.int);
    try testing.expectEqual(-1, arms[2].pattern.data.int);
    try testing.expectEqual(model.Operator.sub, arms[3].body.data.binary.op);
}

test "use scopes the remainder of the block and pipes prepend the input once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = model.Diagnostic{ .allocator = a };
    const m = try parse(a, &d, "m", "m.fl",
        \\fn run(path) {
        \\  use db <- sqlite.with_connection(path,)
        \\  let n = read(db)
        \\  use <- scope()
        \\  use _ <- result.try(n + 1 |> convert(2,) |> check,)
        \\  fn(x: Int,) -> Int { unsafe { x + n } }
        \\}
    );
    const outer = m.functions[0].body.data.block;
    try testing.expectEqual(1, outer.len);
    const call = outer[0].value.data.call;
    try testing.expectEqualStrings("sqlite.with_connection", call.name);
    try testing.expectEqualStrings("path", call.args[0].data.name);
    const cb = call.args[1].data.lambda;
    try testing.expectEqualStrings("db", cb.params[0].name);
    try testing.expectEqualStrings("n", cb.body.data.block[0].binding.?);
    const scope = cb.body.data.block[1].value.data.call.args[0].data.lambda;
    try testing.expectEqual(0, scope.params.len);
    const next = scope.body.data.block[0].value.data.call;
    const check = next.args[0].data.call;
    try testing.expectEqualStrings("check", check.name);
    try testing.expectEqual(1, check.args.len);
    const convert = check.args[0].data.call;
    try testing.expectEqual(2, convert.args.len);
    try testing.expectEqual(model.Operator.add, convert.args[0].data.binary.op);
    try testing.expectEqual(2, convert.args[1].data.int);
    const tail = next.args[1].data.lambda;
    try testing.expectEqualStrings("_", tail.params[0].name);
    const closure = tail.body.data.block[0].value.data.lambda;
    try testing.expectEqualStrings("Int", closure.result.?.name);
    try testing.expectEqual(6, closure.body.data.block[0].value.data.unsafe_block.loc.line);
}

test "declaration and callback contracts keep parameter and result types separate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = model.Diagnostic{ .allocator = a };
    const m = try parse(a, &d, "m", "m.fl",
        \\@export(c, "invoke") @native_only @no_suspend
        \\pub fn run(@borrow db: sqlite.Connection,
        \\  @noescape cb: @no_suspend @native_only fn(a, Int,) -> fn() -> Result(a, sqlite.Error),
        \\) { cb(db, 1) }
        \\@native_only @no_suspend fn sql_temp() -> String {}
    );
    const f = m.functions[0];
    try testing.expect(f.public and f.native_only and f.no_suspend);
    try testing.expectEqualStrings("invoke", f.export_name.?);
    try testing.expect(f.params[0].borrowed and !f.params[0].noescape);
    try testing.expect(f.params[1].noescape and !f.params[1].borrowed);
    const cb = f.params[1].ty.?;
    try testing.expect(cb.no_suspend and cb.native_only);
    try testing.expectEqualStrings("fn", cb.name);
    try testing.expectEqualStrings("a", cb.args[0].name);
    try testing.expectEqualStrings("Int", cb.args[1].name);
    const inner = cb.args[2];
    try testing.expect(!inner.no_suspend and !inner.native_only);
    try testing.expectEqual(1, inner.args.len);
    try testing.expectEqualStrings("sqlite.Error", inner.args[0].args[1].name);
    try testing.expectEqual(0, m.functions[1].body.data.block.len);
}

test "list patterns and expressions preserve head order and share an explicit tail" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = model.Diagnostic{ .allocator = a };
    const m = try parse(a, &d, "m", "m.fl",
        \\fn f(xs) { case xs {
        \\  [] -> []
        \\  [[x,], y, ..rest] -> [[x,], y, ..map(rest, transform),]
        \\} }
    );
    const arms = m.functions[0].body.data.block[0].value.data.match.arms;
    try testing.expectEqualStrings("List$Nil", arms[0].pattern.data.constructor.name);
    try testing.expectEqual(0, arms[0].pattern.data.constructor.args.len);
    try testing.expectEqualStrings("List$Nil", arms[0].body.data.call.name);
    try testing.expectEqual(0, arms[0].body.data.call.args.len);

    const pat = arms[1].pattern.data.constructor;
    try testing.expectEqualStrings("List$Cons", pat.name);
    try testing.expectEqual(2, pat.args.len);
    const inner = pat.args[0].data.constructor.args;
    try testing.expectEqualStrings("x", inner[0].data.name);
    try testing.expectEqualStrings("List$Nil", inner[1].data.constructor.name);
    const tail = pat.args[1].data.constructor.args;
    try testing.expectEqualStrings("y", tail[0].data.name);
    try testing.expectEqualStrings("rest", tail[1].data.name);

    const call = arms[1].body.data.call;
    try testing.expectEqualStrings("List$Cons", call.name);
    try testing.expectEqual(2, call.args.len);
    const nested = call.args[0].data.call.args;
    try testing.expectEqualStrings("x", nested[0].data.name);
    try testing.expectEqualStrings("List$Nil", nested[1].data.call.name);
    const rest = call.args[1].data.call.args;
    try testing.expectEqualStrings("y", rest[0].data.name);
    try testing.expectEqualStrings("map", rest[1].data.call.name);
}

test "type parameters must be distinct lowercase names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { Str, Str }{
        .{ "", "1:10: expected a lowercase type parameter" },
        .{ "Int", "1:10: expected a lowercase type parameter" },
        .{ "_", "1:10: expected a lowercase type parameter" },
        .{ "a, b, a", "1:16: duplicate type parameter 'a'" },
        .{ "a,,b", "1:12: expected a lowercase type parameter" },
        .{ "a b", "1:12: expected ')' in type parameters" },
        .{ "a.b", "1:11: expected ')' in type parameters" },
    };
    inline for (cases) |case| {
        var d = model.Diagnostic{ .allocator = a };
        try testing.expectError(error.InvalidProgram, parse(a, &d, "m", "m.fl", "type Box(" ++ case[0] ++ ") { Box(a) }"));
        try testing.expectEqualStrings("m.fl:" ++ case[1], d.message);
    }
}

test "invalid input reports the offending source location" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { Str, Str }{
        .{ "9223372036854775808", "1:10: Int literal out of range" },
        .{ "-9223372036854775809", "1:11: Int literal out of range" },
        .{ "\"é\\q\"", "1:12: invalid string escape" },
        .{ "\"abc", "1:10: unterminated string" },
        .{ "\n\"é\xff\"", "2:3: source is not valid UTF-8" },
        .{ "case x {\n  True 1", "2:8: expected '->' in case arm" },
        .{ "let x =", "1:18: expected an expression" },
        .{ "use x <- 1 x", "1:19: expected a call after '<-'" },
        .{ "use x <- f()", "1:23: expected a final expression" },
        .{ "fn(x: @no_suspend Int) { x }", "1:28: expected 'fn'" },
        .{ "1 |> 2", "1:15: expected a name" },
        .{ "[..xs]", "1:11: expected an expression" },
        .{ "[x y]", "1:13: expected ',' in list" },
        .{ "[x, ..]", "1:16: expected an expression" },
        .{ "[x, ..xs, y]", "1:20: expected ']' in list" },
        .{ "case x { [a, ..b, ..c] -> a }", "1:28: expected ']' in list" },
        .{ comptime "[" ++ std.mem.asBytes(&@as([260][2]u8, @splat("1,".*))) ++ "]", "1:521: nesting too deep" },
        .{ &@as([260]u8, @splat('(')), "1:266: nesting too deep" },
    };
    inline for (cases) |case| {
        var d = model.Diagnostic{ .allocator = a };
        try testing.expectError(error.InvalidProgram, parse(a, &d, "m", "m.fl", "fn f() { " ++ case[0] ++ " }"));
        try testing.expectEqualStrings("m.fl:" ++ case[1], d.message);
    }
}

test "parser attaches opening delimiter labels and targeted syntax hints" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Unclosed brace points to opening '{'
    {
        var d = model.Diagnostic{ .allocator = a };
        try testing.expectError(error.InvalidProgram, parse(a, &d, "m", "m.fl", "fn f() {\n  let x = 1\n  x\n"));
        try testing.expectEqualStrings("expected '}' in function", d.reason);
        try testing.expectEqual(@as(u32, 1), d.original.?.line);
        try testing.expectEqual(@as(u32, 8), d.original.?.column);
        try testing.expectEqualStrings("'{' opened here", d.original_message);
    }
    // Missing comma in call arguments
    {
        var d = model.Diagnostic{ .allocator = a };
        try testing.expectError(error.InvalidProgram, parse(a, &d, "m", "m.fl", "fn f() { g(1 2) }"));
        try testing.expectEqualStrings("expected ')' in call arguments", d.reason);
        try testing.expectEqualStrings("'(' opened here", d.original_message);
        try testing.expectEqualStrings("Did you forget a ',' between arguments?", d.hint);
    }
    // Unclosed list points to outermost '['
    {
        var d = model.Diagnostic{ .allocator = a };
        try testing.expectError(error.InvalidProgram, parse(a, &d, "m", "m.fl", "fn f() { [1, 2, 3 }"));
        try testing.expectEqualStrings("expected ']' in list", d.reason);
        try testing.expectEqual(@as(u32, 10), d.original.?.column);
        try testing.expectEqualStrings("'[' opened here", d.original_message);
    }
    // Unclosed bit array points to '<<'
    {
        var d = model.Diagnostic{ .allocator = a };
        try testing.expectError(error.InvalidProgram, parse(a, &d, "m", "m.fl", "fn f() { <<1, 2 }"));
        try testing.expectEqualStrings("expected '>>' in bit array", d.reason);
        try testing.expectEqual(@as(u32, 10), d.original.?.column);
        try testing.expectEqualStrings("'<<' opened here", d.original_message);
    }
    // '=' instead of '->' in case arm
    {
        var d = model.Diagnostic{ .allocator = a };
        try testing.expectError(error.InvalidProgram, parse(a, &d, "m", "m.fl", "fn f(x) { case x { True = 1 False -> 0 } }"));
        try testing.expectEqualStrings("expected '->' in case arm", d.reason);
        try testing.expect(std.mem.find(u8, d.hint, "Use '->' instead of '='") != null);
    }
    // Semicolon
    {
        var d = model.Diagnostic{ .allocator = a };
        try testing.expectError(error.InvalidProgram, parse(a, &d, "m", "m.fl", "fn f() { let x = 1; x }"));
        try testing.expectEqualStrings("unexpected ';'", d.reason);
        try testing.expect(std.mem.find(u8, d.hint, "semicolons") != null);
    }
}
