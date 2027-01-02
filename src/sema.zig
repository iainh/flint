//! Check every declaration, including ones unreachable from main.
//! Syntax, constraints and Core share the build arena. No compiler-global IDs.
const std = @import("std");
const m = @import("model.zig");
const Cache = @import("cache.zig").Cache;
const core = @import("core_cache.zig");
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
// for the other payload; specialized function signatures are monomorphic.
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

    pub fn node(c: *Check, n: Node) !Ty {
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
    // Lifted lambdas can refer to declarations in their original module.
    // The lexer cannot spell the 0: prefix. Record the same resolution in
    // Query.dependency so a changed capture layout invalidates its users.
    fn moduleFor(c: *Check, prefix: Str) ?Str {
        return if (std.mem.startsWith(u8, prefix, "0:")) prefix[2..] else c.scope.imports.get(prefix);
    }
    fn qualify(c: *Check, loc: Loc, name: Str) !struct { module: ?Str = null, name: Str } {
        if (std.mem.findScalar(u8, name, '.')) |i| return .{ .module = c.moduleFor(name[0..i]) orelse return c.d.fail(loc, "unknown module '{s}'", .{name[0..i]}), .name = name[i + 1 ..] };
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
        if (m.primitive(ref.name)) |t| return t;
        const q = try c.qualify(ref.loc, ref.name);
        const scope = if (q.module) |name| c.scopes.getPtr(name) else c.scope;
        if (scope) |s| if (s.types.get(q.name)) |decl| {
            if (q.module != null and !decl.public and !std.mem.startsWith(u8, ref.name, "0:")) return c.d.fail(ref.loc, "private type '{s}'", .{ref.name});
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
            if (q.module != null and !decl.public and !std.mem.startsWith(u8, name, "0:") and !std.mem.startsWith(u8, name, m.bit_prefix)) return c.d.fail(loc, "private declaration '{s}'", .{name});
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
    fn annotation(c: *Check, loc: Loc, ref: ?m.TypeRef) !Ty {
        if (ref) |r| return c.typeRef(r);
        return c.node(.{ .unknown = loc });
    }
    fn builtin(c: *Check, loc: Loc, mod: Str, name: Str) !Signature {
        const b = std.meta.stringToEnum(m.Builtin, name) orelse return c.d.fail(loc, "unknown function '{s}.{s}'", .{ mod, name });
        const owner: Str = switch (b) {
            .to_string, .concat, .str_eq => "",
            else => "flint/io",
        };
        if (!eq(owner, mod)) return c.d.fail(loc, "unknown function '{s}.{s}'", .{ mod, name });
        return .{ .target = .{ .builtin = b }, .params = switch (b) {
            .read_line => &.{},
            .to_string => &.{m.int},
            .concat => &.{ m.string, m.string },
            else => &.{m.string},
        }, .result = switch (b) {
            .read_line => try c.node(.{ .result = .{ m.string, m.string } }),
            .to_string, .concat => m.string,
            else => m.nil,
        } };
    }
};
fn isBuiltinName(name: Str) bool {
    return eq(name, "Ok") or eq(name, "Error") or eq(name, "True") or eq(name, "False") or eq(name, "Nil");
}
fn isStd(name: Str) bool {
    return eq(name, "flint/io");
}
fn isCtor(name: Str) bool {
    const start = if (std.mem.findScalarLast(u8, name, '.')) |i| i + 1 else 0;
    return std.ascii.isUpper(name[start]);
}

const Binding = struct { name: Str, value: V };
const Body = struct {
    c: *Check,
    a: A,
    coverage: *std.heap.ArenaAllocator,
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
    // P1228R1 §I.B: expose the whole concatenation to the sized copy.
    // Evaluate leaves once, left to right. A let, branch or arbitrary call
    // is a leaf: never duplicate a shared intermediate or move its effects.
    // Join adjacent literals here, so that a long one can span lines.
    fn concatParts(b: *Body, args: []const *const m.Expr, parts: *List(V)) Error!void {
        for (args) |arg| {
            if (arg.data == .call and eq(arg.data.call.name, "concat$")) {
                try b.concatParts(arg.data.call.args, parts);
            } else {
                const last = if (parts.items.len != 0 and b.insts.items.len != 0) &b.insts.items[b.insts.items.len - 1] else null;
                if (arg.data == .string) if (last) |i| if (i.op == .literal and i.out == parts.items[parts.items.len - 1]) {
                    i.op = .{ .literal = try std.mem.concat(b.a, u8, &.{ i.op.literal, arg.data.string }) };
                    continue;
                };
                const v = try b.expr(arg);
                try b.c.unify(arg.loc, m.string, b.ty(v));
                try parts.append(b.a, v);
            }
        }
    }
    fn call(b: *Body, loc: Loc, name: Str, args: []const *const m.Expr) !V {
        if (eq(name, "concat$")) {
            var parts: List(V) = .empty;
            try b.concatParts(args, &parts);
            if (parts.items.len == 1) return parts.items[0];
            return b.emit(loc, m.string, .{ .call = .{ .target = .{ .builtin = .concat }, .args = parts.items } });
        }
        if (eq(name, "hash$") or eq(name, "inspect$")) {
            const vs = try b.arguments(loc, name, args, &.{ try b.c.node(.{ .unknown = loc }), m.string });
            if (eq(name, "inspect$")) return b.emit(loc, m.string, .{ .call = .{ .target = .{ .foreign = "fl_inspect" }, .args = vs } });
            return b.emit(loc, m.int, .{ .call = .{ .target = .{ .foreign = "fl_hash" }, .args = vs } });
        }
        if (eq(name, "echo$")) {
            const result = try b.c.node(.{ .unknown = loc });
            const vs = try b.arguments(loc, name, args, &.{ result, m.string, m.string, m.string });
            return b.emit(loc, result, .{ .call = .{ .target = .{ .foreign = "fl_echo" }, .args = vs } });
        }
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
            .float => |bits| return b.emit(loc, m.float, .{ .constant = bits }),
            .string => |s| return b.emit(loc, m.string, .{ .literal = s }),
            .name => |name| {
                if (eq(name, "Nil")) return b.emit(loc, m.nil, .{ .constant = 0 });
                if (eq(name, "True") or eq(name, "False")) return b.emit(loc, m.boolean, .{ .constant = @intFromBool(eq(name, "True")) });
                if (isCtor(name)) return b.construct(loc, name, &.{});
                return b.find(name) orelse b.c.d.fail(loc, "unknown variable '{s}'", .{name});
            },
            .call => |x| {
                if (x.intrinsic_result) |result| {
                    if (eq(x.name, "dict_get$")) {
                        const vs = try b.arguments(loc, x.name, x.args, &.{ try b.c.node(.{ .unknown = loc }), try b.c.node(.{ .unknown = loc }), m.string });
                        return b.emit(loc, try b.c.typeRef(result), .{ .call = .{ .target = .{ .foreign = "fl_dict_get_borrow" }, .args = vs } });
                    }
                    const vs = try b.arguments(loc, x.name, x.args, &.{ m.string, m.string, m.string });
                    const target: Str = if (eq(x.name, "panic$")) "fl_panic" else "fl_assert_fail";
                    return b.emit(loc, try b.c.typeRef(result), .{ .call = .{ .target = .{ .foreign = target }, .args = vs } });
                }
                if (x.projection) |projection| {
                    const index = projection.index;
                    const k = try b.c.constructor(loc, x.name);
                    const base = try b.expr(x.args[0]);
                    try b.c.unify(loc, k.ty, b.ty(base));
                    const fields = try b.c.fields(k);
                    // Lexical narrowing can cross a lifted closure boundary,
                    // where the original case test no longer dominates this
                    // read. Re-establish the proof for variant-only layouts.
                    if (projection.check_tag) {
                        const tag = try b.emit(loc, m.int, .{ .tag = base });
                        const lit = try b.emit(loc, m.int, .{ .constant = k.tag });
                        const next = id(b.blocks.items.len) + 1;
                        try b.finish(loc, .{ .branch = .{ .cond = try b.equal(loc, tag, lit), .yes = .{ .block = next + 1 }, .no = .{ .block = next } } });
                        try b.finish(loc, .unreachable_case);
                    }
                    return b.emit(loc, fields[index], .{ .field = .{ .base = base, .tag = k.tag, .index = index } });
                }
                return b.call(loc, x.name, x.args);
            },
            .unsafe_block => |x| return b.expr(x),
            .lambda => return b.c.d.fail(loc, "unresolved closure type", .{}),
            .neg => |x| {
                const v = try b.expr(x);
                if (x.data == .float) return b.emit(loc, m.float, .{ .call = .{ .target = .{ .foreign = "fl_float_neg" }, .args = try one(b.a, v) } });
                try b.c.unify(x.loc, m.int, b.ty(v));
                return b.emit(loc, m.int, .{ .neg = v });
            },
            .binary => |x| {
                const l = try b.expr(x.lhs);
                const r = try b.expr(x.rhs);
                if (x.op == .eq or x.op == .ne) {
                    const same = if (x.schema) |schema| blk: {
                        const t = try b.c.typeRef(schema.ty);
                        try b.c.unify(loc, t, b.ty(l));
                        try b.c.unify(loc, t, b.ty(r));
                        const layout = try b.emit(loc, m.string, .{ .literal = schema.layout });
                        break :blk try b.emit(loc, m.boolean, .{ .call = .{ .target = .{ .foreign = "fl_equal" }, .args = try b.a.dupe(V, &.{ l, r, layout }) } });
                    } else if (x.op == .ne and b.c.root(b.ty(l)) == m.float) {
                        try b.c.unify(loc, m.float, b.ty(r));
                        return b.emit(loc, m.boolean, .{ .call = .{ .target = .{ .foreign = "fl_float_ne" }, .args = try b.a.dupe(V, &.{ l, r }) } });
                    } else try b.equal(loc, l, r);
                    if (x.op == .eq) return same;
                    return b.equal(loc, same, try b.emit(loc, m.boolean, .{ .constant = 0 }));
                }
                if (x.op.floatSymbol()) |name| {
                    try b.c.unify(x.lhs.loc, m.float, b.ty(l));
                    try b.c.unify(x.rhs.loc, m.float, b.ty(r));
                    const result = switch (x.op) {
                        .flt, .fle, .fgt, .fge => m.boolean,
                        else => m.float,
                    };
                    return b.emit(loc, result, .{ .call = .{ .target = .{ .foreign = name }, .args = try b.a.dupe(V, &.{ l, r }) } });
                }
                try b.c.unify(x.lhs.loc, m.int, b.ty(l));
                try b.c.unify(x.rhs.loc, m.int, b.ty(r));
                const result: Ty = switch (x.op) {
                    .lt, .le, .gt, .ge => m.boolean,
                    else => m.int,
                };
                const op = std.meta.stringToEnum(m.Binary, @tagName(x.op)).?;
                return b.emit(loc, result, .{ .binary = .{ .op = op, .lhs = l, .rhs = r } });
            },
            .block => |stmts| {
                const base = b.locals.items.len;
                defer b.locals.shrinkRetainingCapacity(base);
                var last: ?V = null;
                for (stmts) |s| {
                    last = try b.expr(s.value);
                    if (s.ty) |r| try b.c.unify(r.loc, try b.c.typeRef(r), b.ty(last.?));
                    if (s.binding) |name| {
                        try b.bind(s.loc, name, last.?, b.locals.items.len);
                    }
                }
                return last orelse b.emit(loc, m.nil, .{ .constant = 0 });
            },
            .match => |x| {
                const v = try b.expr(x.value);
                if (try b.arrayRead(x.value, v, x.arms)) |args| {
                    // Keep the Result type for pattern checking and coverage.
                    // Only the tag, never the box, reaches the generated IR.
                    b.insts.items[b.insts.items.len - 1].op.call.target = .{ .foreign = "fl_array_get_tag" };
                    const result = b.ty(v);
                    b.values.items[v] = m.int;
                    return b.match(loc, v, x.arms, .{ .tag = v, .array = .{ .result = result, .args = args } });
                }
                if (x.value.data != .call or !eq(x.value.data.call.name, "bytes.slice") or
                    !eq(b.c.moduleFor("bytes") orelse "", "flint/bytes") or !utf8OrEmpty(x.arms))
                    return b.match(loc, v, x.arms, .{});

                // Check the original arms and keep their type constraints. Only
                // discard the two Result matches, never the argument expressions
                // (which can themselves branch, trap or have side effects).
                const start = b.blocks.items.len;
                const prefix = b.insts;
                b.insts = .empty;
                const result = try b.match(loc, v, x.arms, .{});
                const ty_result = b.ty(result);
                b.params = b.blocks.items[start].params;
                b.insts = prefix;
                const args = b.insts.pop().?.op.call.args;
                b.blocks.shrinkRetainingCapacity(start);
                b.values.shrinkRetainingCapacity(v);
                return b.emit(loc, ty_result, .{ .call = .{ .target = .{ .foreign = "fl_bytes_slice_utf8_or_empty" }, .args = args } });
            },
        }
    }

    // Lumberhack (doi:10.1145/3674634): eliminate the intermediate constructor
    // only when no arm can capture it. Reuse the already evaluated arguments.
    fn arrayRead(b: *Body, e: *const m.Expr, v: V, arms: []const m.Arm) Error!?[]const V {
        if (e.data != .call or !std.mem.endsWith(u8, e.data.call.name, "_get")) return null;
        const q = try b.c.qualify(e.loc, e.data.call.name);
        if (!eq(q.module orelse "", "flint/array") or !std.mem.startsWith(u8, q.name, "0spec")) return null;
        const result = b.c.nodes.items[b.c.root(b.ty(v))];
        if (result != .result or m.managed(b.c.root(result.result[0]))) return null;
        for (arms) |arm| switch (arm.pattern.data) {
            .name => |n| if (!eq(n, "_")) return null,
            .constructor => |k| if (!eq(k.name, "Ok") and !eq(k.name, "Error")) return null,
            else => return null,
        };
        return b.insts.getLast().op.call.args;
    }

    // Fuse only Ok(raw) -> case bytes.to_string(raw) { Ok(s) -> s ... }
    // with an empty string on both errors. A different binding or fallback
    // can expose the original buffer or distinguish the two failures.
    fn utf8OrEmpty(outer: []const m.Arm) bool {
        var arms = outer;
        for (0..2) |level| {
            if (arms.len != 2 or arms[1].body.data != .string or arms[1].body.data.string.len != 0) return false;
            for (arms, [_]Str{ "Ok", "Error" }) |arm, name| {
                if (arm.pattern.data != .constructor) return false;
                const k = arm.pattern.data.constructor;
                if (!eq(k.name, name) or k.args.len != 1 or k.args[0].data != .name) return false;
            }
            if (!eq(arms[1].pattern.data.constructor.args[0].data.name, "_")) return false;
            const binding = arms[0].pattern.data.constructor.args[0].data.name;
            if (eq(binding, "_") or isCtor(binding)) return false;
            const body = arms[0].body.data;
            if (level == 1) return body == .name and eq(body.name, binding);
            if (body != .match or body.match.value.data != .call) return false;
            const conversion = body.match.value.data.call;
            if (!eq(conversion.name, "bytes.to_string") or conversion.args.len != 1 or
                conversion.args[0].data != .name or !eq(conversion.args[0].data.name, binding)) return false;
            arms = body.match.arms;
        }
        unreachable;
    }

    // DESIGN §14: the yes edge dominates every field projection. All failed
    // tests in a nested pattern continue at the same next arm, never its body.
    fn guard(b: *Body, loc: Loc, cond: V, miss: *List(u32)) !void {
        const i = id(b.blocks.items.len);
        try miss.append(b.a, i);
        try b.finish(loc, .{ .branch = .{ .cond = cond, .yes = .{ .block = i + 1 }, .no = .{ .block = undefined } } });
    }
    fn bitPattern(b: *Body, loc: Loc, segments: []const m.Pattern, input: V, base: usize, miss: *List(u32)) Error!Pat {
        const c = b.c;
        const length = c.signatures.items[(try c.lookup(loc, m.bit_prefix ++ "bit_size")).kind.function];
        try c.unify(loc, length.params[0], b.ty(input));
        // Gustafsson, Programming Efficiently with Binaries and Bit Strings
        // (2007), §5.2. Keep an immutable bit offset instead of a tail box.
        // Decide before emitting anything: dynamic widths can depend on
        // previous bindings, and bytes tails can fail on alignment.
        fixed: {
            var total: i64 = 0;
            var tail = false;
            for (segments, 0..) |seg, i| {
                const k = seg.data.constructor;
                const size = k.bit_size.?.data;
                if (size != .int) break :fixed;
                const flags = k.args[1].data.int;
                if (i + 1 == segments.len and eq(k.name, m.bit_prefix ++ "read_bits") and size.int == -1 and flags == 1) {
                    tail = true;
                    break;
                }
                const unit = flags & 511;
                if (!eq(k.name, m.bit_prefix ++ "read_int") or unit == 0 or size.int <= 0 or size.int > @divTrunc(64, unit)) break :fixed;
                total += size.int * unit;
            }
            if (total == 0) break :fixed;
            const n = try b.emit(loc, m.int, .{ .call = .{ .target = length.target, .args = try one(b.a, input) } });
            const required = try b.emit(loc, m.int, .{ .constant = total });
            try b.guard(loc, try b.emit(loc, m.boolean, .{ .binary = .{ .op = if (tail) .ge else .eq, .lhs = n, .rhs = required } }), miss);
            var offset: i64 = 0;
            for (segments) |seg| {
                const k = seg.data.constructor;
                const pat = k.args[0];
                const flags = k.args[1].data.int;
                const width = if (offset == total) 0 else k.bit_size.?.data.int * (flags & 511);
                if (pat.data != .name or !eq(pat.data.name, "_")) {
                    const reader = if (width == 0) m.bit_prefix ++ "tail_at" else m.bit_prefix ++ "int_at";
                    const sig = c.signatures.items[(try c.lookup(seg.loc, reader)).kind.function];
                    const args = try b.a.alloc(V, sig.params.len);
                    args[0] = input;
                    args[1] = try b.emit(seg.loc, m.int, .{ .constant = offset });
                    if (width != 0) {
                        args[2] = try b.emit(seg.loc, m.int, .{ .constant = width });
                        args[3] = try b.emit(seg.loc, m.int, .{ .constant = flags });
                    }
                    const field = try b.emit(seg.loc, sig.result, .{ .call = .{ .target = sig.target, .args = args } });
                    _ = try b.pattern(pat, field, base, miss, null);
                }
                offset += width;
            }
            return .{ .count = 0 };
        }
        var rest = input;
        for (segments) |seg| {
            const k = seg.data.constructor;
            const size = k.bit_size.?;
            const pat = k.args[0];
            const flags = k.args[1].data.int;
            // An unsized bits tail covers every remaining length. Avoid a
            // redundant read and preserve irrefutability for <<all:bits>>.
            if (eq(k.name, m.bit_prefix ++ "read_bits") and size.data == .int and size.data.int == -1 and flags == 1) {
                const shape = try b.pattern(pat, rest, base, miss, null);
                return if (segments.len == 1) shape else .{ .count = 0 };
            }
            const sig = c.signatures.items[(try c.lookup(seg.loc, k.name)).kind.function];
            const string = eq(k.name, m.bit_prefix ++ "read_string");
            const arg = if (string) blk: {
                const literal = if (pat.data == .constructor) pat.data.constructor.args[0] else pat;
                break :blk try b.emit(literal.loc, m.string, .{ .literal = literal.data.string });
            } else try b.expr(size);
            try c.unify(size.loc, sig.params[1], b.ty(arg));
            const options = try b.emit(seg.loc, m.int, .{ .constant = flags });
            const args = try b.a.dupe(V, &.{ rest, arg, options });
            const read = try b.emit(seg.loc, sig.result, .{ .call = .{ .target = sig.target, .args = args } });
            // Only project Ok after proving its tag. Short input, malformed
            // UTF and misaligned bytes tails all take the normal miss edge.
            const tag = try b.emit(seg.loc, m.int, .{ .tag = read });
            const ok = try b.emit(seg.loc, m.int, .{ .constant = 0 });
            try b.guard(seg.loc, try b.equal(seg.loc, tag, ok), miss);
            const payload = c.nodes.items[c.root(sig.result)].result[0];
            const result = try b.emit(seg.loc, payload, .{ .field = .{ .base = read, .tag = 0, .index = 0 } });
            if (string) {
                if (pat.data == .constructor) _ = try b.pattern(pat.data.constructor.args[1], arg, base, miss, null);
                rest = result;
            } else {
                const fields = c.types.items[c.nodes.items[payload].named].variants[0];
                const field = try b.emit(seg.loc, fields[0], .{ .field = .{ .base = result, .tag = 0, .index = 0 } });
                rest = try b.emit(seg.loc, fields[1], .{ .field = .{ .base = result, .tag = 0, .index = 1 } });
                _ = try b.pattern(pat, field, base, miss, null);
            }
        }
        const n = try b.emit(loc, m.int, .{ .call = .{ .target = length.target, .args = try one(b.a, rest) } });
        const zero = try b.emit(loc, m.int, .{ .constant = 0 });
        try b.guard(loc, try b.equal(loc, n, zero), miss);
        return .{ .count = 0 };
    }
    // Maranget, Compiling Pattern Matching to Good Decision Trees (2008), §1.
    // An arm's first outer test dominates every later miss, even if a guard
    // fails. Aliases see that same subject; child projections need not exist
    // on every path. Never hoist a test or share a guard or suffix owner.
    const StringTest = struct { literal: V, result: V };
    const ArrayRead = struct { result: Ty, args: []const V };
    const Tests = struct { tag: ?V = null, array: ?ArrayRead = null, exact: Map(StringTest) = .empty, prefixes: Map(StringTest) = .empty };

    fn stringTest(b: *Body, loc: Loc, v: V, text: Str, prefix: bool, tests: ?*Tests) Error!StringTest {
        const cache = if (tests) |t| (if (prefix) &t.prefixes else &t.exact) else null;
        if (cache) |map| if (map.get(text)) |known| return known;
        const literal = try b.emit(loc, m.string, .{ .literal = text });
        const result = if (prefix) try b.emit(loc, m.boolean, .{ .call = .{
            .target = .{ .foreign = "fl_string_starts_with" },
            .args = try b.a.dupe(V, &.{ v, literal }),
        } }) else try b.equal(loc, v, literal);
        const comparison = StringTest{ .literal = literal, .result = result };
        if (cache) |map| try map.put(b.a, text, comparison);
        return comparison;
    }

    fn pattern(b: *Body, p: m.Pattern, v: V, base: usize, miss: *List(u32), tests: ?*Tests) Error!Pat {
        const loc = p.loc;
        const name = switch (p.data) {
            .string => |s| {
                const comparison = try b.stringTest(loc, v, s, false, tests);
                try b.guard(loc, comparison.result, miss);
                return .{ .count = 0, .text = s };
            },
            .int, .float => {
                const lit = switch (p.data) {
                    .int => |n| try b.emit(loc, m.int, .{ .constant = n }),
                    .float => |bits| try b.emit(loc, m.float, .{ .constant = bits }),
                    else => unreachable,
                };
                try b.guard(loc, try b.equal(loc, v, lit), miss);
                return switch (p.data) {
                    .int => |n| .{ .count = 0, .number = n },
                    .float => |bits| .{ .count = 0, .number = bits },
                    else => unreachable,
                };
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
        if (eq(name, "Bits$")) return b.bitPattern(loc, args, v, base, miss);
        if (eq(name, "Alias$")) {
            const shape = try b.pattern(args[0], v, base, miss, tests);
            try b.bind(args[1].loc, args[1].data.name, v, base);
            return shape;
        }
        if (eq(name, "Prefix$")) {
            try b.c.unify(loc, b.ty(v), m.string);
            const text = args[0].data.string;
            const suffix = args[1];
            const comparison = try b.stringTest(loc, v, text, true, tests);
            if (args.len == 3) try b.bind(args[2].loc, args[2].data.name, comparison.literal, base);
            // Gleam requires a default row even for an empty string prefix.
            try b.guard(loc, comparison.result, miss);
            if (!eq(suffix.data.name, "_")) {
                const n = try b.emit(loc, m.int, .{ .constant = @intCast(text.len) });
                const tail_args = try b.a.dupe(V, &.{ v, n });
                const tail = try b.emit(suffix.loc, m.string, .{ .call = .{ .target = .{ .foreign = "fl_suffix" }, .args = tail_args } });
                try b.bind(suffix.loc, suffix.data.name, tail, base);
            }
            return .{ .count = 0, .text = text, .prefix = true };
        }
        const k = try b.c.constructor(loc, name);
        const fields = try b.c.fields(k);
        if (fields.len != args.len) return b.c.d.fail(loc, "pattern '{s}' expects {d} fields, got {d}", .{ name, fields.len, args.len });
        const count = if (b.c.nodes.items[k.ty] == .result) 2 else b.c.types.items[k.ty].variants.len;
        const read = if (tests) |t| t.array else null;
        try b.c.unify(loc, if (read) |a| a.result else b.ty(v), k.ty);
        // Inside an already guarded pattern, a single-variant child cannot
        // fail its tag test. Keep its projections together so Owned IR can
        // borrow the child from the outer box until the last projection.
        if (count != 1 or miss.items.len == 0) {
            const tag = (if (tests) |t| t.tag else null) orelse try b.emit(loc, m.int, .{ .tag = v });
            if (tests) |t| t.tag = tag;
            const lit = try b.emit(loc, m.int, .{ .constant = k.tag });
            try b.guard(loc, try b.equal(loc, tag, lit), miss);
        }
        const children = try b.a.alloc(Pat, args.len);
        for (args, fields, children, 0..) |arg, t, *child, i| {
            // Keep the wildcard column for covers(), but don't project
            // a value that bind() discards. For a managed field that would
            // retain and immediately release the child (runtime.c: fl_field).
            if (arg.data == .name and eq(arg.data.name, "_")) {
                child.* = .{};
                continue;
            }
            const field = if (read) |a|
                try b.emit(arg.loc, t, if (k.tag == 0) .{ .call = .{ .target = .{ .foreign = "fl_array_get_scalar" }, .args = a.args } } else .{ .constant = 0 })
            else
                try b.emit(arg.loc, t, .{ .field = .{ .base = v, .tag = k.tag, .index = id(i) } });
            child.* = try b.pattern(arg, field, base, miss, null);
        }
        return .{ .count = count, .tag = k.tag, .args = children };
    }
    fn coveredBy(b: *Body, rows: []const Row, shape: Pat) Error!bool {
        // Only the recursive specialization matrices die with this query.
        // The original rows must survive even a nested match in an arm.
        _ = b.coverage.reset(.retain_capacity);
        return covers(b.coverage.allocator(), rows, &.{shape});
    }
    fn missingPatterns(b: *Body, rows: []const Row, subject: Ty) Error!Str {
        _ = b.coverage.reset(.retain_capacity);
        const ca = b.coverage.allocator();
        var found: List(Row) = .empty;
        try findWitnesses(ca, rows, 1, 4, &found);
        if (found.items.len == 0) return "_";
        const shown = @min(found.items.len, 3);
        var parts: List(Str) = .empty;
        for (found.items[0..shown]) |row| {
            try parts.append(b.a, try formatWitness(b.c, b.a, subject, row[0]));
        }
        const joined = try std.mem.join(b.a, ", ", parts.items);
        if (found.items.len > 3) return std.fmt.allocPrint(b.a, "{s}, ...", .{joined});
        return joined;
    }
    fn match(b: *Body, loc: Loc, v: V, arms: []const m.Arm, initial: Tests) Error!V {
        const result = try b.c.node(.{ .unknown = loc });
        const jumps = try b.a.alloc(u32, arms.len);
        const rows = try b.a.alloc(Row, arms.len);
        var covered: usize = 0;
        var miss: List(u32) = .empty;
        var tests = initial;
        for (arms, jumps) |arm, *jump| {
            const base = b.locals.items.len;
            defer b.locals.shrinkRetainingCapacity(base);
            miss.clearRetainingCapacity();
            const shape = try b.pattern(arm.pattern, v, base, &miss, &tests);
            if (try b.coveredBy(rows[0..covered], shape)) return b.c.d.fail(arm.pattern.loc, "unreachable case arm", .{});
            const body = arm.body;
            const stmts = if (body.data == .block) body.data.block else &.{};
            const guarded = stmts.len == 2 and eq(stmts[0].binding orelse "", "guard$");
            if (guarded) {
                const cond = try b.expr(stmts[0].value);
                try b.c.unify(stmts[0].loc, m.boolean, b.ty(cond));
                try b.guard(stmts[0].loc, cond, &miss);
            } else {
                rows[covered] = try b.a.dupe(Pat, &.{shape});
                covered += 1;
            }
            const out = try b.expr(if (guarded) stmts[1].value else body);
            try b.c.unify(arm.body.loc, result, b.ty(out));
            jump.* = id(b.blocks.items.len);
            try b.finish(arm.body.loc, .{ .jump = .{ .block = undefined, .args = try one(b.a, out) } });
            for (miss.items) |block| b.blocks.items[block].term.branch.no.block = id(b.blocks.items.len);
        }
        const subject = if (tests.array) |a| a.result else b.ty(v);
        if (!try b.coveredBy(rows[0..covered], .{})) return b.c.d.fail(loc, "non-exhaustive case: missing {s}", .{try b.missingPatterns(rows[0..covered], subject)});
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
pub const Pat = struct {
    count: ?usize = null,
    tag: u32 = 0,
    args: Row = &.{},
    number: ?i64 = null,
    text: ?Str = null,
    prefix: bool = false,

    fn includes(p: Pat, target: Pat, tag: usize) bool {
        if (p.count == null) return true;
        if (p.count.? != 0) return p.tag == tag;
        if (p.number) |n| return target.number == n;
        if (p.text) |s| {
            const t = target.text orelse return false;
            return if (p.prefix) std.mem.startsWith(u8, t, s) else !target.prefix and eq(t, s);
        }
        return false; // Dynamic bit-array reads are not comparable.
    }
};
pub const Row = []const Pat;
fn specializeRow(a: A, row: Row, arity: usize) Error!Row {
    if (arity == 0) return row[1..];
    const next = try a.alloc(Pat, arity + row.len - 1);
    if (row[0].count == null) @memset(next[0..arity], .{}) else @memcpy(next[0..arity], row[0].args);
    @memcpy(next[arity..], row[1..]);
    return next;
}
fn covers(a: A, rows: []const Row, target: Row) Error!bool {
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
    const head = target[0];
    const start = head.tag;
    for (start..if (head.count == null) @max(1, count) else start + 1) |tag| {
        var arity: usize = head.args.len;
        for (rows) |row| if (row[0].count != null and row[0].tag == tag) {
            arity = row[0].args.len;
            break;
        };
        var n: usize = 0;
        for (rows) |row| {
            if (!row[0].includes(head, tag)) continue;
            sub[n] = try specializeRow(a, row, arity);
            n += 1;
        }
        if (!try covers(a, sub[0..n], try specializeRow(a, target, arity))) return false;
    }
    return true;
}

pub fn findWitnesses(a: A, rows: []const Row, cols: usize, limit: usize, out: *List(Row)) Error!void {
    if (out.items.len >= limit) return;
    if (rows.len == 0) {
        const wild = try a.alloc(Pat, cols);
        @memset(wild, .{});
        try out.append(a, wild);
        return;
    }
    if (cols == 0) return;
    for (rows) |row| {
        for (row) |p| {
            if (p.count != null) break;
        } else return;
    }
    var count: usize = 0;
    for (rows) |row| if (row[0].count) |n| {
        if (n > 0) {
            count = n;
            break;
        }
    };
    if (count > 0) {
        const sub = try a.alloc(Row, rows.len);
        for (0..count) |tag| {
            if (out.items.len >= limit) break;
            var seen = false;
            var arity: usize = 0;
            for (rows) |row| if (row[0].count != null and row[0].count.? > 0 and row[0].tag == tag) {
                seen = true;
                arity = row[0].args.len;
                break;
            };
            if (!seen) {
                var n: usize = 0;
                for (rows) |row| {
                    if (row[0].count == null) {
                        sub[n] = row[1..];
                        n += 1;
                    }
                }
                var tails: List(Row) = .empty;
                try findWitnesses(a, sub[0..n], cols - 1, limit - out.items.len, &tails);
                for (tails.items) |tail| {
                    const full = try a.alloc(Pat, cols);
                    full[0] = .{ .count = count, .tag = id(tag), .args = &.{} };
                    @memcpy(full[1..], tail);
                    try out.append(a, full);
                    if (out.items.len >= limit) break;
                }
            } else {
                var n: usize = 0;
                for (rows) |row| {
                    if (row[0].count == null or (row[0].count.? > 0 and row[0].tag == tag)) {
                        sub[n] = try specializeRow(a, row, arity);
                        n += 1;
                    }
                }
                var nested: List(Row) = .empty;
                try findWitnesses(a, sub[0..n], arity + cols - 1, limit - out.items.len, &nested);
                for (nested.items) |w| {
                    const full = try a.alloc(Pat, cols);
                    full[0] = .{ .count = count, .tag = id(tag), .args = w[0..arity] };
                    @memcpy(full[1..], w[arity..]);
                    try out.append(a, full);
                    if (out.items.len >= limit) break;
                }
            }
        }
        return;
    }
    const def_rows = try a.alloc(Row, rows.len);
    var n: usize = 0;
    for (rows) |row| {
        if (row[0].count == null) {
            def_rows[n] = row[1..];
            n += 1;
        }
    }
    var tails: List(Row) = .empty;
    try findWitnesses(a, def_rows[0..n], cols - 1, limit - out.items.len, &tails);
    for (tails.items) |tail| {
        const full = try a.alloc(Pat, cols);
        full[0] = .{};
        @memcpy(full[1..], tail);
        try out.append(a, full);
        if (out.items.len >= limit) break;
    }
}

fn findVariantName(c: *Check, type_idx: Ty, tag: u32) Str {
    const full = c.types.items[type_idx].name;
    if (std.mem.findScalar(u8, full, '.')) |dot| {
        if (c.scopes.getPtr(full[0..dot])) |scope| {
            var it = scope.values.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.kind == .ctor) {
                    const k = entry.value_ptr.kind.ctor;
                    if (k.tag == tag and c.nodes.items[c.root(k.ty)] == .named and c.nodes.items[c.root(k.ty)].named == type_idx) {
                        const raw = entry.key_ptr.*;
                        return if (std.mem.findScalar(u8, raw, '$')) |dollar| raw[0..dollar] else raw;
                    }
                }
            }
        }
    }
    var scopes = c.scopes.valueIterator();
    while (scopes.next()) |scope| {
        var it = scope.values.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.kind == .ctor) {
                const k = entry.value_ptr.kind.ctor;
                if (k.tag == tag and c.nodes.items[c.root(k.ty)] == .named and c.nodes.items[c.root(k.ty)].named == type_idx) {
                    const raw = entry.key_ptr.*;
                    return if (std.mem.findScalar(u8, raw, '$')) |dollar| raw[0..dollar] else raw;
                }
            }
        }
    }
    return "_";
}

fn formatListWitness(c: *Check, a: A, type_idx: Ty, pat: Pat) Error!Str {
    if (pat.count == null) return "_";
    if (pat.tag == 0) return "[]";
    const variants = c.types.items[type_idx].variants;
    const elem_ty: ?Ty = if (variants.len > 1 and variants[1].len >= 1) variants[1][0] else null;
    var elems: List(Str) = .empty;
    var cur = pat;
    while (cur.count != null and cur.tag == 1) {
        const head_pat = if (cur.args.len > 0) cur.args[0] else Pat{};
        const head_str = if (elem_ty) |et| try formatWitness(c, a, et, head_pat) else "_";
        try elems.append(a, head_str);
        cur = if (cur.args.len > 1) cur.args[1] else Pat{};
    }
    const items = try std.mem.join(a, ", ", elems.items);
    if (cur.count != null and cur.tag == 0) return std.fmt.allocPrint(a, "[{s}]", .{items});
    return std.fmt.allocPrint(a, "[{s}, .._]", .{items});
}

fn formatWitness(c: *Check, a: A, ty: Ty, pat: Pat) Error!Str {
    if (pat.count == null) return "_";
    const r = c.root(ty);
    switch (c.nodes.items[r]) {
        .result => |pair| {
            const arg_pat = if (pat.args.len > 0) pat.args[0] else Pat{};
            if (pat.tag == 0) return std.fmt.allocPrint(a, "Ok({s})", .{try formatWitness(c, a, pair[0], arg_pat)});
            return std.fmt.allocPrint(a, "Error({s})", .{try formatWitness(c, a, pair[1], arg_pat)});
        },
        .named => |idx| {
            if (idx == m.boolean) return if (pat.tag == 0) "False" else "True";
            if (idx == m.nil) return "Nil";
            const info = c.types.items[idx];
            if (std.mem.startsWith(u8, info.name, "0closures.List") or eq(info.name, "List")) {
                return formatListWitness(c, a, idx, pat);
            }
            if (std.mem.startsWith(u8, info.name, "0closures.Tuple$") or std.mem.startsWith(u8, info.name, "Tuple$")) {
                const fields = if (info.variants.len > 0) info.variants[0] else &[_]Ty{};
                var parts = try a.alloc(Str, fields.len);
                for (fields, 0..) |ft, i| {
                    const fp = if (i < pat.args.len) pat.args[i] else Pat{};
                    parts[i] = try formatWitness(c, a, ft, fp);
                }
                return std.fmt.allocPrint(a, "#({s})", .{try std.mem.join(a, ", ", parts)});
            }
            const name = findVariantName(c, idx, pat.tag);
            const fields = if (pat.tag < info.variants.len) info.variants[pat.tag] else &[_]Ty{};
            if (fields.len == 0) return name;
            var parts = try a.alloc(Str, fields.len);
            for (fields, 0..) |ft, i| {
                const fp = if (i < pat.args.len) pat.args[i] else Pat{};
                parts[i] = try formatWitness(c, a, ft, fp);
            }
            return std.fmt.allocPrint(a, "{s}({s})", .{ name, try std.mem.join(a, ", ", parts) });
        },
        else => return "_",
    }
}

fn symbol(a: A, mod: Str, name: Str) !Str {
    if (eq(mod, "main") and eq(name, "main")) return "fl_main";
    // rt.h and the C shims own these spellings. LLVM LangRef §Identifiers:
    // paths are arbitrary bytes, but we emit unquoted names and C identifiers.
    if (eq(mod, "flint/task") and std.mem.startsWith(u8, name, "invoke_")) return std.fmt.allocPrint(a, "fl_{s}", .{name});
    // Every fl_<word>_ prefix that a runtime object or generated adapter
    // defines. The test below checks this list against the C sources.
    var runtime = false;
    inline for (m.runtime_modules ++ .{ "string", "actor", "args", "array", "assert", "bit", "bits", "buffer", "c", "champ", "chan", "concat", "dict", "exit", "external", "field", "float", "frame", "group", "host", "int", "invoke", "list", "lookup", "loop", "native", "owner", "prefix", "print", "println", "ray", "read", "sql", "str", "sup", "take", "task", "to", "valid", "writer" }) |reserved| {
        if (eq(mod, reserved)) runtime = true;
    }
    // Reserve the leading 0 for hex paths and the first underscore for the
    // module boundary, so neither 0<hex>.f nor a_b.c can alias another path.
    if (!runtime and mod.len != 0 and mod[0] != '0') {
        for (mod) |ch| {
            if (!std.ascii.isAlphanumeric(ch)) break;
        } else return std.fmt.allocPrint(a, "fl_{s}_{s}", .{ mod, name });
    }
    return std.fmt.allocPrint(a, "fl_0{x}_{s}", .{ mod, name });
}

// DESIGN §13, following Zig's separation of names, types and values
// (https://mlugg.co.uk/posts/incremental-compilation-internals/). There is
// no conditional compilation: enumerate reads from today's syntax rather
// than chasing yesterday's edges after a name disappears. Only successfully
// checked groups get records. Failed lookups are always retried.
const Query = struct {
    parent: usize,
    inputs: core.Writer,
    locations: List(Loc) = .empty,
    members: List(usize) = .empty,
    key: List(u8) = .empty,
    hit: bool = false,

    fn root(queries: []Query, start: usize) usize {
        var i = start;
        while (queries[i].parent != i) {
            queries[i].parent = queries[queries[i].parent].parent;
            i = queries[i].parent;
        }
        return i;
    }

    fn contract(q: *Query, c: *Check, t: Ty) A.Error!void {
        const n = c.nodes.items[t];
        try q.inputs.write(std.meta.activeTag(n));
        switch (n) {
            .named => |i| try q.inputs.write(c.types.items[i].name),
            .result => |pair| for (pair) |child| try q.contract(c, child),
            .unknown => {},
            .link => unreachable, // No body constraints yet.
        }
    }

    fn signature(q: *Query, c: *Check, i: usize) !bool {
        const sig = c.signatures.items[i];
        try q.inputs.write(q.inputs.symbols[i]);
        try q.inputs.write(id(sig.params.len));
        var inferred = c.nodes.items[sig.result] == .unknown;
        for (sig.params) |t| {
            try q.contract(c, t);
            inferred = inferred or c.nodes.items[t] == .unknown;
        }
        try q.contract(c, sig.result);
        return inferred;
    }

    fn dependency(queries: []Query, i: usize, c: *Check, name: Str, pattern: bool) !void {
        const q = &queries[i];
        var scope: ?*Scope = c.scope;
        var local = name;
        if (std.mem.findScalar(u8, name, '.')) |dot| {
            const mod = c.moduleFor(name[0..dot]);
            try q.inputs.write(mod); // Includes absent aliases and standard modules.
            scope = if (mod) |path| c.scopes.getPtr(path) else null;
            local = name[dot + 1 ..];
        }
        const decl = if (scope) |s| s.values.get(local) else null;
        try q.inputs.write(decl != null);
        const d = decl orelse return;
        try q.inputs.write(d.public);
        try q.inputs.write(std.meta.activeTag(d.kind));
        switch (d.kind) {
            .function => |callee| {
                // Monomorphic unknowns can be constrained in either
                // direction, even by a later caller. Reuse the entire connected
                // component or none of it. Annotated calls stop propagation.
                if (try q.signature(c, callee)) queries[root(queries, i)].parent = root(queries, callee);
            },
            .ctor => |k| {
                const ty = c.types.items[k.ty];
                try q.inputs.write(ty.name);
                try q.inputs.write(k.tag);
                if (pattern) try q.inputs.write(id(ty.variants.len)); // Coverage reads even unnamed alternatives.
                const fields = ty.variants[k.tag];
                try q.inputs.write(id(fields.len));
                for (fields) |t| try q.contract(c, t);
            },
        }
    }

    // Encode the AST in preorder. Local bindings (including a miss before a
    // function call) are fully determined by parameter names and this tree.
    // Only expression and pattern tokens can supply Core source positions.
    fn syntax(queries: []Query, i: usize, c: *Check, x: anytype) A.Error!void {
        const T = @TypeOf(x);
        const q = &queries[i];
        if (T == Loc) return;
        if (T == Str) return q.inputs.write(x);
        if (T == m.Expr or T == m.Pattern) {
            try q.locations.append(c.a, x.loc);
            try syntax(queries, i, c, x.data);
            if (T == m.Expr) switch (x.data) {
                .call => |call| try dependency(queries, i, c, call.name, false),
                .name => |name| if (isCtor(name)) try dependency(queries, i, c, name, false),
                else => {},
            } else switch (x.data) {
                .constructor => |k| try dependency(queries, i, c, k.name, true),
                .name => |name| if (isCtor(name)) try dependency(queries, i, c, name, true),
                else => {},
            }
            return;
        }
        switch (@typeInfo(T)) {
            .optional => {
                try q.inputs.write(x != null);
                if (x) |v| try syntax(queries, i, c, v);
            },
            .@"struct" => inline for (comptime std.meta.fieldNames(T)) |field| try syntax(queries, i, c, @field(x, field)),
            .@"union" => {
                try q.inputs.write(std.meta.activeTag(x));
                switch (x) {
                    inline else => |v| try syntax(queries, i, c, v),
                }
            },
            .pointer => |p| {
                if (p.size == .one) return syntax(queries, i, c, x.*);
                try q.inputs.write(id(x.len));
                for (x) |item| try syntax(queries, i, c, item);
            },
            else => try q.inputs.write(x),
        }
    }

    fn load(c: *Check, cache: *Cache, modules: []const m.Module, symbols: []const Str, functions: []m.Function) ![]Query {
        const a = c.a;
        const queries = try a.alloc(Query, symbols.len);
        var targets: Map(u32) = .empty;
        var names: Map(Ty) = .empty;
        for (c.types.items, 0..) |ty, t| try names.put(a, ty.name, id(t));
        for (queries, symbols, 0..) |*q, sym, i| {
            q.* = .{ .parent = i, .inputs = .{ .a = a, .symbols = symbols } };
            try targets.put(a, sym, id(i));
        }
        var idx: usize = 0;
        for (modules) |mod| {
            c.scope = c.scopes.getPtr(mod.name).?;
            for (mod.functions) |f| {
                const q = &queries[idx];
                _ = try q.signature(c, idx);
                for (f.params) |param| try q.inputs.write(param.name);
                try syntax(queries, idx, c, f.body);
                idx += 1;
            }
        }
        for (queries, 0..) |*q, i| {
            const group = &queries[root(queries, i)];
            if (group.members.items.len == 0) try group.key.appendSlice(a, "sema-core-v7\x00");
            try group.members.append(a, i);
            var hash: [32]u8 = undefined;
            std.crypto.hash.Blake3.hash(q.inputs.bytes.items, &hash, .{});
            try group.key.appendSlice(a, &hash);
        }
        groups: for (queries) |*group| {
            if (group.members.items.len == 0) continue;
            const data = cache.get(a, group.key.items) orelse continue;
            var r = core.Reader{ .a = a, .bytes = data, .symbols = &targets, .names = &names };
            for (group.members.items) |i| functions[i] = r.function(c, symbols[i], queries[i].locations.items) catch continue :groups;
            if (r.bytes.len == 0) for (group.members.items) |i| {
                queries[i].hit = true;
            };
        }
        return queries;
    }
};

pub fn lower(a: A, d: *m.Diagnostic, modules: []const m.Module) !m.Program {
    return check(a, d, modules, null, false);
}

pub fn lowerCached(a: A, d: *m.Diagnostic, modules: []const m.Module, cache: *Cache) !m.Program {
    return check(a, d, modules, cache, false);
}

pub fn check(a: A, d: *m.Diagnostic, modules: []const m.Module, cache: ?*Cache, library: bool) !m.Program {
    d.issues.clearRetainingCapacity();
    d.resetCurrent();
    var c = Check{ .a = a, .d = d };
    for (m.primitives) |name| _ = try c.named(name);
    var main_loc = Loc{ .path = "src/main.fl", .line = 1, .column = 1 };
    var main_index: ?u32 = null;
    // Allocate all nominal identities before resolving fields (recursive ADTs).
    for (modules) |mod| {
        const loc = Loc{ .path = mod.path, .line = 1, .column = 1 };
        if (eq(mod.name, "main")) main_loc = loc;
        if (c.scopes.contains(mod.name) or isStd(mod.name)) return d.fail(loc, "duplicate module '{s}'", .{mod.name});
        var scope = Scope{};
        for (mod.types) |t| {
            if (m.primitive(t.name) != null or eq(t.name, "Result") or scope.types.contains(t.name)) return d.fail(t.loc, "duplicate type '{s}'", .{t.name});
            const full = try std.fmt.allocPrint(a, "{s}.{s}", .{ mod.name, t.name });
            try scope.types.put(a, t.name, .{ .ty = try c.named(full), .public = t.public });
        }
        try c.scopes.put(a, mod.name, scope);
    }
    const nominal_count = c.types.items.len;
    var function_symbols: List(Str) = .empty;
    for (modules) |mod| {
        c.scope = c.scopes.getPtr(mod.name).?;
        for (mod.imports) |imp| {
            if (!isStd(imp.name) and !c.scopes.contains(imp.name)) return d.fail(imp.loc, "unknown module '{s}'", .{imp.name});
            const alias = imp.qualifier() orelse continue;
            if (c.scope.imports.contains(alias)) return d.fail(imp.loc, "duplicate import '{s}'", .{alias});
            try c.scope.imports.put(a, alias, imp.name);
        }
        for (mod.types) |t| {
            const ty = c.scope.types.get(t.name).?.ty;
            if (t.variants.len == 0) return d.fail(t.loc, "a type needs at least one variant", .{});
            const variants = try a.alloc([]const Ty, t.variants.len);
            for (t.variants, variants, 0..) |variant, *fields, tag| {
                if (variant.fields.len > 64) return d.fail(variant.loc, "at most 64 fields per variant", .{});
                const handle = m.nativeHandle(mod.path, t.name);
                try c.declare(variant.loc, variant.name, .{ .public = t.constructorsPublic() and !handle, .kind = .{ .ctor = .{ .ty = ty, .tag = id(tag) } } });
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
            for (f.params, params) |p, *t| t.* = try c.annotation(p.loc, p.ty);
            const result = try c.annotation(f.loc, f.result);
            if (!library and !f.constant and eq(mod.name, "main") and eq(f.name, "main")) {
                if (!f.public or params.len != 0) return d.fail(f.loc, "expected pub fn main()", .{});
                main_loc = f.loc;
                main_index = index;
            }
            try function_symbols.append(a, try symbol(a, mod.name, f.name));
            try c.signatures.append(a, .{ .params = params, .result = result, .target = .{ .function = index } });
        }
    }
    if (!library and main_index == null) {
        if (!c.scopes.contains("main")) return d.fail(main_loc, "missing main module", .{});
        return d.fail(main_loc, "missing pub fn main()", .{});
    }
    const functions = try a.alloc(m.Function, c.signatures.items.len);
    const symbols = function_symbols.items;
    const resident = if (cache) |store| if (store.editor_core) |*snapshot| snapshot else null else null;
    const hits = if (resident) |snapshot| try snapshot.load(&c, modules, functions) else null;
    const queries = if (resident == null and cache != null) try Query.load(&c, cache.?, modules, symbols, functions) else null;
    var coverage = std.heap.ArenaAllocator.init(a);
    defer coverage.deinit();
    var i: usize = 0;
    for (modules) |mod| {
        c.scope = c.scopes.getPtr(mod.name).?;
        for (mod.functions) |f| {
            defer i += 1;
            if (hits) |reuse| if (reuse[i]) continue;
            if (queries) |qs| {
                if (qs[i].hit) {
                    // Visibility belongs to this declaration, not the cached body.
                    functions[i].public = f.public;
                    continue;
                }
            }
            if (cache) |store| store.checked(symbols[i], "no matching Core for body and dependencies");
            const sig = c.signatures.items[i];
            var b = Body{ .a = a, .c = &c, .coverage = &coverage };
            const params = try a.alloc(V, f.params.len);
            for (f.params, sig.params, params) |p, t, *v| {
                v.* = try b.value(t);
                try b.bind(p.loc, p.name, v.*, 0);
            }
            b.params = params;
            // Only compiler-owned modules can supply a bodyless declaration.
            // Every call still goes through its checked Flint signature.
            const out = if (f.body.data == .block and f.body.data.block.len == 0) blk: {
                if (eq(mod.path, "<flint/int>")) if (std.meta.stringToEnum(m.Builtin, f.name)) |builtin|
                    break :blk try b.emit(f.body.loc, sig.result, .{ .call = .{ .target = .{ .builtin = builtin }, .args = params } });
                if (eq(mod.path, "<flint/string>") and eq(f.name, "append"))
                    break :blk try b.emit(f.body.loc, sig.result, .{ .call = .{ .target = .{ .builtin = .concat }, .args = params } });
                const target = if (eq(mod.path, "<flint/array>")) blk_array: {
                    // Strip the generic instance prefix, e.g. 0spec2_array_new.
                    // Only construction needs the specialized element layout:
                    // the buffer carries it for subsequent reads and edits.
                    const name = f.name[std.mem.find(u8, f.name, "array_").?..];
                    if (eq(name, "array_new") and m.managed(sig.params[1])) break :blk_array "fl_array_new_managed";
                    break :blk_array try std.fmt.allocPrint(a, "fl_{s}", .{name});
                } else if (eq(mod.path, "<flint/actor>")) blk_actor: {
                    // Hex instance prefixes never spell native_ (n, t, i and v aren't hex digits).
                    if (std.mem.find(u8, f.name, "native_")) |at| break :blk_actor try std.fmt.allocPrint(a, "fl_{s}", .{f.name[at..]});
                    if (std.mem.endsWith(u8, f.name, "_actor_launch") or std.mem.endsWith(u8, f.name, "_actor_serve")) break :blk_actor "fl_actor_launch";
                    if (std.mem.endsWith(u8, f.name, "_actor_request")) break :blk_actor "fl_actor_request";
                    if (std.mem.endsWith(u8, f.name, "_actor_post")) break :blk_actor "fl_actor_post";
                    if (std.mem.endsWith(u8, f.name, "_actor_take")) break :blk_actor "fl_actor_take";
                    if (std.mem.endsWith(u8, f.name, "actor_name")) break :blk_actor "fl_actor_name";
                    if (std.mem.endsWith(u8, f.name, "_actor_offer")) break :blk_actor "fl_actor_offer";
                    if (std.mem.endsWith(u8, f.name, "_actor_send")) break :blk_actor "fl_actor_send";
                    if (std.mem.endsWith(u8, f.name, "_actor_send_within")) break :blk_actor "fl_actor_send_within";
                    return d.fail(f.loc, "unknown actor primitive", .{});
                } else if (eq(mod.path, "<flint/supervisor>")) blk_sup: {
                    // After any instance prefix, as for chan_ below.
                    break :blk_sup try std.fmt.allocPrint(a, "fl_{s}", .{f.name[std.mem.find(u8, f.name, "sup_").?..]});
                } else if (eq(mod.path, "<flint/channel>") or eq(mod.path, "<flint/select>")) blk_chan: {
                    // src/channel.c: after the instance prefix (hex digits
                    // never spell chan_), a *_value primitive takes its
                    // payload last. The runtime records that layout.
                    const name = f.name[std.mem.find(u8, f.name, "chan_").?..];
                    if (!std.mem.endsWith(u8, name, "_value")) break :blk_chan try std.fmt.allocPrint(a, "fl_{s}", .{name});
                    const layout: Str = if (m.managed(sig.params[sig.params.len - 1])) "m" else "s";
                    break :blk_chan try std.fmt.allocPrint(a, "fl_{s}_{s}", .{ name, layout });
                } else if (eq(mod.path, "<flint/list>")) blk_list: {
                    if (std.mem.endsWith(u8, f.name, "_restore")) break :blk_list "fl_list_restore";
                    if (!std.mem.endsWith(u8, f.name, "_list_push")) return d.fail(f.loc, "unknown list primitive", .{});
                    break :blk_list "fl_list_push";
                } else if (eq(mod.path, "<flint/dict>"))
                    try std.fmt.allocPrint(a, "fl_{s}", .{f.name[std.mem.find(u8, f.name, "champ_").?..]})
                else if (eq(mod.path, "<flint/task>"))
                    try std.fmt.allocPrint(a, "fl_task_{s}", .{f.name})
                else if (m.runtimeModule(mod.path)) |prefix|
                    try std.fmt.allocPrint(a, "fl_{s}_{s}", .{ prefix, f.name })
                else if (eq(mod.path, "<clang>"))
                    try std.fmt.allocPrint(a, "fl_c_{x}_{s}", .{ mod.name[2..], f.name })
                else
                    return d.fail(f.loc, "expected a final expression", .{});
                break :blk try b.emit(f.body.loc, sig.result, .{ .call = .{ .target = .{ .foreign = target }, .args = params } });
            } else b.expr(f.body) catch |err| {
                if (err != error.InvalidProgram) return err;
                try d.recordCurrent();
                continue;
            };
            // A block's own location is the opening brace. Point a bad return
            // type at the expression supplying the value instead.
            var result_expr = f.body;
            while (result_expr.data == .block and result_expr.data.block.len != 0) {
                const stmts = result_expr.data.block;
                result_expr = stmts[stmts.len - 1].value;
            }
            c.unify(result_expr.loc, sig.result, b.ty(out)) catch |err| {
                if (err != error.InvalidProgram) return err;
                try d.recordCurrent();
                continue;
            };
            try b.finish(result_expr.loc, .{ .ret = out });
            functions[i] = .{ .symbol = symbols[i], .public = f.public, .values = b.values.items, .blocks = b.blocks.items, .result = sig.result };
        }
    }
    if (d.hasIssues()) return d.finishIssues();
    // Freeze the arena-owned slices only after all callers have contributed
    // constraints. Intern Result pairs by concrete payload IDs, not spelling.
    for (0..nominal_count) |t| for (c.types.items[t].variants) |fields| {
        for (@constCast(fields)) |*field| field.* = try c.concrete(field.*);
    };
    for (functions, 0..) |*f, index| {
        if (hits) |reuse| if (reuse[index]) continue; // Resident types are already concrete.
        f.result = try c.concrete(f.result);
        for (@constCast(f.values)) |*t| t.* = try c.concrete(t.*);
        if (queries) |qs| if (qs[index].hit) continue; // Equality is already resolved.
        for (f.blocks) |block| for (@constCast(block.insts)) |*inst| {
            if (inst.op != .binary or inst.op.binary.op != .eq) continue;
            const x = inst.op.binary;
            const t = f.values[x.lhs];
            if (t == m.string) {
                inst.op = .{ .call = .{ .target = .{ .builtin = .str_eq }, .args = try a.dupe(V, &.{ x.lhs, x.rhs }) } };
            } else if (t == m.float) {
                inst.op = .{ .call = .{ .target = .{ .foreign = "fl_float_eq" }, .args = try a.dupe(V, &.{ x.lhs, x.rhs }) } };
            } else if (m.managed(t)) return d.fail(inst.loc, "equality is not defined for {s}", .{c.types.items[t].name});
        };
    }
    if (queries) |qs| for (qs) |group| {
        if (group.hit or group.members.items.len == 0) continue;
        var w = core.Writer{ .a = a, .symbols = symbols };
        for (group.members.items) |member| try w.function(c.types.items, functions[member], qs[member].locations.items);
        cache.?.put(group.key.items, w.bytes.items);
    };
    if (resident) |snapshot| try snapshot.save(modules, functions, c.types.items[nominal_count..], hits.?);
    // Keep the source function callable with its real return type. Only the
    // process discards the result; ordinary ownership lowering drops it here.
    if (main_index) |entry| {
        const wrapper = m.Function{
            .symbol = "fl_entry",
            .public = true,
            .result = m.nil,
            .values = try a.dupe(Ty, &.{ functions[entry].result, m.nil }),
            .blocks = try a.dupe(m.Block, &.{.{
                .loc = main_loc,
                .insts = try a.dupe(m.Inst, &.{
                    .{ .loc = main_loc, .out = 0, .op = .{ .call = .{ .target = .{ .function = entry }, .args = &.{} } } },
                    .{ .loc = main_loc, .out = 1, .op = .{ .constant = 0 } },
                }),
                .term = .{ .ret = 1 },
            }}),
        };
        return .{ .types = c.types.items, .functions = try std.mem.concat(a, m.Function, &.{ functions, &.{wrapper} }) };
    }
    return .{ .types = c.types.items, .functions = functions };
}

const parse = @import("parser.zig").parse;
const testing = std.testing;

test "reuse relocates symbols, nested types and source positions; matches read coverage and tags" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    var cache = Cache.init(testing.io, false);
    defer cache.deinit();
    const caller = "import price\npub fn main() -> Int { case price.get() { Ok(price.Cents(n)) -> n + 1 Ok(price.Free) -> 0 Error(_) -> -1 } }";
    const get = "pub fn get() -> Result(Price, String) { Ok(Cents(13)) }";
    const price = "pub type Price { Free Cents(Int) } ";
    const initial = try parse(a, &d, "main", "main.fl", caller);
    const moved = try parse(a, &d, "main", "other/main.fl", "\n\n" ++ caller);
    const extra = try parse(a, &d, "extra", "extra.fl", "type T { A } fn another() -> Result(Int, Int) { Ok(1) }");
    const original = try parse(a, &d, "price", "price.fl", price ++ get);
    cache.begin(a);
    _ = try lowerCached(a, &d, &.{ initial, original }, &cache);
    const modules = &.{ extra, moved, original };
    cache.begin(a);
    try testing.expectEqualDeep(try lower(a, &d, modules), try lowerCached(a, &d, modules, &cache));
    try testing.expectEqual(1, cache.checks.items.len);
    try testing.expectEqualStrings("fl_extra_another", cache.checks.items[0].symbol);

    const edit = try parse(a, &d, "price", "price.fl", price ++ "pub fn get() -> Result(Price, String) { Ok(Cents(15)) }");
    cache.begin(a);
    try testing.expectEqualDeep(try lower(a, &d, &.{ moved, edit }), try lowerCached(a, &d, &.{ moved, edit }, &cache));
    try testing.expectEqual(1, cache.checks.items.len);
    try testing.expectEqualStrings("fl_price_get", cache.checks.items[0].symbol);

    const reordered = try parse(a, &d, "price", "price.fl", "pub type Price { Cents(Int) Free } " ++ get);
    cache.begin(a);
    try testing.expectEqualDeep(try lower(a, &d, &.{ moved, reordered }), try lowerCached(a, &d, &.{ moved, reordered }, &cache));
    try testing.expectEqual(2, cache.checks.items.len);
    for ([_]Str{
        "pub type Price { Free Cents(Int) Gift } " ++ get,
        price ++ "fn get() -> Result(Price, String) { Ok(Free) }",
        price ++ "pub fn get() -> Int { 0 }",
        price,
    }) |source| {
        const broken = try parse(a, &d, "price", "price.fl", source);
        try testing.expectError(error.InvalidProgram, lower(a, &d, &.{ moved, broken }));
        const expected = d.message;
        cache.begin(a);
        try testing.expectError(error.InvalidProgram, lowerCached(a, &d, &.{ moved, broken }, &cache));
        try testing.expectEqualStrings(expected, d.message);
        try testing.expectEqualStrings("fl_main", cache.checks.items[0].symbol);
    }
}

test "a cached closure dispatcher keeps the file of each lambda" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    var cache = Cache.init(testing.io, false);
    defer cache.deinit();
    // Both lambdas start at line 2, column 32 of their own file.
    const lib = try parse(a, &d, "lib", "src/lib.fl", "fn one() -> Int { 1 }\npub fn mine() -> Int { let f = fn(x) { x + one() } f(1) }");
    const main = try parse(a, &d, "main", "src/main.fl", "import lib\npub fn main() -> Int { let f = fn(x) { x + 2 } f(lib.mine()) }");
    const modules = try @import("specialize.zig").lower(a, &d, &.{ lib, main });
    cache.begin(a);
    _ = try lowerCached(a, &d, modules, &cache);
    cache.begin(a);
    const warm = try lowerCached(a, &d, modules, &cache);
    try testing.expectEqual(0, cache.checks.items.len);
    try testing.expectEqualDeep(try lower(a, &d, modules), warm);
}

test "private inference follows later callers, stopping at explicit signatures" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = m.Diagnostic{ .allocator = a };
    var cache = Cache.init(testing.io, false);
    defer cache.deinit();
    const prefix = "fn same(x, y) { x == y } pub fn main() -> Int { case f() { True -> 1 False -> 0 } } ";
    const text = prefix ++ "fn f() -> Bool { same(\"a\", \"b\") }";
    const ints = prefix ++ "fn f() -> Bool { same(1, 2) }";
    for ([_]Str{ text, ints, text }, [_]usize{ 3, 2, 0 }) |source, count| {
        const mod = try parse(a, &d, "main", "main.fl", source);
        cache.begin(a);
        try testing.expectEqualDeep(try lower(a, &d, &.{mod}), try lowerCached(a, &d, &.{mod}, &cache));
        try testing.expectEqual(count, cache.checks.items.len);
    }
    const removed = try parse(a, &d, "main", "main.fl", prefix ++ "fn f() -> Bool { True }");
    cache.begin(a);
    try testing.expectError(error.InvalidProgram, lowerCached(a, &d, &.{removed}, &cache));
    try testing.expect(std.mem.find(u8, d.message, "cannot infer type") != null);
}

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
    // Error(_) still tests the tag, but never reads the error string.
    for (entry.blocks) |block| for (block.insts) |inst| {
        if (inst.op == .field) try testing.expect(entry.values[inst.out.?] != m.string);
    };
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
        .{ "pub fn bad(x) -> Int { x == x }", "type mismatch" },
        .{ "fn bad() { case 1 { 0 -> 0 } }", "non-exhaustive" },
        .{ "fn bad(x: Result(Bool, Int)) { case x { Ok(True) -> case 1 { 1 -> 1 _ -> 0 } Ok(True) -> 2 _ -> 3 } }", "unreachable case arm" },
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

test "user modules never take a runtime symbol" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // src/int.fl defining random must not become rt.h's fl_int_random.
    inline for (.{ "rt.h", "host.h", "pool.h", "task_failure.h", "runtime.c", "bytes.c", "bit_array.c", "fs_posix.c", "fs_win.c", "process_posix.c", "process_win.c", "pool.c", "task_map.c", "task_scope.c", "actor.c", "actor.h", "native_owner.c", "native_owner.h", "supervisor.c", "channel.c", "channel.h", "reactor.h", "reactor.c", "timer_service.h", "timer_service.c", "task_race.c", "blocking_pool.h", "blocking_pool.c", "host.c", "pal_thread.h", "win_text.h" }) |file| {
        const text: Str = @embedFile(file);
        var i: usize = 0;
        while (std.mem.findPos(u8, text, i, "fl_")) |start| {
            var end = start;
            while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_')) end += 1;
            i = end;
            if (start > 0 and (std.ascii.isAlphanumeric(text[start - 1]) or text[start - 1] == '_')) continue;
            const word = text[start + 3 .. end];
            const split = std.mem.findScalar(u8, word, '_') orelse continue;
            if (split == 0 or split + 1 == word.len) continue;
            const generated = try symbol(a, word[0..split], word[split + 1 ..]);
            if (std.mem.eql(u8, generated, text[start..end])) {
                std.debug.print("{s}: {s}\n", .{ file, generated });
                return error.TestUnexpectedResult;
            }
        }
    }
    try testing.expectEqualStrings("fl_pricing_calculate_tax", try symbol(a, "pricing", "calculate_tax"));
}
