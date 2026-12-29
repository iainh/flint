//! Flint 0.1 syntax (DESIGN §§2, 14, 15). The caller owns the source and
//! build arena. Tokens borrow source bytes; only escaped strings need decoding.
const std = @import("std");
const model = @import("model.zig");
const Str = model.Str;
const Loc = model.Loc;
const Expr = model.Expr;
const Error = error{ InvalidProgram, OutOfMemory };
const List = std.ArrayListUnmanaged;
const eql = std.mem.eql;

const Token = struct {
    loc: Loc,
    text: Str,
    kind: enum { name, number, string, symbol, eof },
};

const Lexer = struct {
    rest: Str,
    loc: Loc,
    d: *model.Diagnostic,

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

    fn next(l: *Lexer) Error!Token {
        while (l.rest.len != 0) {
            if (std.mem.startsWith(u8, l.rest, "//")) {
                while (l.rest.len != 0 and l.rest[0] != '\n') try l.skip();
            } else if (std.ascii.isWhitespace(l.rest[0])) try l.skip() else break;
        }
        const start = l.rest;
        var t = Token{ .loc = l.loc, .text = "", .kind = .symbol };
        if (start.len == 0) {
            t.kind = .eof;
            return t;
        }
        try l.skip();
        switch (start[0]) {
            'a'...'z', 'A'...'Z', '_' => {
                while (l.rest.len != 0 and (std.ascii.isAlphanumeric(l.rest[0]) or l.rest[0] == '_')) try l.skip();
                t.kind = .name;
                inline for (.{ "import", "pub", "type", "fn", "case", "let" }) |word| {
                    if (eql(u8, start[0 .. start.len - l.rest.len], word)) t.kind = .symbol;
                }
            },
            '0'...'9' => {
                t.kind = .number;
                while (l.rest.len != 0 and std.ascii.isDigit(l.rest[0])) try l.skip();
                if (l.rest.len != 0 and (std.ascii.isAlphabetic(l.rest[0]) or l.rest[0] == '_'))
                    return l.d.fail(l.loc, "unexpected character after integer", .{});
            },
            '"' => {
                t.kind = .string;
                while (l.rest.len != 0 and l.rest[0] != '"') {
                    if (l.rest[0] == '\\') {
                        const escape = l.loc;
                        try l.skip();
                        if (l.rest.len == 0 or std.mem.indexOfScalar(u8, "nrt\\\"", l.rest[0]) == null)
                            return l.d.fail(escape, "invalid string escape", .{});
                    }
                    try l.skip();
                }
                if (l.rest.len == 0) return l.d.fail(t.loc, "unterminated string", .{});
                try l.skip();
            },
            '-', '=', '<', '>', '!' => {
                const second: u8 = if (start[0] == '-') '>' else '=';
                if (l.rest.len != 0 and l.rest[0] == second) try l.skip() else if (start[0] == '!')
                    return l.d.fail(t.loc, "expected '!='", .{});
            },
            '(', ')', '{', '}', ',', '.', ':', '+', '*', '/', '%' => {},
            else => return l.d.fail(t.loc, "unexpected character", .{}),
        }
        t.text = start[0 .. start.len - l.rest.len];
        return t;
    }
};

pub fn parse(a: std.mem.Allocator, d: *model.Diagnostic, name: Str, path: Str, source: Str) !model.Module {
    const start = Loc{ .path = path, .line = 1, .column = 1 };
    var p = Parser{ .a = a, .lexer = .{ .rest = source, .loc = start, .d = d }, .tok = undefined };
    p.tok = try p.lexer.next();
    var imports: List(model.Import) = .empty;
    var types: List(model.TypeDecl) = .empty;
    var functions: List(model.FnDecl) = .empty;
    while (p.tok.kind != .eof) {
        if (try p.take("import")) {
            const loc = p.tok.loc;
            try imports.append(a, .{ .loc = loc, .name = try p.qualified("/") });
            continue;
        }
        const public = try p.take("pub");
        if (try p.take("type")) {
            try types.append(a, try p.typeDecl(public));
        } else if (try p.take("fn")) {
            try functions.append(a, try p.function(public));
        } else return d.fail(p.tok.loc, "expected a declaration", .{});
    }
    return .{ .name = name, .path = path, .imports = imports.items, .types = types.items, .functions = functions.items };
}

const Parser = struct {
    a: std.mem.Allocator,
    lexer: Lexer,
    tok: Token,
    depth: usize = 0,

    fn enter(p: *Parser) Error!void {
        if (p.depth >= 256) return p.lexer.d.fail(p.tok.loc, "nesting too deep", .{});
        p.depth += 1;
    }

    fn advance(p: *Parser) Error!void {
        p.tok = try p.lexer.next();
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
    fn args(p: *Parser, comptime T: type, comptime item: fn (*Parser) Error!T) Error![]const T {
        try p.expect("(");
        var items: List(T) = .empty;
        while (!p.at(")")) {
            try items.append(p.a, try item(p));
            if (!try p.take(",")) break;
        }
        try p.expect(")");
        return items.items;
    }

    fn typeRef(p: *Parser) Error!model.TypeRef {
        try p.enter();
        defer p.depth -= 1;
        const loc = p.tok.loc;
        const name = try p.qualified(".");
        const params = if (p.at("(")) try p.args(model.TypeRef, typeRef) else &.{};
        return .{ .loc = loc, .name = name, .args = params };
    }

    fn field(p: *Parser) Error!model.TypeRef {
        // DESIGN §2 allows labels in declarations. Construction and matching
        // are positional in 0.1, so the model stores only the ordered types.
        var peek = p.lexer;
        if (p.tok.kind == .name and eql(u8, (try peek.next()).text, ":")) {
            try p.advance();
            try p.advance();
        }
        return p.typeRef();
    }

    fn typeDecl(p: *Parser, public: bool) Error!model.TypeDecl {
        const name = try p.identifier();
        try p.expect("{");
        var variants: List(model.Variant) = .empty;
        while (!p.at("}")) {
            const tag = try p.identifier();
            const fields = if (p.at("(")) try p.args(model.TypeRef, field) else &.{};
            try variants.append(p.a, .{ .loc = tag.loc, .name = tag.text, .fields = fields });
        }
        if (variants.items.len == 0) return p.lexer.d.fail(p.tok.loc, "expected a variant", .{});
        try p.advance();
        return .{ .loc = name.loc, .name = name.text, .public = public, .variants = variants.items };
    }

    fn param(p: *Parser) Error!model.Param {
        const name = try p.identifier();
        const ty = if (try p.take(":")) try p.typeRef() else null;
        return .{ .loc = name.loc, .name = name.text, .ty = ty };
    }

    fn function(p: *Parser, public: bool) Error!model.FnDecl {
        const name = try p.identifier();
        const params = try p.args(model.Param, param);
        const result = if (try p.take("->")) try p.typeRef() else null;
        const body = try p.block();
        return .{ .loc = name.loc, .name = name.text, .public = public, .params = params, .result = result, .body = body };
    }

    fn node(p: *Parser, loc: Loc, data: @FieldType(Expr, "data")) Error!*const Expr {
        const e = try p.a.create(Expr);
        e.* = .{ .loc = loc, .data = data };
        return e;
    }

    fn block(p: *Parser) Error!*const Expr {
        const loc = p.tok.loc;
        try p.expect("{");
        var stmts: List(model.Statement) = .empty;
        while (!p.at("}")) {
            const start = p.tok.loc;
            var binding: ?Str = null;
            if (try p.take("let")) {
                binding = (try p.identifier()).text;
                try p.expect("=");
            }
            const value = try p.expression();
            try stmts.append(p.a, .{ .loc = start, .binding = binding, .value = value });
        }
        if (stmts.items.len == 0 or stmts.items[stmts.items.len - 1].binding != null)
            return p.lexer.d.fail(p.tok.loc, "expected a final expression", .{});
        try p.advance();
        return p.node(loc, .{ .block = stmts.items });
    }

    fn string(p: *Parser) Error!Str {
        const raw = p.tok.text[1 .. p.tok.text.len - 1];
        try p.advance();
        if (std.mem.findScalar(u8, raw, '\\') == null) return raw;
        const buf = try p.a.alloc(u8, raw.len);
        var escaped = false;
        var n: usize = 0;
        for (raw) |c| {
            if (!escaped and c == '\\') {
                escaped = true;
                continue;
            }
            buf[n] = if (escaped) switch (c) {
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => c,
            } else c;
            escaped = false;
            n += 1;
        }
        return buf[0..n];
    }

    fn integer(p: *Parser, negative: bool) Error!i64 {
        const t = p.tok;
        if (t.kind != .number) return p.lexer.d.fail(t.loc, "expected an integer", .{});
        const magnitude = std.fmt.parseUnsigned(u64, t.text, 10) catch return p.lexer.d.fail(t.loc, "Int literal out of range", .{});
        const signed: i128 = if (negative) -@as(i128, magnitude) else magnitude;
        const value = std.math.cast(i64, signed) orelse return p.lexer.d.fail(t.loc, "Int literal out of range", .{});
        try p.advance();
        return value;
    }

    fn pattern(p: *Parser) Error!model.Pattern {
        try p.enter();
        defer p.depth -= 1;
        const loc = p.tok.loc;
        if (p.tok.kind == .string) return .{ .loc = loc, .data = .{ .string = try p.string() } };
        const negative = try p.take("-");
        if (negative or p.tok.kind == .number) return .{ .loc = loc, .data = .{ .int = try p.integer(negative) } };
        const name = try p.qualified(".");
        if (!p.at("(")) return .{ .loc = loc, .data = .{ .name = name } };
        const fields = try p.args(model.Pattern, pattern);
        return .{ .loc = loc, .data = .{ .constructor = .{ .name = name, .args = fields } } };
    }

    fn match(p: *Parser) Error!*const Expr {
        const loc = p.tok.loc;
        try p.advance();
        const value = try p.expression();
        try p.expect("{");
        var arms: List(model.Arm) = .empty;
        while (!p.at("}")) {
            const pat = try p.pattern();
            try p.expect("->");
            try arms.append(p.a, .{ .pattern = pat, .body = try p.expression() });
        }
        if (arms.items.len == 0) return p.lexer.d.fail(p.tok.loc, "expected a case arm", .{});
        try p.advance();
        return p.node(loc, .{ .match = .{ .value = value, .arms = arms.items } });
    }

    fn primary(p: *Parser) Error!*const Expr {
        const loc = p.tok.loc;
        if (try p.take("-")) {
            // DESIGN §14: negation may trap. Keep the operator except for
            // minInt, whose positive magnitude has no Int representation.
            const child = if (p.tok.kind == .number) blk: {
                const digits = p.tok.loc;
                const signed = try p.integer(true);
                if (signed == std.math.minInt(i64)) return p.node(loc, .{ .int = signed });
                break :blk try p.node(digits, .{ .int = -signed });
            } else try p.binary(5);
            return p.node(loc, .{ .neg = child });
        }
        if (p.at("case")) return p.match();
        if (p.at("{")) return p.block();
        if (try p.take("(")) {
            const e = try p.expression();
            try p.expect(")");
            return e;
        }
        switch (p.tok.kind) {
            .number => return p.node(loc, .{ .int = try p.integer(false) }),
            .string => return p.node(loc, .{ .string = try p.string() }),
            .name => {
                const name = try p.qualified(".");
                if (!p.at("(")) return p.node(loc, .{ .name = name });
                const values = try p.args(*const Expr, expression);
                return p.node(loc, .{ .call = .{ .name = name, .args = values } });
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
        while (operators.get(p.tok.text)) |op| {
            const level: u8 = switch (op) {
                .eq, .ne => 1,
                .lt, .le, .gt, .ge => 2,
                .add, .sub => 3,
                .mul, .div, .rem => 4,
            };
            if (level < minimum) break;
            // A negative case pattern can follow an unbraced arm without
            // a separator. The arrow distinguishes it from subtraction.
            if (op == .sub) {
                var peek = p.lexer;
                if ((try peek.next()).kind == .number and eql(u8, (try peek.next()).text, "->")) break;
            }
            const loc = p.tok.loc;
            try p.advance();
            const rhs = try p.binary(level + 1);
            lhs = try p.node(loc, .{ .binary = .{ .op = op, .lhs = lhs, .rhs = rhs } });
        }
        return lhs;
    }

    const operators = std.StaticStringMap(model.Binary).initComptime(.{
        .{ "+", .add }, .{ "-", .sub }, .{ "*", .mul }, .{ "/", .div }, .{ "%", .rem },
        .{ "==", .eq }, .{ "!=", .ne }, .{ "<", .lt },  .{ "<=", .le }, .{ ">", .gt },
        .{ ">=", .ge },
    });
};

const testing = std.testing;

test "module declarations, qualified names and braced case arms" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = model.Diagnostic{ .allocator = a };
    const m = try parse(a, &d, "main", "main.fl",
        \\import flint/io
        \\import pricing // local module
        \\pub type Amount { Cents(value: Int) Unknown }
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
    try testing.expectEqualStrings("Int", m.types[0].variants[0].fields[0].name);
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
    try testing.expectEqual(model.Binary.eq, eq.op);
    try testing.expectEqualStrings("True", eq.rhs.data.name);
    try testing.expectEqual(model.Binary.ge, eq.lhs.data.binary.op);
    const sum = eq.lhs.data.binary.lhs;
    try testing.expectEqual(model.Binary.add, sum.data.binary.op);
    try testing.expectEqual(2, sum.loc.line);
    try testing.expectEqual(6, sum.loc.column);
    try testing.expectEqual(3, sum.data.binary.lhs.loc.column);
    try testing.expectEqualStrings("x", sum.data.binary.lhs.data.neg.data.name);
    const rem = sum.data.binary.rhs.data.binary;
    try testing.expectEqual(model.Binary.rem, rem.op);
    try testing.expectEqual(model.Binary.div, rem.lhs.data.binary.op);
    try testing.expectEqual(10, rem.lhs.loc.column);
}

test "signed Int boundaries in patterns and expressions, including negating minInt" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = model.Diagnostic{ .allocator = a };
    const m = try parse(a, &d, "m", "m.fl",
        \\fn f(x) { case x {
        \\  0 -> 9223372036854775807
        \\  -9223372036854775808 -> -(-9223372036854775808)
        \\  _ -> x - 1
        \\} }
    );
    const arms = m.functions[0].body.data.block[0].value.data.match.arms;
    try testing.expectEqual(std.math.maxInt(i64), arms[0].body.data.int);
    try testing.expectEqual(std.math.minInt(i64), arms[1].pattern.data.int);
    try testing.expectEqual(std.math.minInt(i64), arms[1].body.data.neg.data.int);
    try testing.expectEqual(model.Binary.sub, arms[2].body.data.binary.op);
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
        .{ "case x {\n  True 1", "2:8: expected '->'" },
        .{ "let x = 1", "1:20: expected a final expression" },
        .{ &@as([260]u8, @splat('(')), "1:266: nesting too deep" },
    };
    inline for (cases) |case| {
        var d = model.Diagnostic{ .allocator = a };
        try testing.expectError(error.InvalidProgram, parse(a, &d, "m", "m.fl", "fn f() { " ++ case[0] ++ " }"));
        try testing.expectEqualStrings("m.fl:" ++ case[1], d.message);
    }
}
