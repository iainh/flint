//! Flint 0.1: check every declaration, including ones unreachable from main.
//! Syntax, constraints and Core share the build arena. No compiler-global IDs.
const std = @import("std");
const m = @import("model.zig");
const Str = m.Str;
const Ty = m.Ty;
const V = m.Value;
const Loc = m.Loc;
const A = std.mem.Allocator;
const Error = error{ InvalidProgram, OutOfMemory };
const List = std.ArrayList;
const Map = std.StringHashMapUnmanaged;
fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}
fn id(i: usize) u32 {
    return @intCast(i);
}
fn one(a: A, x: u32) ![]const u32 {
    return a.dupe(u32, &.{x});
}
fn primitive(name: Str) ?Ty {
    for (primitives, 0..) |n, i| if (eq(name, n)) return id(i);
    return null;
}
const primitives = [_]Str{ "Int", "Bool", "Nil", "String" };
const Scope = struct {
    imports: Map(Str) = .empty,
    types: Map(Named) = .empty,
    values: Map(Decl) = .empty,
};
const Named = struct { ty: Ty, public: bool };
const Ctor = struct { ty: Ty, tag: u32 };
const Decl = struct { public: bool, kind: union(enum) { ctor: Ctor, function: u32 } };
const Signature = struct { params: []const Ty, result: Ty, target: m.Target };

// DESIGN §15: nominal identities stop unification at declaration boundaries.
// Only Result is parametric in 0.1. Each Ok/Error introduces a fresh unknown
// for the other payload; private function signatures are monomorphic.
const Node = union(enum) { named: Ty, unknown: Loc, link: Ty, result: [2]Ty };
const Check = struct {
    a: A,
    d: *m.Diagnostic,
    scopes: Map(Scope) = .empty,
    scope: *Scope = undefined,
    types: List(m.Type) = .empty,
    nodes: List(Node) = .empty,
    signatures: List(Signature) = .empty,
    results: std.AutoHashMapUnmanaged([2]Ty, Ty) = .empty,

    fn node(c: *Check, n: Node) !Ty {
        try c.nodes.append(c.a, n);
        return id(c.nodes.items.len - 1);
    }
    fn named(c: *Check, name: Str) !Ty {
        const t = id(c.types.items.len);
        try c.types.append(c.a, .{ .name = name });
        return c.node(.{ .named = t });
    }
    fn root(c: *Check, t: Ty) Ty {
        var i = t;
        while (c.nodes.items[i] == .link) i = c.nodes.items[i].link;
        if (i != t) c.nodes.items[t] = .{ .link = i };
        return i;
    }
    fn occurs(c: *Check, x: Ty, t: Ty) bool {
        const r = c.root(t);
        if (x == r) return true;
        return switch (c.nodes.items[r]) {
            .result => |p| c.occurs(x, p[0]) or c.occurs(x, p[1]),
            else => false,
        };
    }
    fn describe(c: *Check, t: Ty) Str {
        return switch (c.nodes.items[c.root(t)]) {
            .named => |i| c.types.items[i].name,
            .result => "Result",
            else => "unknown",
        };
    }
    fn unify(c: *Check, loc: Loc, expected: Ty, actual: Ty) Error!void {
        const x = c.root(expected);
        const y = c.root(actual);
        if (x == y) return;
        const a = c.nodes.items[x];
        const b = c.nodes.items[y];
        if (a == .unknown or b == .unknown) {
            const from = if (a == .unknown) x else y;
            const to = if (a == .unknown) y else x;
            if (c.occurs(from, to)) return c.d.fail(loc, "infinite type", .{});
            c.nodes.items[from] = .{ .link = to };
        } else if (a == .result and b == .result) {
            for (a.result, b.result) |l, r| try c.unify(loc, l, r);
            c.nodes.items[y] = .{ .link = x };
        } else return c.d.fail(loc, "type mismatch: expected {s}, got {s}", .{ c.describe(x), c.describe(y) });
    }
    fn concrete(c: *Check, t: Ty) Error!Ty {
        const r = c.root(t);
        switch (c.nodes.items[r]) {
            .named => |i| return i,
            .unknown => |loc| return c.d.fail(loc, "cannot infer type; add a type annotation", .{}),
            .link => unreachable,
            .result => |p| {
                const pair = [2]Ty{ try c.concrete(p[0]), try c.concrete(p[1]) };
                const entry = try c.results.getOrPut(c.a, pair);
                if (!entry.found_existing) {
                    entry.value_ptr.* = id(c.types.items.len);
                    const variants = try c.a.alloc([]const Ty, 2);
                    for (pair, 0..) |v, i| variants[i] = try one(c.a, v);
                    try c.types.append(c.a, .{ .name = "Result", .variants = variants });
                }
                c.nodes.items[r] = .{ .named = entry.value_ptr.* };
                return entry.value_ptr.*;
            },
        }
    }
    fn qualify(c: *Check, loc: Loc, name: Str) !struct { module: ?Str = null, name: Str } {
        if (std.mem.findScalar(u8, name, '.')) |i| return .{ .module = c.scope.imports.get(name[0..i]) orelse return c.d.fail(loc, "unknown module '{s}'", .{name[0..i]}), .name = name[i + 1 ..] };
        return .{ .name = name };
    }
    fn typeRef(c: *Check, ref: m.TypeRef) Error!Ty {
        if (eq(ref.name, "Result")) {
            if (ref.args.len != 2) return c.d.fail(ref.loc, "Result requires two type arguments", .{});
            const x = try c.typeRef(ref.args[0]);
            const y = try c.typeRef(ref.args[1]);
            return c.node(.{ .result = .{ x, y } });
        }
        if (ref.args.len != 0) return c.d.fail(ref.loc, "'{s}' takes no type arguments", .{ref.name});
        if (primitive(ref.name)) |t| return t;
        const q = try c.qualify(ref.loc, ref.name);
        const scope = if (q.module) |name| c.scopes.getPtr(name) else c.scope;
        if (scope) |s| if (s.types.get(q.name)) |decl| {
            if (q.module != null and !decl.public) return c.d.fail(ref.loc, "private type '{s}'", .{ref.name});
            return decl.ty;
        };
        return c.d.fail(ref.loc, "unknown type '{s}'", .{ref.name});
    }
    fn declare(c: *Check, loc: Loc, name: Str, decl: Decl) !void {
        if (decl.kind == .ctor and !isCtor(name)) return c.d.fail(loc, "variant names must start with an uppercase letter", .{});
        if (decl.kind == .function and isCtor(name)) return c.d.fail(loc, "function names cannot start with an uppercase letter", .{});
        if (c.scope.values.contains(name) or isBuiltinName(name)) return c.d.fail(loc, "duplicate declaration '{s}'", .{name});
        try c.scope.values.put(c.a, name, decl);
    }
    fn lookup(c: *Check, loc: Loc, name: Str) !Decl {
        const q = try c.qualify(loc, name);
        const scope = if (q.module) |mod| c.scopes.getPtr(mod) else c.scope;
        if (scope) |s| if (s.values.get(q.name)) |decl| {
            if (q.module != null and !decl.public) return c.d.fail(loc, "private declaration '{s}'", .{name});
            return decl;
        };
        return c.d.fail(loc, "unknown name '{s}'", .{name});
    }
    fn constructor(c: *Check, loc: Loc, name: Str) !Ctor {
        if (eq(name, "Ok") or eq(name, "Error")) {
            const ok = try c.node(.{ .unknown = loc });
            const err = try c.node(.{ .unknown = loc });
            return .{ .ty = try c.node(.{ .result = .{ ok, err } }), .tag = @intFromBool(eq(name, "Error")) };
        }
        const decl = try c.lookup(loc, name);
        if (decl.kind != .ctor) return c.d.fail(loc, "expected a constructor, got '{s}'", .{name});
        return decl.kind.ctor;
    }
    fn fields(c: *Check, k: Ctor) ![]const Ty {
        const n = c.nodes.items[k.ty];
        if (n == .result) return one(c.a, n.result[k.tag]);
        return c.types.items[n.named].variants[k.tag];
    }
    fn annotation(c: *Check, loc: Loc, ref: ?m.TypeRef, public: bool) !Ty {
        if (ref) |r| return c.typeRef(r);
        if (public) return c.d.fail(loc, "public functions require complete signatures", .{});
        return c.node(.{ .unknown = loc });
    }
    fn builtin(c: *Check, loc: Loc, mod: Str, name: Str) !Signature {
        const b = std.meta.stringToEnum(m.Builtin, name) orelse return c.d.fail(loc, "unknown function '{s}.{s}'", .{ mod, name });
        const owner: Str = switch (b) {
            .parse, .to_string => "flint/int",
            .concat => "flint/string",
            .str_eq => "",
            else => "flint/io",
        };
        if (!eq(owner, mod)) return c.d.fail(loc, "unknown function '{s}.{s}'", .{ mod, name });
        return .{ .target = .{ .builtin = b }, .params = switch (b) {
            .read_line => &.{},
            .to_string => &.{m.int},
            .concat => &.{ m.string, m.string },
            else => &.{m.string},
        }, .result = switch (b) {
            .read_line, .parse => try c.node(.{ .result = .{ if (b == .parse) m.int else m.string, m.string } }),
            .to_string, .concat => m.string,
            else => m.nil,
        } };
    }
};
fn isBuiltinName(name: Str) bool {
    return eq(name, "Ok") or eq(name, "Error") or eq(name, "True") or eq(name, "False") or eq(name, "Nil");
}
fn isStd(name: Str) bool {
    return eq(name, "flint/io") or eq(name, "flint/int") or eq(name, "flint/string");
}
fn isCtor(name: Str) bool {
    const start = if (std.mem.findScalarLast(u8, name, '.')) |i| i + 1 else 0;
    return std.ascii.isUpper(name[start]);
}

const Binding = struct { name: Str, value: V };
const Body = struct {
    c: *Check,
    a: A,
    locals: List(Binding) = .empty,
    values: List(Ty) = .empty,
    blocks: List(m.Block) = .empty,
    params: []const V = &.{},
    insts: List(m.Inst) = .empty,

    fn bind(b: *Body, loc: Loc, name: Str, v: V, start: usize) !void {
        if (eq(name, "_")) return;
        if (isCtor(name) or std.mem.findScalar(u8, name, '.') != null) return b.c.d.fail(loc, "invalid binding '{s}'", .{name});
        for (b.locals.items[start..]) |local| if (eq(name, local.name)) return b.c.d.fail(loc, "duplicate binding '{s}'", .{name});
        try b.locals.append(b.a, .{ .name = name, .value = v });
    }
    fn find(b: *Body, name: Str) ?V {
        var i = b.locals.items.len;
        while (i > 0) {
            i -= 1;
            const local = b.locals.items[i];
            if (eq(name, local.name)) return local.value;
        }
        return null;
    }
    fn ty(b: *Body, v: V) Ty {
        return b.values.items[v];
    }
    fn value(b: *Body, t: Ty) !V {
        try b.values.append(b.a, t);
        return id(b.values.items.len - 1);
    }
    fn emit(b: *Body, loc: Loc, t: Ty, op: @FieldType(m.Inst, "op")) !V {
        const out = try b.value(t);
        try b.insts.append(b.a, .{ .loc = loc, .out = out, .op = op });
        return out;
    }
    fn finish(b: *Body, loc: Loc, term: m.Term) !void {
        try b.blocks.append(b.a, .{ .params = b.params, .insts = b.insts.items, .loc = loc, .term = term });
        b.insts = .empty;
        b.params = &.{};
    }
    fn arguments(b: *Body, loc: Loc, name: Str, args: []const *const m.Expr, params: []const Ty) ![]const V {
        if (args.len != params.len) return b.c.d.fail(loc, "'{s}' expects {d} arguments, got {d}", .{ name, params.len, args.len });
        const vs = try b.a.alloc(V, args.len);
        for (args, params, vs) |arg, t, *v| {
            v.* = try b.expr(arg);
            try b.c.unify(arg.loc, t, b.ty(v.*));
        }
        return vs;
    }
    fn construct(b: *Body, loc: Loc, name: Str, args: []const *const m.Expr) !V {
        const k = try b.c.constructor(loc, name);
        const vs = try b.arguments(loc, name, args, try b.c.fields(k));
        return b.emit(loc, k.ty, .{ .make = .{ .tag = k.tag, .args = vs } });
    }
    fn call(b: *Body, loc: Loc, name: Str, args: []const *const m.Expr) !V {
        if (isCtor(name)) return b.construct(loc, name, args);
        if (b.find(name) != null) return b.c.d.fail(loc, "'{s}' is not callable", .{name});
        const q = try b.c.qualify(loc, name);
        const sig: Signature = blk: {
            if (q.module) |mod| if (isStd(mod)) {
                if (eq(mod, "flint/io") and eq(q.name, "println_int")) {
                    const vs = try b.arguments(loc, name, args, &.{m.int});
                    const text = try b.emit(loc, m.string, .{ .call = .{ .target = .{ .builtin = .to_string }, .args = vs } });
                    return b.emit(loc, m.nil, .{ .call = .{ .target = .{ .builtin = .println }, .args = try one(b.a, text) } });
                }
                break :blk try b.c.builtin(loc, mod, q.name);
            };
            const decl = try b.c.lookup(loc, name);
            if (decl.kind != .function) return b.c.d.fail(loc, "expected a function", .{});
            break :blk b.c.signatures.items[decl.kind.function];
        };
        const vs = try b.arguments(loc, name, args, sig.params);
        return b.emit(loc, sig.result, .{ .call = .{ .target = sig.target, .args = vs } });
    }
    fn equal(b: *Body, loc: Loc, l: V, r: V) !V {
        try b.c.unify(loc, b.ty(l), b.ty(r));
        // A later call may still constrain a private parameter to String.
        // Select str_eq once all signatures are concrete.
        return b.emit(loc, m.boolean, .{ .binary = .{ .op = .eq, .lhs = l, .rhs = r } });
    }
    fn expr(b: *Body, e: *const m.Expr) Error!V {
        const loc = e.loc;
        switch (e.data) {
            .int => |n| return b.emit(loc, m.int, .{ .constant = n }),
            .string => |s| return b.emit(loc, m.string, .{ .literal = s }),
            .name => |name| {
                if (eq(name, "Nil")) return b.emit(loc, m.nil, .{ .constant = 0 });
                if (eq(name, "True") or eq(name, "False")) return b.emit(loc, m.boolean, .{ .constant = @intFromBool(eq(name, "True")) });
                if (isCtor(name)) return b.construct(loc, name, &.{});
                return b.find(name) orelse b.c.d.fail(loc, "unknown variable '{s}'", .{name});
            },
            .call => |x| return b.call(loc, x.name, x.args),
            .neg => |x| {
                const v = try b.expr(x);
                try b.c.unify(x.loc, m.int, b.ty(v));
                return b.emit(loc, m.int, .{ .neg = v });
            },
            .binary => |x| {
                const l = try b.expr(x.lhs);
                const r = try b.expr(x.rhs);
                if (x.op == .eq or x.op == .ne) {
                    const same = try b.equal(loc, l, r);
                    if (x.op == .eq) return same;
                    return b.equal(loc, same, try b.emit(loc, m.boolean, .{ .constant = 0 }));
                }
                try b.c.unify(x.lhs.loc, m.int, b.ty(l));
                try b.c.unify(x.rhs.loc, m.int, b.ty(r));
                const result: Ty = switch (x.op) {
                    .lt, .le, .gt, .ge => m.boolean,
                    else => m.int,
                };
                return b.emit(loc, result, .{ .binary = .{ .op = x.op, .lhs = l, .rhs = r } });
            },
            .block => |stmts| {
                const base = b.locals.items.len;
                defer b.locals.shrinkRetainingCapacity(base);
                var last: ?V = null;
                for (stmts) |s| {
                    last = try b.expr(s.value);
                    if (s.binding) |name| {
                        try b.bind(s.loc, name, last.?, b.locals.items.len);
                        last = null;
                    }
                }
                return last orelse b.emit(loc, m.nil, .{ .constant = 0 });
            },
            .match => |x| return b.match(loc, try b.expr(x.value), x.arms),
        }
    }

    // DESIGN §14: the yes edge dominates every field projection. All failed
    // tests in a nested pattern continue at the same next arm, never its body.
    fn guard(b: *Body, loc: Loc, cond: V, miss: *List(u32)) !void {
        const i = id(b.blocks.items.len);
        try miss.append(b.a, i);
        try b.finish(loc, .{ .branch = .{ .cond = cond, .yes = .{ .block = i + 1 }, .no = .{ .block = undefined } } });
    }
    fn pattern(b: *Body, p: m.Pattern, v: V, base: usize, miss: *List(u32)) Error!Pat {
        const loc = p.loc;
        const name = switch (p.data) {
            .int, .string => {
                const lit = if (p.data == .int) try b.emit(loc, m.int, .{ .constant = p.data.int }) else try b.emit(loc, m.string, .{ .literal = p.data.string });
                try b.guard(loc, try b.equal(loc, v, lit), miss);
                return .{ .count = 0 };
            },
            .name => |name| name_block: {
                if (!isCtor(name)) {
                    try b.bind(loc, name, v, base);
                    return .{};
                }
                if (eq(name, "Nil")) {
                    try b.c.unify(loc, m.nil, b.ty(v));
                    return .{};
                }
                if (eq(name, "True") or eq(name, "False")) {
                    const tag: u32 = @intFromBool(eq(name, "True"));
                    const lit = try b.emit(loc, m.boolean, .{ .constant = tag });
                    try b.guard(loc, try b.equal(loc, v, lit), miss);
                    return .{ .count = 2, .tag = tag };
                }
                break :name_block name;
            },
            .constructor => |k| k.name,
        };
        const args: []const m.Pattern = if (p.data == .constructor) p.data.constructor.args else &.{};
        const k = try b.c.constructor(loc, name);
        const fields = try b.c.fields(k);
        if (fields.len != args.len) return b.c.d.fail(loc, "pattern '{s}' expects {d} fields, got {d}", .{ name, fields.len, args.len });
        const count = if (b.c.nodes.items[k.ty] == .result) 2 else b.c.types.items[k.ty].variants.len;
        try b.c.unify(loc, b.ty(v), k.ty);
        const tag = try b.emit(loc, m.int, .{ .tag = v });
        const lit = try b.emit(loc, m.int, .{ .constant = k.tag });
        try b.guard(loc, try b.equal(loc, tag, lit), miss);
        const children = try b.a.alloc(Pat, args.len);
        for (args, fields, children, 0..) |arg, t, *child, i| {
            const field = try b.emit(arg.loc, t, .{ .field = .{ .base = v, .tag = k.tag, .index = id(i) } });
            child.* = try b.pattern(arg, field, base, miss);
        }
        return .{ .count = count, .tag = k.tag, .args = children };
    }
    fn match(b: *Body, loc: Loc, v: V, arms: []const m.Arm) Error!V {
        const result = try b.c.node(.{ .unknown = loc });
        const jumps = try b.a.alloc(u32, arms.len);
        const rows = try b.a.alloc(Row, arms.len);
        var miss: List(u32) = .empty;
        for (arms, jumps, rows, 0..) |arm, *jump, *row, i| {
            const base = b.locals.items.len;
            defer b.locals.shrinkRetainingCapacity(base);
            miss.clearRetainingCapacity();
            row.* = try b.a.dupe(Pat, &.{try b.pattern(arm.pattern, v, base, &miss)});
            const out = try b.expr(arm.body);
            try b.c.unify(arm.body.loc, result, b.ty(out));
            jump.* = id(b.blocks.items.len);
            try b.finish(arm.body.loc, .{ .jump = .{ .block = undefined, .args = try one(b.a, out) } });
            if (miss.items.len == 0 and i + 1 < arms.len) return b.c.d.fail(arms[i + 1].pattern.loc, "unreachable case arm", .{});
            for (miss.items) |block| b.blocks.items[block].term.branch.no.block = id(b.blocks.items.len);
        }
        if (!try exhaustive(b.a, rows)) return b.c.d.fail(loc, "non-exhaustive case: missing pattern for {s}", .{b.c.describe(b.ty(v))});
        if (miss.items.len != 0) try b.finish(loc, .unreachable_case);
        for (jumps) |block| b.blocks.items[block].term.jump.block = id(b.blocks.items.len);
        const param = try b.value(result);
        b.params = try one(b.a, param);
        return param;
    }
};

// Maranget, “Warnings for pattern matching” (2007), §3. Specialize a
// matrix of rows, not individual fields: (True, True) and (False, False)
// cover both tags in each column but miss two combinations. A literal has
// an open domain (count 0), so only default rows can cover the remainder.
const Pat = struct { count: ?usize = null, tag: u32 = 0, args: Row = &.{} };
const Row = []const Pat;
fn exhaustive(a: A, rows: []const Row) Error!bool {
    if (rows.len == 0) return false;
    for (rows) |row| {
        for (row) |p| {
            if (p.count != null) break;
        } else return true;
    }
    var count: usize = 0;
    for (rows) |row| if (row[0].count) |n| {
        count = n;
        break;
    };
    const sub = try a.alloc(Row, rows.len);
    for (0..@max(1, count)) |tag| {
        var arity: usize = 0;
        for (rows) |row| if (row[0].count != null and row[0].tag == tag) {
            arity = row[0].args.len;
            break;
        };
        var n: usize = 0;
        for (rows) |row| {
            const first = row[0];
            if (first.count != null and (count == 0 or first.tag != tag)) continue;
            if (arity == 0) {
                sub[n] = row[1..];
            } else {
                const next = try a.alloc(Pat, arity + row.len - 1);
                if (first.count == null) @memset(next[0..arity], .{}) else @memcpy(next[0..arity], first.args);
                @memcpy(next[arity..], row[1..]);
                sub[n] = next;
            }
            n += 1;
        }
        if (!try exhaustive(a, sub[0..n])) return false;
    }
    return true;
}

fn symbol(a: A, mod: Str, name: Str) !Str {
    if (eq(mod, "main") and eq(name, "main")) return "fl_main";
    // Keep simple module names readable. A digit cannot start an identifier;
    // encode other module paths so a_b.c and a.b_c never share a symbol.
    const runtime = (eq(mod, "read") and eq(name, "line")) or (eq(mod, "to") and eq(name, "string")) or (eq(mod, "str") and eq(name, "eq"));
    if (runtime or std.mem.findAny(u8, mod, "_/") != null) return std.fmt.allocPrint(a, "fl_0{x}_{s}", .{ mod, name });
    return std.fmt.allocPrint(a, "fl_{s}_{s}", .{ mod, name });
}

pub fn lower(a: A, d: *m.Diagnostic, modules: []const m.Module) !m.Program {
    var c = Check{ .a = a, .d = d };
    for (primitives) |name| _ = try c.named(name);
    var main_loc = Loc{ .path = "src/main.fl", .line = 1, .column = 1 };
    var has_main = false;
    // Allocate all nominal identities before resolving fields (recursive ADTs).
    for (modules) |mod| {
        const loc = Loc{ .path = mod.path, .line = 1, .column = 1 };
        if (eq(mod.name, "main")) main_loc = loc;
        if (c.scopes.contains(mod.name) or isStd(mod.name)) return d.fail(loc, "duplicate module '{s}'", .{mod.name});
        var scope = Scope{};
        for (mod.types) |t| {
            if (primitive(t.name) != null or eq(t.name, "Result") or scope.types.contains(t.name)) return d.fail(t.loc, "duplicate type '{s}'", .{t.name});
            const full = try std.fmt.allocPrint(a, "{s}.{s}", .{ mod.name, t.name });
            try scope.types.put(a, t.name, .{ .ty = try c.named(full), .public = t.public });
        }
        try c.scopes.put(a, mod.name, scope);
    }
    const nominal_count = c.types.items.len;
    for (modules) |mod| {
        c.scope = c.scopes.getPtr(mod.name).?;
        for (mod.imports) |imp| {
            if (!isStd(imp.name) and !c.scopes.contains(imp.name)) return d.fail(imp.loc, "unknown module '{s}'", .{imp.name});
            const alias = std.fs.path.basename(imp.name);
            if (c.scope.imports.contains(alias)) return d.fail(imp.loc, "duplicate import '{s}'", .{alias});
            try c.scope.imports.put(a, alias, imp.name);
        }
        for (mod.types) |t| {
            const ty = c.scope.types.get(t.name).?.ty;
            if (t.variants.len == 0) return d.fail(t.loc, "a type needs at least one variant", .{});
            const variants = try a.alloc([]const Ty, t.variants.len);
            for (t.variants, variants, 0..) |variant, *fields, tag| {
                if (variant.fields.len > 64) return d.fail(variant.loc, "at most 64 fields per variant", .{});
                try c.declare(variant.loc, variant.name, .{ .public = t.public, .kind = .{ .ctor = .{ .ty = ty, .tag = id(tag) } } });
                const ts = try a.alloc(Ty, variant.fields.len);
                for (variant.fields, ts) |ref, *field| field.* = try c.typeRef(ref);
                fields.* = ts;
            }
            c.types.items[ty].variants = variants;
        }
        for (mod.functions) |f| {
            const index = id(c.signatures.items.len);
            try c.declare(f.loc, f.name, .{ .public = f.public, .kind = .{ .function = index } });
            const params = try a.alloc(Ty, f.params.len);
            for (f.params, params) |p, *t| t.* = try c.annotation(p.loc, p.ty, f.public);
            const result = try c.annotation(f.loc, f.result, f.public);
            if (eq(mod.name, "main") and eq(f.name, "main")) {
                if (!f.public or params.len != 0 or (result != m.int and result != m.nil)) return d.fail(f.loc, "expected pub fn main() -> Int or Nil", .{});
                has_main = true;
            }
            try c.signatures.append(a, .{ .params = params, .result = result, .target = .{ .function = index } });
        }
    }
    if (!has_main) return d.fail(main_loc, "missing pub fn main() -> Int or Nil", .{});
    const functions = try a.alloc(m.Function, c.signatures.items.len);
    var i: usize = 0;
    for (modules) |mod| {
        c.scope = c.scopes.getPtr(mod.name).?;
        for (mod.functions) |f| {
            const sig = c.signatures.items[i];
            var b = Body{ .a = a, .c = &c };
            const params = try a.alloc(V, f.params.len);
            for (f.params, sig.params, params) |p, t, *v| {
                v.* = try b.value(t);
                try b.bind(p.loc, p.name, v.*, 0);
            }
            b.params = params;
            const out = try b.expr(f.body);
            // A block's own location is the opening brace. Point a bad return
            // type at the expression supplying the value instead.
            var result_expr = f.body;
            while (result_expr.data == .block and result_expr.data.block.len != 0) {
                const stmts = result_expr.data.block;
                result_expr = stmts[stmts.len - 1].value;
            }
            try c.unify(result_expr.loc, sig.result, b.ty(out));
            try b.finish(result_expr.loc, .{ .ret = out });
            functions[i] = .{ .symbol = try symbol(a, mod.name, f.name), .values = b.values.items, .blocks = b.blocks.items, .result = sig.result };
            i += 1;
        }
    }
    // Freeze the arena-owned slices only after all callers have contributed
    // constraints. Intern Result pairs by concrete payload IDs, not spelling.
    for (0..nominal_count) |t| for (c.types.items[t].variants) |fields| {
        for (@constCast(fields)) |*field| field.* = try c.concrete(field.*);
    };
    for (functions) |*f| {
        f.result = try c.concrete(f.result);
        for (@constCast(f.values)) |*t| t.* = try c.concrete(t.*);
        for (f.blocks) |block| for (@constCast(block.insts)) |*inst| {
            if (inst.op != .binary or inst.op.binary.op != .eq) continue;
            const x = inst.op.binary;
            const t = f.values[x.lhs];
            if (t == m.string) {
                inst.op = .{ .call = .{ .target = .{ .builtin = .str_eq }, .args = try a.dupe(V, &.{ x.lhs, x.rhs }) } };
            } else if (m.managed(t)) return d.fail(inst.loc, "equality is not defined for {s}", .{c.types.items[t].name});
        };
    }
    return .{ .types = c.types.items, .functions = functions };
}

const parse = @import("parser.zig").parse;
const testing = std.testing;

test "private signatures, forward calls and nested public patterns lower to guarded Core" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    const main = try parse(a, &d, "main", "main.fl",
        \\import shop/price
        \\import flint/io
        \\fn same(x, y) { x == y }
        \\pub fn main() -> Nil {
        \\  let p = price.get(same("a", "b"))
        \\  io.println_int(case p {
        \\    Ok(price.Cents(n)) -> tax(n)
        \\    Ok(price.Free) -> 0
        \\    Error(_) -> -1
        \\  })
        \\}
        \\fn tax(n) { n * 13 / 100 }
    );
    const price = try parse(a, &d, "shop/price", "price.fl",
        \\pub type Price { Free Cents(Int) }
        \\pub fn get(free: Bool) -> Result(Price, String) {
        \\  case free { True -> Ok(Free) False -> Ok(Cents(200)) }
        \\}
    );
    const program = try lower(a, &d, &.{ main, price });
    const same = program.functions[0];
    try testing.expectEqual(m.Builtin.str_eq, same.blocks[0].insts[0].op.call.target.builtin);
    const entry = program.functions[1];
    try testing.expectEqualStrings("fl_main", entry.symbol);
    const first = entry.blocks[0].term.branch;
    const ok = entry.blocks[first.yes.block];
    try testing.expectEqual(0, ok.insts[0].op.field.tag);
    try testing.expectEqual(first.no.block, ok.term.branch.no.block);
    const end = entry.blocks[entry.blocks.len - 1];
    try testing.expectEqual(m.int, entry.values[end.params[0]]);
    try testing.expectEqual(m.Builtin.to_string, end.insts[0].op.call.target.builtin);
    try testing.expectEqual(m.Builtin.println, end.insts[1].op.call.target.builtin);
    try testing.expectEqualStrings("fl_main_tax", program.functions[2].symbol);
    try testing.expectEqualStrings("Result", program.types[program.functions[3].result].name);
}

test "semantic errors in unused code, signatures, scope and coverage" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { Str, Str }{
        .{ "fn bad() { 1 + False }", "main.fl:2:16: type mismatch: expected Int, got Bool" },
        .{ "fn bad() -> Int {\n  False\n}", "main.fl:3:3: type mismatch: expected Int, got Bool" },
        .{ "pub fn bad(x) -> Int { x }", "complete signatures" },
        .{ "fn bad() { case 1 { 0 -> 0 } }", "non-exhaustive" },
        .{ "fn bad(x: Result(Bool, Int)) { case x { Ok(True) -> 0 Error(_) -> 1 } }", "non-exhaustive" },
        .{ "type Pair { Pair(Bool, Bool) } fn bad(x: Pair) { case x { Pair(True, True) -> 1 Pair(False, False) -> 2 } }", "non-exhaustive" },
        .{ "fn bad() { case True { True -> 0 False -> Nil } }", "type mismatch" },
        .{ "fn bad(x: Result(Int, Int)) { case x { Ok(n) -> n Error(_) -> n } }", "unknown variable 'n'" },
        .{ "type A { A(Int) } type B { B(Int) } fn bad() -> A { B(1) }", "expected main.A, got main.B" },
        .{ "fn bad(x) { bad(Ok(x)) }", "infinite type" },
        .{ "fn bad() { io.read_line() }", "unknown module" },
        .{ "fn bad() { bad(1) }", "expects 0 arguments" },
    };
    for (cases) |case| {
        var d = m.Diagnostic{ .allocator = a };
        const src = try std.mem.concat(a, u8, &.{ "pub fn main() -> Int { 0 }\n", case[0] });
        const mod = try parse(a, &d, "main", "main.fl", src);
        try testing.expectError(error.InvalidProgram, lower(a, &d, &.{mod}));
        if (std.mem.find(u8, d.message, case[1]) == null) {
            std.debug.print("expected {s}, got {s}\n", .{ case[1], d.message });
            return error.TestUnexpectedResult;
        }
    }
}
