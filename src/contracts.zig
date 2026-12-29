//! Check source contracts before specialization erases callback parameters.
//! DESIGN §§15, 19; ROADMAP 0.3 (serial SQLite). The type checker still owns
//! arity, visibility, unification and the validity of ordinary expressions.
const std = @import("std");
const m = @import("model.zig");
const Str = m.Str;
const Error = error{ InvalidProgram, OutOfMemory };

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn constructor(name: Str) bool {
    const start = if (std.mem.findScalarLast(u8, name, '.')) |dot| dot + 1 else 0;
    return std.ascii.isUpper(name[start]);
}

const Effects = struct {
    native: bool = false,
    suspends: bool = false,

    fn include(self: *Effects, other: Effects) void {
        self.native = self.native or other.native;
        self.suspends = self.suspends or other.suspends;
    }

    fn fits(self: Effects, d: *m.Diagnostic, loc: m.Loc, name: Str, bound: Effects) Error!void {
        if (self.native and !bound.native) return d.fail(loc, "'{s}' requires @native_only placement in a worker-safe context", .{name});
        if (self.suspends and !bound.suspends) return d.fail(loc, "'{s}' may suspend in a @no_suspend context", .{name});
    }
};

const Function = struct {
    module: *const m.Module,
    decl: *const m.FnDecl,
    effects: Effects,

    fn keyConstructor(f: Function) bool {
        return eq(f.module.name, "flint/key") and eq(f.module.path, "<flint/key>") and eq(f.decl.name, "new");
    }

    // DESIGN §19: check all four rows so that even passing a callback to a
    // fixed worker-safe slot inside a forwarding helper is checked.
    fn forwards(f: Function) bool {
        if (!eq(f.module.name, "flint/result") and !eq(f.module.name, "flint/list")) return false;
        for (f.decl.params) |p| if (p.noescape) return true;
        return false;
    }
};

pub fn check(a: std.mem.Allocator, d: *m.Diagnostic, modules: []const m.Module) !void {
    var functions: std.ArrayList(Function) = .empty;
    defer functions.deinit(a);
    for (modules) |*module| for (module.functions) |*f| {
        try functions.append(a, .{ .module = module, .decl = f, .effects = .{
            .native = f.native_only,
            .suspends = f.public and !f.no_suspend and f.export_name == null,
        } });
    };

    // Infer the least suspension bound for private recursive groups. A public
    // function without a promise may suspend even if today's body does not.
    var changed = true;
    while (changed) {
        changed = false;
        const rows = [_]Effects{ .{}, .{ .native = true }, .{ .suspends = true }, .{ .native = true, .suspends = true } };
        for (functions.items) |*f| for (if (f.forwards()) &rows else rows[0..1]) |row| {
            var frame: Frame = .{ .a = a, .d = d, .functions = functions.items, .module = f.module };
            defer frame.locals.deinit(a);
            const decl = f.decl;
            for (decl.params) |p| {
                var value = typed(p.ty);
                if (input(p.ty, 0)) |arg| value.accepts_loan = frame.handle(arg);
                if (p.borrowed or p.noescape) value.loan = p.name;
                if (f.forwards() and p.noescape) value.effects = row;
                try frame.bind(p.name, value);
            }
            try frame.body(decl.body, decl.result);
            if (!decl.public and !decl.no_suspend and decl.export_name == null and frame.effects.suspends and !f.effects.suspends) {
                f.effects.suspends = true;
                changed = true;
            }
            try frame.effects.fits(d, decl.loc, decl.name, if (f.forwards()) row else f.effects);
        };
    }
}

// Every checked call returns an independent value. Thus at a return or
// retaining argument *any* loan is an error; keep one witness for diagnostics.
// A closure's effects describe invoking it, not evaluating its definition.
const Value = struct {
    loan: ?Str = null,
    local: bool = false,
    capture_free: bool = false,
    effects: Effects = .{},
    function: ?*const Function = null,
    signature: ?m.TypeRef = null,
    accepts_loan: bool = false,
    acquired: bool = false,
    fields: []const Value = &.{},

    fn independent(v: Value, d: *m.Diagnostic, loc: m.Loc, destination: Str) Error!void {
        if (v.loan) |name| return d.fail(loc, "borrowed or @noescape value '{s}' escapes through {s} (possibly captured by a closure)", .{ name, destination });
    }
};

fn typed(ty: ?m.TypeRef) Value {
    if (ty) |t| if (eq(t.name, "fn")) return .{ .signature = t, .effects = .{ .native = t.native_only, .suspends = !t.no_suspend } };
    return .{ .effects = .{ .suspends = true } };
}

fn input(ty: ?m.TypeRef, i: usize) ?m.TypeRef {
    if (ty) |t| if (eq(t.name, "fn") and i + 1 < t.args.len) return t.args[i];
    return null;
}

const Frame = struct {
    a: std.mem.Allocator,
    d: *m.Diagnostic,
    functions: []const Function,
    module: *const m.Module,
    parent: ?*Frame = null,
    captured_loan: ?Str = null,
    captures: bool = false,
    effects: Effects = .{},
    locals: std.ArrayList(struct { name: Str, value: Value }) = .empty,

    fn bind(self: *Frame, name: Str, value: Value) Error!void {
        if (!eq(name, "_")) try self.locals.append(self.a, .{ .name = name, .value = value });
    }

    // The expected type of a use continuation comes from the provider's
    // declaration, so resolve unqualified handles in that file, not the caller.
    fn handle(self: *Frame, t: m.TypeRef) bool {
        if (eq(t.name, "sqlite.Connection") or eq(t.name, "sqlite.Statement")) return true;
        if (!eq(t.name, "Connection") and !eq(t.name, "Statement")) return false;
        for (self.functions) |f| if (eq(f.module.name, "sqlite") and eq(f.module.path, t.loc.path)) return true;
        return false;
    }

    fn resolve(self: *Frame, name: Str) Value {
        var i = self.locals.items.len;
        while (i > 0) {
            i -= 1;
            const local = self.locals.items[i];
            if (eq(local.name, name)) {
                var v = local.value;
                v.local = true;
                return v;
            }
        }
        if (self.parent) |parent| {
            const v = parent.resolve(name);
            // Match specialize.Body.find: every intervening lambda captures
            // a local, even a local alias of a top-level function.
            if (v.local) self.captures = true;
            if (v.loan) |loan| self.captured_loan = loan;
            return v;
        }
        var module = self.module.name;
        var member = name;
        if (std.mem.findScalar(u8, name, '.')) |dot| {
            member = name[dot + 1 ..];
            for (self.module.imports) |imp| if (eq(std.fs.path.basename(imp.name), name[0..dot])) {
                module = imp.name;
                break;
            };
        }
        for (self.functions) |*f| if (eq(f.decl.name, member) and eq(f.module.name, module)) return .{
            .function = f,
            .capture_free = true,
            .effects = f.effects,
            .accepts_loan = f.decl.params.len == 1 and f.decl.params[0].borrowed,
        };
        // Constructors and v0.2 builtins are synchronous. Raw C placement is
        // independent of the lexical permission granted by unsafe.
        return .{ .effects = .{ .native = std.mem.startsWith(u8, module, "c/") } };
    }

    fn body(self: *Frame, e: *const m.Expr, result: ?m.TypeRef) Error!void {
        const value = try self.expr(e, result);
        try value.independent(self.d, e.loc, "return");
        if (value.effects.native and (result == null or !eq(result.?.name, "fn")))
            return self.d.fail(e.loc, "returning a native-only callback requires an explicit @native_only function type", .{});
    }

    fn expr(self: *Frame, e: *const m.Expr, expected: ?m.TypeRef) Error!Value {
        const v = try self.eval(e, expected);
        if (expected) |t| if (eq(t.name, "fn")) {
            try v.effects.fits(self.d, e.loc, "callback", typed(t).effects);
            if (input(t, 0)) |arg| if (self.handle(arg) and !v.accepts_loan)
                return self.d.fail(e.loc, "scoped callback must @borrow its SQLite handle", .{});
        };
        return v;
    }

    fn eval(self: *Frame, e: *const m.Expr, expected: ?m.TypeRef) Error!Value {
        switch (e.data) {
            .int, .string => return .{},
            .name => |name| {
                const v = self.resolve(name);
                // Ordinary function types cannot carry the storage restriction
                // through a higher-order call. Check new only at direct calls.
                if (v.function) |f| if (f.keyConstructor())
                    return self.d.fail(e.loc, "key.new must be called directly", .{});
                return v;
            },
            .unsafe_block => |inner| return self.expr(inner, expected),
            .neg => |inner| _ = try self.expr(inner, null),
            .binary => |b| {
                _ = try self.expr(b.lhs, null);
                _ = try self.expr(b.rhs, null);
            },
            .block => |stmts| {
                const base = self.locals.items.len;
                defer self.locals.shrinkRetainingCapacity(base);
                var last: Value = .{};
                for (stmts, 0..) |s, i| {
                    last = try self.expr(s.value, if (i + 1 == stmts.len and s.binding == null) expected else null);
                    if (s.binding) |name| {
                        try self.bind(name, last);
                        last = .{};
                    }
                }
                return last;
            },
            .match => |x| {
                const subject = try self.expr(x.value, null);
                var joined: Value = .{};
                for (x.arms, 0..) |arm, i| {
                    const base = self.locals.items.len;
                    defer self.locals.shrinkRetainingCapacity(base);
                    try self.pattern(arm.pattern, subject);
                    const branch = try self.expr(arm.body, expected);
                    if (i == 0) {
                        joined = branch;
                    } else {
                        if (branch.loan) |loan| joined.loan = loan;
                        joined.effects.include(branch.effects);
                        joined.capture_free = joined.capture_free and branch.capture_free;
                        joined.accepts_loan = joined.accepts_loan and branch.accepts_loan;
                        joined.acquired = joined.acquired and branch.acquired;
                        joined.fields = &.{};
                        if (joined.function != branch.function) joined.function = null;
                    }
                }
                return joined;
            },
            .lambda => |lambda| {
                var child: Frame = .{ .a = self.a, .d = self.d, .functions = self.functions, .module = self.module, .parent = self };
                defer child.locals.deinit(self.a);
                var accepts = false;
                for (lambda.params, 0..) |p, i| {
                    const slot = input(expected, i);
                    const ty = slot orelse p.ty;
                    var value = typed(ty);
                    // A standalone lambda's annotation is not checked at its
                    // indirect calls. Only a checked slot can promise no suspension.
                    if (slot == null) value.effects.suspends = true;
                    const borrowed = p.borrowed or (ty != null and self.handle(ty.?));
                    if (borrowed or p.noescape) value.loan = p.name;
                    if (i == 0) accepts = borrowed;
                    try child.bind(p.name, value);
                }
                const result = if (expected != null and eq(expected.?.name, "fn")) expected.?.args[expected.?.args.len - 1] else lambda.result;
                try child.body(lambda.body, result);
                return .{ .loan = child.captured_loan, .capture_free = !child.captures, .effects = child.effects, .accepts_loan = accepts };
            },
            .call => |call| {
                // As in specialize.Body.expr, a local wins over a constructor.
                const callee = self.resolve(call.name);
                if (!callee.local and constructor(call.name)) {
                    const fields = try self.a.alloc(Value, call.args.len);
                    var box: Value = .{ .fields = fields };
                    for (call.args, fields) |arg, *field| {
                        field.* = try self.expr(arg, null);
                        if (field.loan) |loan| box.loan = loan;
                        box.effects.include(field.effects);
                    }
                    return box;
                }
                const f = callee.function;
                const forwards = f != null and f.?.forwards();
                if (!forwards) self.effects.include(callee.effects);
                for (call.args, 0..) |arg, i| {
                    const p = if (f != null and i < f.?.decl.params.len) f.?.decl.params[i] else null;
                    const slot = if (p) |param| param.ty else input(callee.signature, i);
                    const conditional = forwards and p != null and p.?.noescape;
                    const v = try self.expr(arg, if (conditional) null else slot);
                    // DESIGN §16, ROADMAP 0.5: Key stores both callbacks. Unlike
                    // @noescape, they must be safe to invoke later on any worker.
                    // Neither a parameter nor a call result proves no captures.
                    if (f != null and f.?.keyConstructor()) {
                        if (!v.capture_free) return self.d.fail(arg.loc, "Key callbacks must be checked, capture-free functions", .{});
                        try v.effects.fits(self.d, arg.loc, "Key callback", .{});
                    }
                    if (conditional) self.effects.include(v.effects);
                    if (!conditional and v.effects.native and (slot == null or !eq(slot.?.name, "fn")))
                        return self.d.fail(arg.loc, "cannot erase @native_only placement through '{s}'", .{call.name});
                    const lends = if (p) |param| param.borrowed or param.noescape else i == 0 and slot != null and self.handle(slot.?);
                    if (!lends) try v.independent(self.d, arg.loc, call.name);
                }
                if (f) |target| {
                    // Only the successful arm of the two trusted acquisitions
                    // carries a handle. Their error text is an owned copy.
                    if (eq(target.module.name, "sqlite") and (eq(target.decl.name, "sql_open") or eq(target.decl.name, "sql_prepare")))
                        return .{ .loan = target.decl.name, .acquired = true };
                    return typed(target.decl.result);
                }
                if (callee.signature) |t| return typed(t.args[t.args.len - 1]);
                return typed(null);
            },
        }
        return .{};
    }

    fn pattern(self: *Frame, p: m.Pattern, v: Value) Error!void {
        switch (p.data) {
            .name => |name| if (!constructor(name)) try self.bind(name, v),
            .constructor => |c| {
                // DESIGN §16: the opaque policy preserves the promises checked
                // at new, even after storage inside a dictionary parameter.
                const policy = eq(c.name, "KeyPolicy") and eq(self.module.name, "flint/dict") and eq(self.module.path, "<flint/dict>");
                for (c.args, 0..) |arg, i| {
                    const field: Value = if (policy)
                        .{ .capture_free = true }
                    else if (v.acquired)
                        (if (eq(c.name, "Ok")) .{ .loan = v.loan } else .{})
                    else if (i < v.fields.len) v.fields[i] else v;
                    try self.pattern(arg, field);
                }
            },
            else => {},
        }
    }
};

fn expectContract(source: Str, diagnostic: ?Str) !void {
    const parse = @import("parser.zig").parse;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: m.Diagnostic = .{ .allocator = a };
    errdefer std.debug.print("{s}\n{s}\n", .{ source, d.message });
    const modules = [_]m.Module{
        try parse(a, &d, "main", "main.fl", source),
        try parse(a, &d, "sqlite", "sqlite.fl", @embedFile("sqlite.fl")),
        try parse(a, &d, "flint/list", "list.fl", @embedFile("list.fl")),
        try parse(a, &d, "flint/result", "result.fl", @embedFile("result.fl")),
        try parse(a, &d, "flint/key", "<flint/key>",
            \\@no_suspend pub fn new(equal: @no_suspend fn(k, k) -> Bool, hash: @no_suspend fn(k) -> Int) -> Key(k) { KeyPolicy(equal, hash) }
            \\@no_suspend pub fn int() -> Key(Int) { new(fn(a, b) { a == b }, fn(x) { x }) }
        ),
    };
    if (diagnostic) |message| {
        try std.testing.expectError(error.InvalidProgram, check(a, &d, &modules));
        try std.testing.expect(std.mem.find(u8, d.message, message) != null);
    } else try check(a, &d, &modules);
}

test "SQLite continuations can keep a copy but not a loan or a closure over it" {
    const query =
        \\import sqlite
        \\import flint/result
        \\fn identity(x: a) -> a { x }
        \\@native_only @no_suspend fn run(path: String) {
        \\  use db <- sqlite.with_connection(path)
        \\  use stmt <- sqlite.with_statement(db, "SELECT ?")
        \\  use _ <- result.try(sqlite.bind_int(stmt, 1, 7) |> result.map_error(sqlite.BindFailed))
        \\
    ;
    try expectContract(query ++ "sqlite.query_string(stmt) }", null);
    try expectContract(query ++ "let copy = sqlite.query_string(stmt) Ok(fn() { copy }) }", null);
    try expectContract(query ++ "let alias = stmt Ok(fn() { sqlite.query_string(alias) }) }", "'stmt' escapes");
    try expectContract(query ++ "Ok(identity(db)) }", "'db' escapes through identity");
    try expectContract(query ++ "case True { True -> Error(sqlite.NoRow) False -> Ok(stmt) } }", "'stmt' escapes");
}

test "check @noescape and @borrow where declared even without a caller" {
    try expectContract("fn save(@noescape cb: fn() -> Int) { let call = cb fn() { call() } }", "'cb' escapes");
    try expectContract("fn store(f) { f } fn bad(@borrow x: Int) { store(fn() { x + 1 }) 0 }", "escapes through store");
    try expectContract("type Pair { Pair(Int, Int) } fn read(@borrow x: Int) { case Pair(x, 7) { Pair(_, n) -> n } }", null);
}

test "Key stores only checked capture-free callbacks" {
    const source = "import flint/key fn equal(a, b) { a == b } @no_suspend pub fn hash(x: Int) -> Int { x } ";
    try expectContract(source ++ "fn run() { let h = hash key.new(equal, h) }", null);
    try expectContract(source ++ "fn run() { key.new(fn(a, b) { equal(a, b) }, fn(x) { let y = x hash(y) }) }", null);
    try expectContract(source ++ "fn run(n) { key.new(fn(a, b) { a + n == b }, hash) }", "capture-free");
    try expectContract(source ++ "fn run(n) { let h = fn(x) { x + n } key.new(equal, case True { True -> hash False -> h }) }", "capture-free");
    try expectContract(source ++ "fn run() { let h = hash key.new(equal, fn(x) { let g = fn(y) { h(y) } g(x) }) }", "capture-free");
    try expectContract(source ++ "fn run() { let H = hash key.new(equal, fn(x) { H(x) }) }", "capture-free");
    try expectContract(source ++ "fn run() { case True { True -> key.new(fn(a, b) { True }, hash) False -> key.int() } }", null);
    try expectContract(source ++ "fn give(n) -> @no_suspend fn(Int) -> Int { fn(x) { x + n } } fn run() { key.new(equal, give(1)) }", "capture-free");
    try expectContract(source ++ "fn run(@noescape h: @no_suspend fn(Int) -> Int) { key.new(equal, h) }", "capture-free");
    try expectContract(source ++ "fn run() { let make = key.new make(equal, hash) }", "called directly");
    try expectContract(source ++ "fn pass(f) { f(equal, hash) } fn run() { pass(key.new) }", "called directly");
}

test "Key callbacks are worker-safe and synchronous regardless of constructor caller" {
    const source = "import flint/key fn equal(a, b) { a == b } @native_only @no_suspend fn native(x) { x } pub fn wait(x: Int) -> Int { x } ";
    try expectContract(source ++ "@native_only fn run() { key.new(equal, native) }", "@native_only");
    try expectContract(source ++ "fn run() { key.new(fn(a, b) { native(a) == b }, fn(x) { x }) }", "@native_only");
    try expectContract(source ++ "fn run() { key.new(equal, wait) }", "may suspend");
    try expectContract(source ++ "fn run() { key.new(equal, fn(x) { let apply = fn(f: @no_suspend fn(Int) -> Int) { f(x) } apply(wait) }) }", "may suspend");
    try expectContract(source ++ "fn run() { key.new(equal, fn(x) { first(x) }) } fn first(x) { second(x) } fn second(x) { wait(x) }", "may suspend");
}

test "only the embedded dictionary recovers the checked KeyPolicy fields" {
    const source =
        \\@no_suspend fn lookup(x, h, equal: @no_suspend fn(Int, Int) -> Bool) { equal(x, h) }
        \\@no_suspend fn get(d: Dict(Int, Int), x: Int) {
        \\  case d { DictRoot(KeyPolicy(equal, hash), _) -> lookup(x, hash(x), equal) }
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: m.Diagnostic = .{ .allocator = a };
    var dict = try @import("parser.zig").parse(a, &d, "flint/dict", "<flint/dict>", source);
    try check(a, &d, &.{dict});
    dict.path = "src/flint/dict.fl";
    try std.testing.expectError(error.InvalidProgram, check(a, &d, &.{dict}));
    try std.testing.expect(std.mem.find(u8, d.message, "may suspend") != null);
}

test "list traversals forward callback effects without retaining the callback" {
    const source = "import flint/list @native_only @no_suspend fn native(x: Int) { x } ";
    try expectContract(source ++ "fn run(xs) { list.map(xs, native) }", "@native_only");
    try expectContract(source ++ "@native_only @no_suspend fn run(xs) { list.map(xs, native) }", null);
    try expectContract(source ++ "fn run(@borrow x: Int) { list.map([1], fn(n) { n + x }) }", null);
}

test "placement and suspension propagate independently through result callbacks" {
    const source =
        \\import flint/result
        \\@native_only @no_suspend fn native(x: Int) { x }
        \\pub fn wait(x: Int) { Ok(x) }
        \\
    ;
    try expectContract(source ++ "@no_suspend fn run(x) { result.map_error(x, native) }", "@native_only");
    try expectContract(source ++ "@native_only @no_suspend fn run(x) { let f = wait result.try(x, f) }", "may suspend");
    try expectContract(source ++ "@no_suspend fn run(x) { result.try(x, fn(n) { Ok(n) }) }", null);
    try expectContract(source ++ "@no_suspend fn run(x) { first(x) } fn first(x) { second(x) } fn second(x) { wait(x) }", "'run' may suspend");
    try expectContract(source ++ "fn worker(f: fn(Int) -> Int) { f(1) } @native_only fn run() { worker(native) }", "@native_only");
}
