//! Shared syntax and function-local IR. See DESIGN §§13–15. Source slices and
//! node storage live in the build arena, including decoded UTF-8 literals.
const std = @import("std");
pub const Str = []const u8;

// Resident editor snapshots outlive both the build arena and individual
// parser arenas. Copy acyclic trees, including all borrowed source slices.
pub fn own(a: std.mem.Allocator, x: anytype) std.mem.Allocator.Error!@TypeOf(x) {
    const T = @TypeOf(x);
    var out = x;
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size == .one) {
                const item = try a.create(p.child);
                item.* = try own(a, x.*);
                return item;
            }
            if (p.child == u8 or p.child == u32) return a.dupe(p.child, x);
            const items = try a.alloc(p.child, x.len);
            for (items, x) |*item, v| item.* = try own(a, v);
            return items;
        },
        .optional => if (x) |v| return try own(a, v),
        .@"struct" => inline for (comptime std.meta.fieldNames(T)) |f| {
            @field(out, f) = try own(a, @field(x, f));
        },
        .@"union" => switch (x) {
            inline else => |v, tag| return @unionInit(T, @tagName(tag), try own(a, v)),
        },
        else => {},
    }
    return out;
}

// Only io has no source module. Keep this list in sync with library.fl.
pub const embedded_modules = .{ "actor", "args", "array", "bit_array", "bool", "bytes", "bytes_tree", "channel", "decimal", "dict", "dynamic", "dynamic/decode", "float", "fs", "function", "inspect", "int", "list", "option", "order", "pair", "path", "process", "result", "select", "set", "string", "string_tree", "structure", "supervisor", "task", "unicode", "uri", "writer" };

pub fn actorPrimitive(path: Str, name: Str) bool {
    return std.mem.eql(u8, path, "<flint/actor>") and (nativePrimitive(name) or std.mem.eql(u8, name, "actor_launch") or std.mem.eql(u8, name, "actor_offer") or
        std.mem.eql(u8, name, "actor_send") or std.mem.eql(u8, name, "actor_send_within") or
        std.mem.eql(u8, name, "actor_serve") or std.mem.eql(u8, name, "actor_request") or
        std.mem.eql(u8, name, "actor_post") or std.mem.eql(u8, name, "actor_take") or std.mem.eql(u8, name, "actor_name"));
}

// src/supervisor.c: private sup_* declarations have no Flint body.
pub fn supervisorPrimitive(path: Str, name: Str) bool {
    return std.mem.eql(u8, path, "<flint/supervisor>") and std.mem.startsWith(u8, name, "sup_");
}

// src/native_owner.c: the native-owner launcher and owner-thread loop.
pub fn nativePrimitive(name: Str) bool {
    return std.mem.startsWith(u8, name, "native_");
}

// Only compiler-provided files can declare these word-ABI entry points.
// A project's src/bytes.fl must never acquire the runtime's privileges.
pub const runtime_modules = .{ "bit_array", "bytes", "fs", "process" };
pub const bit_prefix = "bits$.";
pub const equality = "0:flint/structure.equal";
pub fn runtimeModule(path: Str) ?Str {
    inline for (runtime_modules ++ .{ "args", "float", "inspect", "int", "string", "structure", "writer" }) |name| {
        if (std.mem.eql(u8, path, "<flint/" ++ name ++ ">")) return name;
    }
    return null;
}

// Native handles have placeholder declarations, not inspectable Flint fields.
pub fn nativeHandle(path: Str, name: Str) bool {
    const eq = std.mem.eql;
    return (eq(u8, path, "<flint/bit_array>") and eq(u8, name, "BitArray")) or
        (eq(u8, path, "<flint/bytes>") and eq(u8, name, "Bytes")) or eq(u8, path, "<flint/writer>") or
        (eq(u8, path, "<flint/actor>") and (eq(u8, name, "Mailbox") or std.mem.startsWith(u8, name, "Mailbox$") or
            eq(u8, name, "NativeOwner") or std.mem.startsWith(u8, name, "NativeOwner$"))) or
        (eq(u8, path, "<flint/task>") and (eq(u8, name, "Scope") or eq(u8, name, "Handle") or std.mem.startsWith(u8, name, "Handle$")));
}

pub const Loc = struct { path: Str, line: u32, column: u32 };
pub const SecondaryLabel = struct { loc: Loc, message: Str };
pub const Warning = struct { loc: Loc, width: usize, message: Str, deprecated: bool = false };
pub const Issue = struct {
    message: Str = "",
    code: Str = "",
    reason: Str = "",
    hint: Str = "",
    location: ?Loc = null,
    original: ?Loc = null,
    original_message: Str = "",
    labels: []const SecondaryLabel = &.{},
};
pub const Diagnostic = struct {
    allocator: std.mem.Allocator,
    warnings: std.ArrayList(Warning) = .empty,
    issues: std.ArrayList(Issue) = .empty,
    max_errors: usize = 10,
    message: Str = "",
    code: Str = "",
    reason: Str = "",
    hint: Str = "",
    location: ?Loc = null,
    original: ?Loc = null,
    original_message: Str = "",
    labels: []const SecondaryLabel = &.{},
    pub fn fail(d: *Diagnostic, loc: Loc, comptime fmt: Str, args: anytype) error{ InvalidProgram, OutOfMemory } {
        return d.failWith(loc, "", "", fmt, args);
    }
    pub fn failWith(d: *Diagnostic, loc: Loc, code: Str, hint: Str, comptime fmt: Str, args: anytype) error{ InvalidProgram, OutOfMemory } {
        const prefix = std.fmt.allocPrint(d.allocator, "{s}:{d}:{d}: ", .{ loc.path, loc.line, loc.column }) catch return error.OutOfMemory;
        const body = std.fmt.allocPrint(d.allocator, fmt, args) catch return error.OutOfMemory;
        d.message = std.fmt.allocPrint(d.allocator, "{s}{s}", .{ prefix, body }) catch return error.OutOfMemory;
        d.reason = d.message[prefix.len..];
        d.code = code;
        d.hint = if (hint.len != 0) (d.allocator.dupe(u8, hint) catch return error.OutOfMemory) else "";
        d.location = loc;
        d.location.?.path = d.message[0..loc.path.len];
        return error.InvalidProgram;
    }
    pub fn setLabels(d: *Diagnostic, items: []const SecondaryLabel) error{OutOfMemory}!void {
        if (items.len == 0) {
            d.labels = &.{};
            return;
        }
        const out = try d.allocator.alloc(SecondaryLabel, items.len);
        for (items, out) |item, *dst| {
            dst.* = .{
                .loc = .{
                    .path = if (item.loc.path.len != 0) try d.allocator.dupe(u8, item.loc.path) else "",
                    .line = item.loc.line,
                    .column = item.loc.column,
                },
                .message = try d.allocator.dupe(u8, item.message),
            };
        }
        d.labels = out;
    }
    pub fn currentIssue(d: *const Diagnostic) Issue {
        return .{
            .message = d.message,
            .code = d.code,
            .reason = d.reason,
            .hint = d.hint,
            .location = d.location,
            .original = d.original,
            .original_message = d.original_message,
            .labels = d.labels,
        };
    }
    pub fn resetCurrent(d: *Diagnostic) void {
        d.message = "";
        d.code = "";
        d.reason = "";
        d.hint = "";
        d.location = null;
        d.original = null;
        d.original_message = "";
        d.labels = &.{};
    }
    pub fn cloneIssue(a: std.mem.Allocator, item: Issue) error{OutOfMemory}!Issue {
        const message = if (item.message.len != 0) try a.dupe(u8, item.message) else "";
        const code = if (item.code.len != 0) try a.dupe(u8, item.code) else "";
        const reason = if (item.reason.len != 0) try a.dupe(u8, item.reason) else "";
        const hint = if (item.hint.len != 0) try a.dupe(u8, item.hint) else "";
        var location = item.location;
        if (location) |*loc| {
            loc.path = if (loc.path.len != 0) try a.dupe(u8, loc.path) else "";
        }
        var original = item.original;
        if (original) |*loc| {
            loc.path = if (loc.path.len != 0) try a.dupe(u8, loc.path) else "";
        }
        const original_message = if (item.original_message.len != 0) try a.dupe(u8, item.original_message) else "";
        var labels: []const SecondaryLabel = &.{};
        if (item.labels.len != 0) {
            const out = try a.alloc(SecondaryLabel, item.labels.len);
            for (item.labels, out) |lbl, *dst| {
                dst.* = .{
                    .loc = .{
                        .path = if (lbl.loc.path.len != 0) try a.dupe(u8, lbl.loc.path) else "",
                        .line = lbl.loc.line,
                        .column = lbl.loc.column,
                    },
                    .message = try a.dupe(u8, lbl.message),
                };
            }
            labels = out;
        }
        return .{
            .message = message,
            .code = code,
            .reason = reason,
            .hint = hint,
            .location = location,
            .original = original,
            .original_message = original_message,
            .labels = labels,
        };
    }
    pub fn recordIssue(d: *Diagnostic, item: Issue) error{OutOfMemory}!void {
        if (item.message.len == 0) return;
        for (d.issues.items) |existing| {
            if (std.mem.eql(u8, existing.message, item.message)) return;
        }
        const internal_limit: usize = if (d.max_errors == 0) std.math.maxInt(usize) else @max(d.max_errors * 8, 64);
        if (d.issues.items.len >= internal_limit) return;
        try d.issues.append(d.allocator, item);
    }
    pub fn recordCurrent(d: *Diagnostic) error{OutOfMemory}!void {
        if (d.message.len == 0) {
            d.resetCurrent();
            return;
        }
        const item = d.currentIssue();
        d.resetCurrent();
        try d.recordIssue(item);
    }
    pub fn hasIssues(d: *const Diagnostic) bool {
        return d.issues.items.len != 0;
    }
    fn issueLess(_: void, a: Issue, b: Issue) bool {
        const ap = if (a.location) |loc| loc.path else "";
        const bp = if (b.location) |loc| loc.path else "";
        const ord = std.mem.order(u8, ap, bp);
        if (ord != .eq) return ord == .lt;
        const al = if (a.location) |loc| loc.line else 0;
        const bl = if (b.location) |loc| loc.line else 0;
        if (al != bl) return al < bl;
        const ac = if (a.location) |loc| loc.column else 0;
        const bc = if (b.location) |loc| loc.column else 0;
        return ac < bc;
    }
    pub fn finishIssues(d: *Diagnostic) error{InvalidProgram} {
        if (d.message.len != 0) d.recordCurrent() catch {};
        if (d.issues.items.len > 1) {
            std.sort.insertion(Issue, d.issues.items, {}, issueLess);
        }
        if (d.max_errors > 0 and d.issues.items.len > d.max_errors) {
            d.issues.shrinkRetainingCapacity(d.max_errors);
        }
        if (d.issues.items.len != 0) {
            const first = d.issues.items[0];
            d.message = first.message;
            d.code = first.code;
            d.reason = first.reason;
            d.hint = first.hint;
            d.location = first.location;
            d.original = first.original;
            d.original_message = first.original_message;
            d.labels = first.labels;
        }
        return error.InvalidProgram;
    }
};
pub const Module = struct { name: Str, path: Str, docs: Str = "", imports: []const Import, types: []const TypeDecl, functions: []const FnDecl, named_args: bool = false, needs_bits: bool = false, needs_echo: bool = false, prints_int: bool = false, needs_equal: bool = false, todos: []const Loc = &.{} };
pub const Import = struct {
    loc: Loc,
    name: Str,
    alias: ?Str = null,
    members: []const Member = &.{},

    pub const Member = struct { loc: Loc, name: Str, alias: Str, is_type: bool };

    pub fn qualifier(imp: Import) ?Str {
        const n = imp.alias orelse std.fs.path.basename(imp.name);
        return if (n[0] == '_') null else n;
    }
};
// DESIGN §15: fn(a, b) -> c stores [a, b, c] under the name "fn".
pub const TypeRef = struct {
    loc: Loc,
    name: Str,
    label: Str = "",
    args: []const TypeRef = &.{},
    native_only: bool = false,
    no_suspend: bool = false,
};
pub const TypeDecl = struct {
    loc: Loc,
    name: Str,
    public: bool,
    internal: bool = false,
    docs: Str = "",
    is_opaque: bool = false,
    // DESIGN §15: outside its module every value is a loan from a provider.
    scoped: bool = false,
    deprecated: ?Str = null,
    // DESIGN §15: binding position determines which argument replaces each
    // variable, even when no constructor field mentions it.
    params: []const Str = &.{},
    variants: []const Variant,
    alias: ?TypeRef = null,

    pub fn constructorsPublic(t: TypeDecl) bool {
        return t.public and !t.is_opaque;
    }
};
pub const Variant = struct { loc: Loc, name: Str, fields: []const TypeRef, deprecated: ?Str = null, docs: Str = "" };
pub const Param = struct { loc: Loc, name: Str, label: Str = "", ty: ?TypeRef, borrowed: bool = false, noescape: bool = false };
pub const FnDecl = struct {
    loc: Loc,
    name: Str,
    public: bool,
    internal: bool = false,
    docs: Str = "",
    deprecated: ?Str = null,
    params: []const Param,
    result: ?TypeRef,
    body: *const Expr,
    constant: bool = false,
    native_only: bool = false,
    no_suspend: bool = false,
    export_name: ?Str = null,
};
pub const Binary = enum { add, sub, mul, div, rem, eq, ne, lt, le, gt, ge };
// Dotted operators become runtime calls before reaching word IR.
pub const Operator = enum {
    add,
    sub,
    mul,
    div,
    rem,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    fadd,
    fsub,
    fmul,
    fdiv,
    flt,
    fle,
    fgt,
    fge,

    pub fn floatSymbol(op: Operator) ?Str {
        return switch (op) {
            inline .fadd, .fsub, .fmul, .fdiv, .flt, .fle, .fgt, .fge => |f| "fl_float_" ++ @tagName(f)[1..],
            else => null,
        };
    }

    pub fn symbol(op: Operator) Str {
        return switch (op) {
            .add => "+",
            .sub => "-",
            .mul => "*",
            .div => "/",
            .rem => "%",
            .eq => "==",
            .ne => "!=",
            .lt => "<",
            .le => "<=",
            .gt => ">",
            .ge => ">=",
            .fadd => "+.",
            .fsub => "-.",
            .fmul => "*.",
            .fdiv => "/.",
            .flt => "<.",
            .fle => "<=.",
            .fgt => ">.",
            .fge => ">=.",
        };
    }
};
// Qualified names use dots; constructors without fields are names. Blocks
// evaluate left to right. A null binding discards an intermediate result.
pub const Expr = struct {
    loc: Loc,
    data: union(enum) {
        int: i64,
        float: i64,
        string: Str,
        name: Str,
        call: struct {
            name: Str,
            args: []const *const Expr,
            // Empty for positional calls; otherwise one label per argument.
            labels: []const Str = &.{},
            // For x |> f(args), inference decides whether f(args) returns the callee.
            piped: bool = false,
            // After specialization, project from this concrete constructor.
            projection: ?struct { index: u32, check_tag: bool } = null,
            // Intrinsics whose result cannot be inferred from their operands.
            intrinsic_result: ?TypeRef = null,
        },
        neg: *const Expr,
        binary: struct {
            op: Operator,
            lhs: *const Expr,
            rhs: *const Expr,
            // Preserve the concrete type even if both sides only construct Ok.
            schema: ?struct { ty: TypeRef, layout: Str } = null,
        },
        block: []const Statement,
        unsafe_block: *const Expr,
        lambda: struct { params: []const Param, body: *const Expr, result: ?TypeRef = null },
        match: struct { value: *const Expr, arms: []const Arm },
    },

    // Evaluate the pipe input before producing the function that consumes it.
    pub fn applyPipe(a: std.mem.Allocator, input: *const Expr, callee: *const Expr) !*const Expr {
        const loc = callee.loc;
        // An immediately applied anonymous function needs no closure. Bind
        // the input before inferring field selections in its body.
        if (callee.data == .lambda) {
            const f = callee.data.lambda;
            if (f.params.len == 1 and f.result == null) {
                const p = f.params[0];
                if (!p.borrowed and !p.noescape and p.ty == null) {
                    const block = try a.create(Expr);
                    block.* = .{ .loc = loc, .data = .{ .block = try a.dupe(Statement, &.{
                        .{ .loc = p.loc, .binding = p.name, .value = input },
                        .{ .loc = loc, .binding = null, .value = f.body },
                    }) } };
                    return block;
                }
            }
        }
        const nodes = try a.alloc(Expr, 3);
        nodes[0] = .{ .loc = loc, .data = .{ .name = "0input" } };
        nodes[1] = .{ .loc = loc, .data = .{ .call = .{ .name = "0callee", .args = try a.dupe(*const Expr, &.{&nodes[0]}) } } };
        nodes[2] = .{ .loc = loc, .data = .{ .block = try a.dupe(Statement, &.{
            .{ .loc = loc, .binding = "0input", .value = input },
            .{ .loc = loc, .binding = "0callee", .value = callee },
            .{ .loc = loc, .binding = null, .value = &nodes[1] },
        }) } };
        return &nodes[2];
    }
};
pub const Statement = struct { loc: Loc, binding: ?Str, ty: ?TypeRef = null, value: *const Expr };
pub const Arm = struct { pattern: Pattern, body: *const Expr };
pub const Pattern = struct { loc: Loc, data: union(enum) {
    int: i64,
    float: i64,
    string: Str,
    name: Str,
    constructor: struct { name: Str, args: []const Pattern, labels: []const Str = &.{}, rest: bool = false, bit_size: ?*const Expr = null },
} };

// Each Ty indexes Program.types. The first five indices are fixed. All
// subsequent entries describe boxes, including Result (Ok=0, Error=1).
pub const Ty = u32;
pub const int: Ty = 0;
pub const boolean: Ty = 1;
pub const nil: Ty = 2;
pub const string: Ty = 3;
pub const float: Ty = 4;
pub const primitives = [_]Str{ "Int", "Bool", "Nil", "String", "Float" };
pub fn primitive(name: Str) ?Ty {
    for (primitives, 0..) |n, i| if (std.mem.eql(u8, name, n)) return @intCast(i);
    return null;
}
pub fn managed(t: Ty) bool {
    return t == string or t > float;
}
pub const Type = struct { name: Str, variants: []const []const Ty = &.{} };
pub const Program = struct { types: []const Type, functions: []const Function, stage: enum { core, owned } = .core };
pub const Value = u32;
pub const Function = struct {
    symbol: Str,
    public: bool = false,
    result: Ty,
    values: []const Ty,
    blocks: []const Block,
    // borrow.zig: parameters whose reference stays with the caller, and the
    // index of the version of this function that has some.
    borrowed: []const bool = &.{},
    reader: ?u32 = null,
    // unbox.zig: the index of the version that returns a tag and a field, and
    // whether this is one.
    pair: ?u32 = null,
    paired: bool = false,

    pub fn lent(f: Function, v: Value) bool {
        for (f.borrowed, 0..) |x, i| if (x and f.blocks[0].params[i] == v) return true;
        return false;
    }
};
// Block 0 parameters are the function arguments. IDs are unique within a
// function. Dominating definitions are visible in successors. No CFG loops
// yet: recursion uses calls. Edge arguments move simultaneously.
pub const Block = struct { params: []const Value = &.{}, insts: []const Inst, loc: Loc, term: Term };
pub const Edge = struct { block: u32, args: []const Value = &.{} };
pub const Term = union(enum) { ret: Value, jump: Edge, branch: struct { cond: Value, yes: Edge, no: Edge }, unreachable_case };
pub const Builtin = enum { read_line, print, println, print_error, println_error, concat, str_eq };
pub const Target = union(enum) { function: u32, builtin: Builtin, foreign: Str };
// Calls (except the read-only runtime operations in ir.zig), make, return
// and edges consume counted arguments in Owned IR. Immortal constants can
// be reused like scalars, even across blocks. A borrowed field lives
// only inside its block and cannot outlive its box. copy retains, drop releases.
pub const Inst = struct { loc: Loc, out: ?Value, op: union(enum) {
    constant: i64,
    literal: Str,
    neg: Value,
    binary: struct { op: Binary, lhs: Value, rhs: Value },
    call: struct { target: Target, args: []const Value },
    make: struct { tag: u32, args: []const Value },
    tag: Value,
    field: struct { base: Value, tag: u32, index: u32, borrowed: bool = false },
    copy: Value,
    drop: Value,
} };

// Two strings use the register ABI. Longer chains pass an array of owners.
pub fn concatMany(inst: Inst) bool {
    return inst.op == .call and inst.op.call.target == .builtin and inst.op.call.target.builtin == .concat and inst.op.call.args.len > 2;
}
