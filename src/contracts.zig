//! Check source contracts before specialization erases callback parameters.
//! DESIGN §§15, 19; ROADMAP 0.3 (serial SQLite). The type checker still owns
//! arity, visibility, unification and the validity of ordinary expressions.
const std = @import("std");
const m = @import("model.zig");
const Str = m.Str;
const Error = error{ InvalidProgram, OutOfMemory, PrivateDependency };

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn constructor(name: Str) bool {
    const start = if (std.mem.findScalarLast(u8, name, '.')) |dot| dot + 1 else 0;
    return std.ascii.isUpper(name[start]);
}

fn qualified(owner: *const m.Module, name: Str) struct { Str, Str } {
    if (std.mem.findScalar(u8, name, '.')) |dot| {
        if (std.mem.startsWith(u8, name, "0:")) return .{ name[2..dot], name[dot + 1 ..] };
        for (owner.imports) |imp| if (eq(imp.qualifier() orelse continue, name[0..dot]))
            return .{ imp.name, name[dot + 1 ..] };
    }
    return .{ owner.name, name };
}

// DESIGN §19: solve placement and suspension as independent OR equations.
// Only invocation contributes an edge. Merely naming a function (including
// inside a lambda) carries its signal until a call or a bound consumes it.
const Signal = struct {
    users: std.ArrayList(*Signal) = .empty,
    reached: bool = false,
    restriction: ?Restriction = null,

    const Restriction = struct {
        loc: m.Loc,
        name: Str,
        conflict: Conflict,
        owner: *const Function,
        expr: ?*const m.Expr = null,
        include_captures: bool = false,
    };

    fn create(a: std.mem.Allocator) !*Signal {
        const s = try a.create(Signal);
        s.* = .{};
        return s;
    }

    fn join(a: std.mem.Allocator, left: ?*Signal, right: ?*Signal) !?*Signal {
        if (left == null) return right;
        if (right == null or left == right) return left;
        // Values can be aliased. Never add a dependency to a shared operand.
        const result = try create(a);
        try left.?.users.append(a, result);
        try right.?.users.append(a, result);
        return result;
    }

    fn infer(s: *Signal, a: std.mem.Allocator, pending: *std.ArrayList(*Signal), known: bool, source: ?*Signal) !void {
        if (known) {
            s.reached = true;
            try pending.append(a, s);
        } else if (source) |dependency| try dependency.users.append(a, s);
    }

    fn restrict(s: *Signal, loc: m.Loc, name: Str, conflict: Conflict, owner: *const Function, expr: ?*const m.Expr, include_captures: bool) void {
        if (s.restriction == null) s.restriction = .{
            .loc = loc,
            .name = name,
            .conflict = conflict,
            .owner = owner,
            .expr = expr,
            .include_captures = include_captures,
        };
    }
};

const Effects = struct {
    native: bool = false,
    suspends: bool = false,
    placement: ?*Signal = null,
    suspension: ?*Signal = null,

    fn include(self: *Effects, a: std.mem.Allocator, other: Effects) Error!void {
        self.native = self.native or other.native;
        self.suspends = self.suspends or other.suspends;
        if (!self.native) self.placement = try Signal.join(a, self.placement, other.placement);
        if (!self.suspends) self.suspension = try Signal.join(a, self.suspension, other.suspension);
    }

    fn conflict(self: Effects, bound: Effects) ?Conflict {
        if (self.native and !bound.native) return .placement;
        if (self.suspends and !bound.suspends) return .suspension;
        return null;
    }

    fn fits(self: Effects, a: std.mem.Allocator, d: *m.Diagnostic, globals: *const Globals, loc: m.Loc, name: Str, bound: Effects, owner: *const Function, expr: ?*const m.Expr) Error!void {
        if (self.conflict(bound)) |bad| {
            try attachCausalChain(a, d, globals, bad, owner, expr, false);
            return bad.report(d, loc, name);
        }
        if (!bound.native) if (self.placement) |s| s.restrict(loc, name, .placement, owner, expr, false);
        if (!bound.suspends) if (self.suspension) |s| s.restrict(loc, name, .suspension, owner, expr, false);
    }
};

const Function = struct {
    module: *const m.Module,
    decl: *const m.FnDecl,
    signature: m.TypeRef,
    effects: Effects,
    reused: bool,

    fn task(f: Function) bool {
        return eq(f.module.name, "flint/task") and eq(f.module.path, "<flint/task>");
    }

    fn actor(f: Function) bool {
        return eq(f.module.name, "flint/actor") and eq(f.module.path, "<flint/actor>");
    }

    fn supervisor(f: Function) bool {
        return eq(f.module.name, "flint/supervisor") and eq(f.module.path, "<flint/supervisor>");
    }

    fn storesCallback(f: Function) bool {
        // The engine actor calls start callbacks again on every restart.
        if (f.supervisor()) return eq(f.decl.name, "worker") or eq(f.decl.name, "named_worker") or eq(f.decl.name, "start_factory");
        if (f.actor()) return eq(f.decl.name, "receiver") or eq(f.decl.name, "receiver_on_stop") or
            eq(f.decl.name, "server") or eq(f.decl.name, "server_on_stop");
        return eq(f.module.name, "flint/select") and (eq(f.decl.name, "map") or eq(f.decl.name, "select_map"));
    }

    // setup runs on the owner's own OS thread, never on a pool worker.
    fn nativeLauncher(f: Function) bool {
        return (f.actor() and (eq(f.decl.name, "start_native") or eq(f.decl.name, "start_native_with_wake"))) or
            (f.supervisor() and eq(f.decl.name, "start_child_native"));
    }

    fn launches(f: Function) bool {
        if (f.nativeLauncher()) return true;
        if (!f.task()) return false;
        for ([_]Str{ "map", "map_limit", "try_map", "try_map_limit", "start", "race", "race_ok", "with_timeout", "blocking" }) |name|
            if (eq(f.decl.name, name)) return true;
        return false;
    }

    // DESIGN §19: check all four rows so that even passing a callback to a
    // fixed worker-safe slot inside a forwarding helper is checked.
    fn forwards(f: Function) bool {
        if (!eq(f.module.name, "flint/result") and !eq(f.module.name, "flint/list")) return false;
        for (f.decl.params) |p| if (p.noescape) return true;
        return false;
    }
};

const Globals = struct {
    functions: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(*const Function)) = .empty,
    uses_permits: bool = false,
};

pub fn check(allocator: std.mem.Allocator, d: *m.Diagnostic, modules: []const m.Module, library: ?[]const m.Module) !void {
    return checkChanged(allocator, d, modules, library, null);
}

// Only private functions infer effects. Every legal edge across a module
// boundary reads a declared contract, so a dependency-closed set of previously
// checked modules needs its signatures but not its bodies or signal graph.
pub fn checkChanged(allocator: std.mem.Allocator, d: *m.Diagnostic, modules: []const m.Module, library: ?[]const m.Module, reuse: ?[]const bool) Error!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var functions: std.ArrayList(Function) = .empty;
    var globals: Globals = .{};
    for (modules, 0..) |*module, i| for (module.functions) |*source| {
        var f = source;
        // Each export has exactly one concrete instance. Its result tells us
        // whether host.c holds a permit and whether a reader copies a scalar
        // out of a loan. Never mutate a declaration owned by a snapshot.
        if (library) |resolved| if (source.export_name != null) {
            if (source.result == null) {
                const decl = try a.create(m.FnDecl);
                decl.* = source.*;
                decl.result = for (resolved[i].functions) |inst| {
                    if (eq(inst.name, source.name)) break inst.result.?;
                } else unreachable;
                f = decl;
            }
            const name = f.result.?.name;
            if (!eq(name, "Int") and !eq(name, "Float") and !eq(name, "Bool") and !eq(name, "Nil")) globals.uses_permits = true;
        };
        const private = !f.public and f.export_name == null;
        try functions.append(a, .{ .module = module, .decl = f, .reused = if (reuse) |mask| mask[i] else false, .signature = try signature(a, f.loc, f.params, f.result, null), .effects = .{
            .native = f.native_only,
            .suspends = f.public and !f.no_suspend and f.export_name == null,
            .placement = if (private and !f.native_only) try Signal.create(a) else null,
            .suspension = if (private and !f.no_suspend) try Signal.create(a) else null,
        } });
    };
    for (functions.items) |*f| {
        if (f.task()) globals.uses_permits = true;
        const module = try globals.functions.getOrPut(a, f.module.name);
        if (!module.found_existing) module.value_ptr.* = .empty;
        try module.value_ptr.put(a, f.decl.name, f);
    }
    var pending: std.ArrayList(*Signal) = .empty;
    const rows = [_]Effects{ .{}, .{ .native = true }, .{ .suspends = true }, .{ .native = true, .suspends = true } };
    for (functions.items) |*f| for (if (f.forwards()) &rows else rows[0..1]) |row| {
        if (f.reused) continue;
        if (f.task() and f.decl.body.data == .block and f.decl.body.data.block.len == 0) continue;
        var frame: Frame = .{ .a = a, .d = d, .globals = &globals, .modules = modules, .module = f.module, .owner = f };
        defer frame.locals.deinit(a);
        const decl = f.decl;
        for (decl.params) |p| {
            var value = try frame.declaredValue(p.ty);
            if (frame.lent(f, p)) value.loan = .{ .name = p.name, .decl = p.loc, .noescape = p.noescape };
            if (f.forwards() and p.noescape) value.effects = row;
            try frame.bind(p.name, value);
        }
        frame.body(decl.body, decl.result) catch |err| {
            // An illegal reference to a private helper can still affect
            // which diagnostic precedes the visibility error in specialize.
            if (err == error.PrivateDependency) return checkChanged(allocator, d, modules, library, null);
            return err;
        };
        var bound = if (f.forwards()) row else f.effects;
        if (bound.placement) |s| {
            try s.infer(a, &pending, frame.effects.native, frame.effects.placement);
            bound.native = true;
        }
        if (bound.suspension) |s| {
            try s.infer(a, &pending, frame.effects.suspends, frame.effects.suspension);
            bound.suspends = true;
        }
        try frame.effects.fits(a, d, &globals, decl.loc, decl.name, bound, f, null);
    };
    // Mark before enqueueing: each reachable node and edge is visited once,
    // and cycles acquire only the effects reachable from their bodies.
    while (pending.pop()) |s| {
        if (s.restriction) |r| {
            try attachCausalChain(a, d, &globals, r.conflict, r.owner, r.expr, r.include_captures);
            return r.conflict.report(d, r.loc, r.name);
        }
        for (s.users.items) |user| {
            if (user.reached) continue;
            user.reached = true;
            try pending.append(a, user);
        }
    }
}

const Loan = struct {
    name: Str,
    decl: m.Loc,
    capture: ?m.Loc = null,
    noescape: bool = false,
};

fn finalExprLoc(e: *const m.Expr) m.Loc {
    var cur = e;
    while (cur.data == .block and cur.data.block.len > 0) {
        cur = cur.data.block[cur.data.block.len - 1].value;
    }
    return cur.loc;
}

// Every checked call returns an independent value. Thus at a return or
// retaining argument *any* loan is an error; keep one witness for diagnostics.
// A closure's effects describe invoking it, not evaluating its definition.
const Value = struct {
    loan: ?Loan = null,
    local: bool = false,
    shareable: bool = false,
    // Capturing a callback can restrict transfer even if it is never called.
    capture: ?*Signal = null,
    effects: Effects = .{},
    function: ?*const Function = null,
    signature: ?m.TypeRef = null,
    accepts_loan: bool = false,
    fields: []const Value = &.{},
    field_types: []const m.TypeRef = &.{},
    // Local patterns recover exact fields. Before dropping those fields at
    // a join or call boundary, check one witness of an unsafe erasure.
    field_conflict: ?Conflict = null,

    fn erase(v: Value, d: *m.Diagnostic, loc: m.Loc, modules: []const m.Module) Error!void {
        if (v.field_conflict orelse nested(modules, v.signature, null)) |bad| return bad.report(d, loc, "nested callback");
    }

    fn independent(v: Value, d: *m.Diagnostic, loc: m.Loc, destination: Str, return_expr: ?*const m.Expr) Error!void {
        if (v.loan) |loan| {
            var buf: [3]m.SecondaryLabel = undefined;
            var count: usize = 0;
            if (loan.decl.line > 0 and loan.decl.path.len > 0) {
                const msg = if (loan.noescape)
                    try std.fmt.allocPrint(d.allocator, "'{s}' is declared @noescape here", .{loan.name})
                else
                    try std.fmt.allocPrint(d.allocator, "'{s}' is borrowed here", .{loan.name});
                buf[count] = .{ .loc = loan.decl, .message = msg };
                count += 1;
            }
            if (loan.capture) |cap| if (cap.line > 0 and cap.path.len > 0) {
                const msg = try std.fmt.allocPrint(d.allocator, "'{s}' is captured by this closure", .{loan.name});
                buf[count] = .{ .loc = cap, .message = msg };
                count += 1;
            };
            if (return_expr) |ret_e| {
                const ret_loc = finalExprLoc(ret_e);
                if (ret_loc.line != loc.line or ret_loc.column != loc.column) {
                    const msg = try std.fmt.allocPrint(d.allocator, "'{s}' escapes through this return value", .{loan.name});
                    buf[count] = .{ .loc = ret_loc, .message = msg };
                    count += 1;
                }
            }
            if (count > 0) try d.setLabels(buf[0..count]);
            return d.fail(loc, "borrowed or @noescape value '{s}' escapes through {s} (possibly captured by a closure)", .{ loan.name, destination });
        }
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

// model.TypeRef stores inputs followed by the result. Keep that shape for
// named functions and lambdas too; their outer effects live on Value because
// they can still depend on private functions. Missing annotations carry no
// stronger promise than a worker-safe, possibly suspending callback.
fn signature(a: std.mem.Allocator, loc: m.Loc, params: []const m.Param, result: ?m.TypeRef, expected: ?m.TypeRef) !m.TypeRef {
    const args = try a.alloc(m.TypeRef, params.len + 1);
    const unknown: m.TypeRef = .{ .loc = loc, .name = "" };
    for (params, 0..) |p, i| args[i] = p.ty orelse input(expected, i) orelse unknown;
    args[params.len] = result orelse unknown;
    return .{ .loc = loc, .name = "fn", .args = args };
}

// DESIGN §15: return the module that defines a @scoped type, following
// aliases. The expected type of a use continuation comes from the
// provider's declaration, so resolve a name in the file that spells it.
fn scopedOwner(modules: []const m.Module, t: m.TypeRef) ?Str {
    var ref = t;
    // Aliases cannot recur; the bound only keeps a malformed program finite.
    for (0..64) |_| {
        if (ref.name.len == 0 or eq(ref.name, "fn")) return null;
        const module: Str, const member: Str = if (std.mem.startsWith(u8, ref.name, "0:")) names: {
            const dot = std.mem.findScalar(u8, ref.name, '.') orelse return null;
            break :names .{ ref.name[2..dot], ref.name[dot + 1 ..] };
        } else names: {
            const owner = for (modules) |*mod| {
                if (eq(mod.path, ref.loc.path)) break mod;
            } else return null;
            if (std.mem.findScalar(u8, ref.name, '.') == null) for (owner.imports) |imp| for (imp.members) |item|
                if (item.is_type and eq(item.alias, ref.name)) break :names .{ imp.name, item.name };
            break :names qualified(owner, ref.name);
        };
        const decl = find: for (modules) |*mod| {
            if (!eq(mod.name, module)) continue;
            for (mod.types) |*decl| if (eq(decl.name, member)) break :find decl;
            return null;
        } else return null;
        if (decl.scoped) return module;
        ref = decl.alias orelse return null;
    }
    return null;
}

// DESIGN §18: a channel end or reply cell is shareable whatever it
// carries. specialize.transferable checks each payload where it enters.
fn endpoint(modules: []const m.Module, t: m.TypeRef) bool {
    const owner = for (modules) |*mod| {
        if (eq(mod.path, t.loc.path)) break mod;
    } else return false;
    const module, const member = qualified(owner, t.name);
    if (eq(module, "flint/select")) return eq(member, "CancelToken");
    if (!eq(module, "flint/channel")) return false;
    for ([_]Str{ "Sender", "Receiver", "Reply", "Awaiter" }) |name| if (eq(member, name)) return true;
    return false;
}

fn isHandle(modules: []const m.Module, t: m.TypeRef) bool {
    return scopedOwner(modules, t) != null;
}

// Data can hold a handle at any depth. A callback that receives one is a
// different contract, checked by its first input. The defining module is
// the trusted provider of its own handles, so skip those.
fn holdsHandle(modules: []const m.Module, t: m.TypeRef, provider: ?Str) bool {
    if (eq(t.name, "fn")) return false;
    if (scopedOwner(modules, t)) |owner| if (provider == null or !eq(owner, provider.?)) return true;
    for (t.args) |arg| if (holdsHandle(modules, arg, provider)) return true;
    return false;
}

// A value of type fn(Handle) -> r has been checked to borrow its handle:
// at its definition, its parameter carries a loan (DESIGN §15).
fn borrows(modules: []const m.Module, ty: ?m.TypeRef) bool {
    return if (input(ty, 0)) |arg| isHandle(modules, arg) else false;
}

const Conflict = enum {
    placement,
    suspension,
    borrow,

    fn report(self: Conflict, d: *m.Diagnostic, loc: m.Loc, name: Str) Error {
        return switch (self) {
            .placement => d.fail(loc, "'{s}' requires @native_only placement in a worker-safe context", .{name}),
            .suspension => d.fail(loc, "'{s}' may suspend in a @no_suspend context", .{name}),
            .borrow => d.fail(loc, "'{s}' must @borrow its scoped handle", .{name}),
        };
    }
};

// DESIGN §19 and https://doc.rust-lang.org/reference/subtyping.html#variance:
// callers can supply every input the slot permits, and rely on every result
// it promises. Reverse the comparison at EACH input, never at a result.
// Erasing fn(Handle) -> r to fn(a) -> r would let a caller supply a
// callback that keeps the handle after its provider closes it.
fn nested(modules: []const m.Module, actual: ?m.TypeRef, expected: ?m.TypeRef) ?Conflict {
    const left = if (actual) |t| t.args else &.{};
    const right = if (expected) |t| t.args else &.{};
    if (left.len != 0 and right.len != 0 and left.len != right.len) return null; // Arity belongs to specialization.
    const n = @max(left.len, right.len);
    for (0..n) |i| {
        const x = typed(if (i < left.len) left[i] else null);
        const y = typed(if (i < right.len) right[i] else null);
        if (x.signature == null and y.signature == null) continue;
        const from, const to = if (i + 1 == n) .{ x, y } else .{ y, x };
        if (from.effects.conflict(to.effects)) |bad| return bad;
        if (borrows(modules, to.signature) and !borrows(modules, from.signature)) return .borrow;
        if (nested(modules, from.signature, to.signature)) |bad| return bad;
    }
    return null;
}

// A case can select either function: intersect accepted inputs and union
// possible results. Keep the same variance rule at every nested function.
fn merge(a: std.mem.Allocator, modules: []const m.Module, x: ?m.TypeRef, y: ?m.TypeRef, union_effects: bool) Error!?m.TypeRef {
    var t = x orelse y orelse return null;
    const left = if (x) |s| s.args else &.{};
    const right = if (y) |s| s.args else &.{};
    if (left.len != 0 and right.len != 0 and left.len != right.len) return null;
    const l = typed(x).effects;
    const r = typed(y).effects;
    t.native_only = if (union_effects) l.native or r.native else l.native and r.native;
    t.no_suspend = !(if (union_effects) l.suspends or r.suspends else l.suspends and r.suspends);
    const args = try a.dupe(m.TypeRef, t.args);
    for (args, 0..) |*arg, i| {
        const lhs = if (i < left.len) typed(left[i]).signature else null;
        const rhs = if (i < right.len) typed(right[i]).signature else null;
        if (try merge(a, modules, lhs, rhs, if (i + 1 == args.len) union_effects else !union_effects)) |child| arg.* = child;
    }
    // A possible result borrows only if both do; a demand holds if either does.
    const hx = borrows(modules, x);
    const hy = borrows(modules, y);
    const want = if (union_effects) hx and hy else hx or hy;
    if (args.len > 1 and want != isHandle(modules, args[0]))
        args[0] = if (!want) .{ .loc = args[0].loc, .name = "" } else if (hx) left[0] else right[0];
    t.args = args;
    return t;
}

const Frame = struct {
    a: std.mem.Allocator,
    d: *m.Diagnostic,
    globals: *const Globals,
    modules: []const m.Module,
    module: *const m.Module,
    owner: *const Function,
    parent: ?*Frame = null,
    captured_loan: ?Loan = null,
    shareable: bool = true,
    capture: ?*Signal = null,
    effects: Effects = .{},
    locals: std.ArrayList(struct { name: Str, value: Value }) = .empty,

    fn bind(self: *Frame, name: Str, value: Value) Error!void {
        if (!eq(name, "_")) try self.locals.append(self.a, .{ .name = name, .value = value });
    }

    fn handle(self: *Frame, t: m.TypeRef) bool {
        return isHandle(self.modules, t);
    }

    // Outside the trusted provider, a parameter that holds a handle lends
    // it whether or not it says @borrow, so its body cannot retain it.
    fn lent(self: *Frame, f: *const Function, p: m.Param) bool {
        if (p.borrowed or p.noescape) return true;
        return p.ty != null and holdsHandle(self.modules, p.ty.?, f.module.name);
    }

    // DESIGN §§16–18: a signature proves the shape of immutable data, but
    // never a function's hidden environment. Walk recursive data once per
    // declaration, checking every variant, including imported records.
    fn declaredValue(self: *Frame, ty: ?m.TypeRef) Error!Value {
        var v = typed(ty);
        v.accepts_loan = borrows(self.modules, v.signature);
        if (ty == null or v.signature != null) return v;
        const Item = struct { ty: m.TypeRef, params: []const Str = &.{} };
        var work: std.ArrayList(Item) = .empty;
        defer work.deinit(self.a);
        var seen: std.AutoHashMapUnmanaged(*const m.TypeDecl, void) = .empty;
        defer seen.deinit(self.a);
        try work.append(self.a, .{ .ty = ty.? });
        next: while (work.pop()) |item| {
            const t = item.ty;
            if (t.name.len == 0 or eq(t.name, "fn") or self.handle(t)) return v;
            // Check each actual argument at its use. Inside a declaration,
            // the corresponding parameter can recur at any nesting depth.
            for (item.params) |param| if (eq(t.name, param)) continue :next;
            if (endpoint(self.modules, t)) continue :next;
            for (t.args) |arg| try work.append(self.a, .{ .ty = arg, .params = item.params });
            for ([_]Str{ "Int", "Float", "Bool", "Nil", "String", "List", "Array", "Dict", "Set", "Result" }) |name| {
                if (!eq(name, t.name)) continue;
                continue :next;
            }
            // A tuple holds only its type arguments, already queued above.
            if (std.mem.startsWith(u8, t.name, "Tuple$")) continue :next;
            const owner = for (self.modules) |*mod| {
                if (eq(mod.path, t.loc.path)) break mod;
            } else return v;
            const module, const member = qualified(owner, t.name);
            // The failure ADTs hold only data. Their type arguments are
            // already queued above; Scope and Handle stay confined.
            if (eq(module, "flint/task")) {
                for ([_]Str{ "TaskFailure", "RuntimeFailure", "TryTaskFailure", "RuntimeCause", "TeardownReport", "RaceOkFailure", "TimeoutOutcome" }) |name| {
                    if (eq(member, name)) continue :next;
                }
                return v;
            }
            if (std.mem.startsWith(u8, module, "c/")) return v;
            for (self.modules) |mod| {
                if (!eq(mod.name, module)) continue;
                for (mod.types) |*decl| {
                    if (!eq(decl.name, member)) continue;
                    if (!(try seen.getOrPut(self.a, decl)).found_existing)
                        for (decl.variants) |variant| for (variant.fields) |field|
                            try work.append(self.a, .{ .ty = field, .params = decl.params });
                    continue :next;
                }
            }
            return v;
        }
        v.shareable = true;
        return v;
    }

    fn resolve(self: *Frame, name: Str, loc: m.Loc) Error!Value {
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
            const v = try parent.resolve(name, loc);
            // Match specialize.Body.find: every intervening lambda captures
            // a local, even a local alias of a top-level function.
            // Even a skipped callback can release its captures on a worker.
            if (v.local) {
                if (!v.shareable or v.effects.native) self.shareable = false;
                self.capture = try Signal.join(self.a, self.capture, v.capture);
                self.capture = try Signal.join(self.a, self.capture, v.effects.placement);
            }
            if (v.loan) |loan| {
                self.captured_loan = .{
                    .name = loan.name,
                    .decl = loan.decl,
                    .capture = loan.capture orelse loc,
                    .noescape = loan.noescape,
                };
            }
            return v;
        }
        const module, const member = qualified(self.module, name);
        if (self.globals.functions.getPtr(module)) |members| if (members.get(member)) |f| {
            if (f.reused and !f.decl.public) return error.PrivateDependency;
            if (f.decl.constant) {
                var value = typed(f.decl.result);
                value.shareable = true;
                return value;
            }
            return .{
                .function = f,
                .signature = f.signature,
                .shareable = true,
                .effects = f.effects,
                .accepts_loan = f.decl.params.len == 1 and self.lent(f, f.decl.params[0]),
            };
        };
        // DESIGN §19: synchronous stdio can still block the last permit.
        // Infer placement through helpers regardless of @no_suspend.
        const blocking_io = eq(module, "flint/io") and self.globals.uses_permits;
        return .{
            .shareable = constructor(name) or eq(name, "concat$") or eq(module, "flint/int") or eq(module, "flint/float") or eq(module, "flint/string"),
            .effects = .{ .native = blocking_io or std.mem.startsWith(u8, module, "c/") },
        };
    }

    fn body(self: *Frame, e: *const m.Expr, result: ?m.TypeRef) Error!void {
        const value = try self.expr(e, result);
        // DESIGN §§14–15: a checked scalar result copies the bits out of a
        // borrowed record. It cannot keep its owner, unlike a returned closure.
        // For inferred results we have no such proof before specialization.
        if (result == null or (!eq(result.?.name, "Int") and !eq(result.?.name, "Float") and !eq(result.?.name, "Bool")))
            try value.independent(self.d, e.loc, "return", e);
        if (typed(result).signature == null) {
            if (value.effects.native) {
                try attachCausalChain(self.a, self.d, self.globals, .placement, self.owner, e, false);
                return self.d.fail(e.loc, "returning a native-only callback requires an explicit @native_only function type", .{});
            }
            if (value.effects.placement) |s| s.restrict(e.loc, "returned callback", .placement, self.owner, e, false);
            try value.erase(self.d, e.loc, self.modules);
        }
    }

    fn expr(self: *Frame, e: *const m.Expr, expected: ?m.TypeRef) Error!Value {
        const v = try self.eval(e, expected);
        if (expected) |t| if (eq(t.name, "fn")) {
            try v.effects.fits(self.a, self.d, self.globals, e.loc, "callback", typed(t).effects, self.owner, e);
            if (nested(self.modules, v.signature, t)) |bad| return bad.report(self.d, e.loc, "nested callback");
            if (input(t, 0)) |arg| if (self.handle(arg) and !v.accepts_loan)
                return self.d.fail(e.loc, "scoped callback must @borrow its scoped handle", .{});
        };
        return v;
    }

    fn eval(self: *Frame, e: *const m.Expr, expected: ?m.TypeRef) Error!Value {
        switch (e.data) {
            .int, .float, .string => return .{ .shareable = true },
            .name => |name| {
                const v = try self.resolve(name, e.loc);
                // Ordinary function types cannot carry the storage restriction
                // through a higher-order call. Check these at direct calls.
                if (v.function) |f| if (f.launches() or f.storesCallback())
                    return self.d.fail(e.loc, "{s} must be called directly", .{name});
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
                    last = try self.expr(s.value, s.ty orelse if (i + 1 == stmts.len) expected else null);
                    if (s.binding) |name| try self.bind(name, last);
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
                        try joined.effects.include(self.a, branch.effects);
                        joined.signature = try merge(self.a, self.modules, joined.signature, branch.signature, true);
                        joined.shareable = joined.shareable and branch.shareable;
                        joined.capture = try Signal.join(self.a, joined.capture, branch.capture);
                        joined.accepts_loan = joined.accepts_loan and branch.accepts_loan;
                        if (joined.field_conflict orelse branch.field_conflict) |bad| return bad.report(self.d, e.loc, "nested callback");
                        joined.fields = &.{};
                        if (joined.function != branch.function) joined.function = null;
                    }
                }
                return joined;
            },
            .lambda => |lambda| {
                var child: Frame = .{ .a = self.a, .d = self.d, .globals = self.globals, .modules = self.modules, .module = self.module, .owner = self.owner, .parent = self };
                defer child.locals.deinit(self.a);
                var accepts = false;
                const result = lambda.result orelse if (typed(expected).signature) |t| t.args[t.args.len - 1] else null;
                const sig = try signature(self.a, e.loc, lambda.params, result, expected);
                for (lambda.params, 0..) |p, i| {
                    const ty = sig.args[i];
                    var value = try self.declaredValue(ty);
                    // A nested worker may capture the outer map item. Its
                    // concrete type is checked by specialize.transferable.
                    if (eq(ty.loc.path, "<flint/task>") and eq(ty.name, "a")) value.shareable = true;
                    const borrowed = p.borrowed or holdsHandle(self.modules, ty, null);
                    if (borrowed or p.noescape) value.loan = .{ .name = p.name, .decl = p.loc, .noescape = p.noescape };
                    if (i == 0) accepts = borrowed;
                    try child.bind(p.name, value);
                }
                try child.body(lambda.body, result);
                return .{ .signature = sig, .loan = child.captured_loan, .shareable = child.shareable, .capture = child.capture, .effects = child.effects, .accepts_loan = accepts };
            },
            .call => |call| {
                if (std.mem.startsWith(u8, call.name, "access$")) {
                    const box = try self.expr(call.args[0], null);
                    const key = call.name[7..];
                    if (std.fmt.parseUnsigned(usize, key, 10)) |i| {
                        if (i < box.fields.len) return box.fields[i];
                    } else |_| {
                        for (box.field_types, 0..) |field, i| {
                            if (eq(field.label, key) and i < box.fields.len) return box.fields[i];
                        }
                    }
                    // As for a pattern on an unknown box, retain its loan
                    // and the union of the possible callback restrictions.
                    return box;
                }
                if (eq(call.name, "assert$") or eq(call.name, "panic$")) {
                    _ = try self.expr(call.args[1], null);
                    return .{ .shareable = true };
                }
                if (eq(call.name, "echo$")) {
                    const value = try self.eval(call.args[0], expected);
                    if (call.args.len == 2) _ = try self.expr(call.args[1], null);
                    // Echo writes synchronously to stderr, just like io.println_error.
                    if (self.globals.uses_permits) self.effects.native = true;
                    return value;
                }
                // As in specialize.Body.expr, a local wins over a constructor.
                const callee = try self.resolve(call.name, e.loc);
                if (call.piped) if (callee.signature) |sig| {
                    if (sig.args.len == call.args.len) {
                        const factory = try self.a.create(m.Expr);
                        factory.* = .{ .loc = e.loc, .data = .{ .call = .{ .name = call.name, .args = call.args[1..] } } };
                        return self.eval(try m.Expr.applyPipe(self.a, call.args[0], factory), expected);
                    }
                };
                if (!callee.local and constructor(call.name)) {
                    const update = call.labels.len != 0 and eq(call.labels[0], "..");
                    const base = if (update) try self.expr(call.args[0], null) else Value{};
                    const args = call.args[@intFromBool(update)..];
                    const fields = try self.a.alloc(Value, args.len);
                    var box: Value = .{ .fields = fields, .shareable = true };
                    const module, const member = qualified(self.module, call.name);
                    for (self.modules) |mod| {
                        if (!eq(mod.name, module)) continue;
                        for (mod.types) |t| for (t.variants) |v| {
                            if (!eq(member, v.name)) continue;
                            box.field_types = v.fields;
                            // Even its provider can't hand a handle to a worker.
                            if (t.scoped) box.shareable = false;
                        };
                        break;
                    }
                    for (args, fields, 0..) |arg, *field, i| {
                        field.* = if (update and arg.data == .name and eq(arg.data.name, "inherit$"))
                            (if (i < base.fields.len) base.fields[i] else base)
                        else
                            try self.expr(arg, null);
                        box.shareable = box.shareable and field.shareable;
                        box.capture = try Signal.join(self.a, box.capture, field.capture);
                        if (field.loan) |loan| box.loan = loan;
                        box.field_conflict = box.field_conflict orelse field.field_conflict orelse nested(self.modules, field.signature, null);
                        try box.effects.include(self.a, field.effects);
                    }
                    return box;
                }
                const f = callee.function;
                const forwards = f != null and f.?.forwards();
                const scope = f != null and f.?.task() and eq(f.?.decl.name, "scope");
                const reverse = f != null and eq(f.?.module.name, "flint/list") and eq(f.?.decl.name, "reverse");
                var stored: Value = .{ .shareable = true };
                if (!forwards) try self.effects.include(self.a, callee.effects);
                for (call.args, 0..) |arg, i| {
                    const p = if (f != null and i < f.?.decl.params.len) f.?.decl.params[i] else null;
                    var slot = if (p) |param| param.ty else input(callee.signature, i);
                    const conditional = forwards and p != null and p.?.noescape;
                    // The scope body runs here, so inherit its placement.
                    if (scope and slot != null) slot.?.native_only = true;
                    const v = try self.expr(arg, if (conditional) null else slot);
                    stored.shareable = stored.shareable and v.shareable;
                    stored.capture = try Signal.join(self.a, stored.capture, v.capture);
                    // DESIGN §19, list.fl: reverse reorders cells without
                    // invoking their contents. Keep the union for subsequent
                    // patterns, not the original head/tail positions.
                    if (reverse) stored.effects = v.effects;
                    const worker = f != null and f.?.launches() and typed(slot).signature != null;
                    // Stored callbacks can outlive this call. Unlike joined
                    // workers they must also pass the loan check below.
                    // The supervisor's engine keeps start callbacks that were
                    // proven shareable where the user passed them to it.
                    const engine = eq(self.module.path, "<flint/supervisor>");
                    if (worker or (f != null and f.?.storesCallback() and typed(slot).signature != null)) {
                        if (!v.shareable and !engine) return self.d.fail(arg.loc, "{s} requires a callback with proven shareable captures", .{call.name});
                        // DESIGN §18: blocking work runs on its own pool, and a
                        // native owner's setup on its own thread. Either may be
                        // native-only but must never suspend there.
                        const blocking = (f.?.task() and eq(f.?.decl.name, "blocking")) or f.?.nativeLauncher();
                        if (!blocking) if (v.capture) |s| s.restrict(arg.loc, "captured callback", .placement, self.owner, arg, true);
                        try v.effects.fits(self.a, self.d, self.globals, arg.loc, call.name, .{ .suspends = !blocking, .native = blocking }, self.owner, arg);
                    }
                    if (conditional or scope) try self.effects.include(self.a, v.effects);
                    if (!conditional and typed(slot).signature == null) {
                        if (v.effects.native) {
                            try attachCausalChain(self.a, self.d, self.globals, .placement, self.owner, arg, false);
                            return self.d.fail(arg.loc, "cannot erase @native_only placement through '{s}'", .{call.name});
                        }
                        if (v.effects.placement) |s| s.restrict(arg.loc, call.name, .placement, self.owner, arg, false);
                    }
                    if (conditional or typed(slot).signature == null) try v.erase(self.d, arg.loc, self.modules);
                    const lends = if (p) |param| self.lent(f.?, param) else i == 0 and slot != null and self.handle(slot.?);
                    if (!lends and !worker and !scope) try v.independent(self.d, arg.loc, call.name, null);
                }
                if (f) |target| {
                    // These generic results contain only the checked inputs.
                    // Don't propagate this proof through arbitrary callbacks:
                    // list.map, for example, can introduce a new environment.
                    if (reverse) return stored;
                    // Specialization checks the concrete message and error
                    // types at actor_launch. Only the result, not the builder,
                    // can be captured by another worker.
                    if (target.nativeLauncher()) return .{ .shareable = true };
                    if (target.actor() and (eq(target.decl.name, "start") or eq(target.decl.name, "start_server") or
                        eq(target.decl.name, "mailbox_of") or eq(target.decl.name, "submit") or eq(target.decl.name, "new_name") or
                        eq(target.decl.name, "name_address") or eq(target.decl.name, "name_mailbox"))) return .{ .shareable = true };
                    // Names hold only a mailbox and a label.
                    if (target.supervisor() and (eq(target.decl.name, "start_factory") or eq(target.decl.name, "start_child_server") or
                        eq(target.decl.name, "new_name") or eq(target.decl.name, "address") or eq(target.decl.name, "mailbox")))
                        return .{ .shareable = true };
                    // Only checked worker outputs cross these boundaries.
                    // A scope body, by contrast, runs on the caller.
                    if (target.task() and (eq(target.decl.name, "await") or (target.launches() and !eq(target.decl.name, "start"))))
                        return .{ .shareable = true };
                    return self.declaredValue(target.decl.result);
                }
                if (callee.signature) |t| return self.declaredValue(t.args[t.args.len - 1]);
                if (!callee.local and callee.shareable) return .{ .shareable = true };
                return typed(null);
            },
        }
        return .{ .shareable = true };
    }

    fn pattern(self: *Frame, p: m.Pattern, v: Value) Error!void {
        switch (p.data) {
            .name => |name| if (!constructor(name)) try self.bind(name, v),
            .constructor => |c| {
                if (c.bit_size) |size| _ = try self.expr(size, null);
                if (eq(c.name, "Alias$")) {
                    try self.pattern(c.args[0], v);
                    return self.pattern(c.args[1], v);
                }
                for (c.args, 0..) |arg, i| {
                    const field: Value = if (i < v.fields.len) v.fields[i] else v;
                    try self.pattern(arg, field);
                }
            },
            else => {},
        }
    }
};

// A user-defined provider: only its own module is trusted with Handle.
const handle_source =
    \\@scoped
    \\pub opaque type Handle { RawHandle(Int) }
    \\pub fn with_handle(n: Int, @noescape body: fn(Handle) -> Result(a, String)) -> Result(a, String) {
    \\  let h = RawHandle(n)
    \\  let out = body(h)
    \\  let closed = close(h)
    \\  out
    \\}
    \\pub fn read(@borrow h: Handle) -> Int { case h { RawHandle(n) -> n } }
    \\fn close(h: Handle) -> Handle { h }
;

// A user-defined @scoped database provider exercising nested handles and @no_suspend.
const db_source =
    \\@scoped
    \\pub opaque type Connection { RawConnection(Int) }
    \\@scoped
    \\pub opaque type Statement { RawStatement(Int) }
    \\pub type Error { BindFailed(String) NoRow }
    \\@native_only @no_suspend
    \\fn finish(first: Result(a, Error), cleanup: Result(Nil, Error)) -> Result(a, Error) {
    \\  case first {
    \\    Error(err) -> Error(err)
    \\    Ok(x) -> case cleanup { Ok(_) -> Ok(x) Error(err) -> Error(err) }
    \\  }
    \\}
    \\@native_only @no_suspend
    \\pub fn with_connection(path: String, @noescape body: @native_only @no_suspend fn(Connection) -> Result(a, Error)) -> Result(a, Error) {
    \\  let db = RawConnection(0)
    \\  finish(body(db), close(db))
    \\}
    \\@native_only @no_suspend
    \\pub fn with_statement(@borrow db: Connection, sql: String, @noescape body: @native_only @no_suspend fn(Statement) -> Result(a, Error)) -> Result(a, Error) {
    \\  let stmt = RawStatement(0)
    \\  finish(body(stmt), finalize(stmt))
    \\}
    \\@native_only @no_suspend
    \\pub fn bind_int(@borrow stmt: Statement, index: Int, id: Int) -> Result(Nil, String) { Ok(Nil) }
    \\@native_only @no_suspend
    \\pub fn query_string(@borrow stmt: Statement) -> Result(String, Error) { Ok("") }
    \\@native_only @no_suspend
    \\pub fn exec(@borrow db: Connection, sql: String) -> Result(Nil, Error) { Ok(Nil) }
    \\@native_only @no_suspend
    \\fn close(@borrow db: Connection) -> Result(Nil, Error) { Ok(Nil) }
    \\@native_only @no_suspend
    \\fn finalize(@borrow stmt: Statement) -> Result(Nil, Error) { Ok(Nil) }
;

// Error-path-only shortest-path BFS over the checked call graph to explain
// transitive @native_only and @no_suspend conflicts without adding happy-path cost.
const ChainEdge = struct {
    loc: m.Loc,
    caller: Str,
    callee: Str,
    target: ?*const Function = null,
    goal_reason: Str = "",
    direct_decl: bool = false,
    is_echo: bool = false,
    is_capture: bool = false,
};

const Alias = struct {
    name: Str,
    expr: *const m.Expr,
};

fn cleanDisplayName(name: Str) Str {
    return if (std.mem.startsWith(u8, name, "0:")) name[2..] else name;
}

fn isGoalFn(f: *const Function, kind: Conflict) bool {
    return switch (kind) {
        .placement => f.decl.native_only,
        .suspension => f.decl.public and !f.decl.no_suspend and f.decl.export_name == null,
        .borrow => false,
    };
}

fn goalSuffix(kind: Conflict) Str {
    return switch (kind) {
        .placement => ", which is @native_only",
        .suspension => ", which may suspend",
        .borrow => "",
    };
}

fn formatChainEdge(a: std.mem.Allocator, e: ChainEdge, kind: Conflict) error{OutOfMemory}!Str {
    if (e.direct_decl) {
        return switch (kind) {
            .placement => std.fmt.allocPrint(a, "'{s}' is marked @native_only", .{e.callee}),
            .suspension => std.fmt.allocPrint(a, "'{s}' may suspend", .{e.callee}),
            .borrow => std.fmt.allocPrint(a, "'{s}'", .{e.callee}),
        };
    }
    if (e.is_echo) {
        if (e.caller.len > 0) return std.fmt.allocPrint(a, "'{s}' uses 'echo', which is @native_only", .{e.caller});
        return std.fmt.allocPrint(a, "uses 'echo', which is @native_only", .{});
    }
    if (e.is_capture) {
        if (e.caller.len > 0) return std.fmt.allocPrint(a, "'{s}' captures '{s}'{s}", .{ e.caller, e.callee, e.goal_reason });
        return std.fmt.allocPrint(a, "captures '{s}'{s}", .{ e.callee, e.goal_reason });
    }
    if (e.caller.len > 0) return std.fmt.allocPrint(a, "'{s}' calls '{s}'{s}", .{ e.caller, e.callee, e.goal_reason });
    return std.fmt.allocPrint(a, "calls '{s}'{s}", .{ e.callee, e.goal_reason });
}

const Scanner = struct {
    a: std.mem.Allocator,
    globals: *const Globals,
    module: *const m.Module,
    params: []const m.Param,
    caller: Str,
    kind: Conflict,
    include_captures: bool,
    aliases: std.ArrayList(Alias) = .empty,
    edges: std.ArrayList(ChainEdge) = .empty,

    fn lookupAlias(self: *const Scanner, name: Str) ?*const m.Expr {
        var i = self.aliases.items.len;
        while (i > 0) {
            i -= 1;
            if (eq(self.aliases.items[i].name, name)) return self.aliases.items[i].expr;
        }
        return null;
    }

    fn lookupParam(self: *const Scanner, name: Str) ?m.Param {
        for (self.params) |p| if (eq(p.name, name)) return p;
        return null;
    }

    fn lookupGlobal(self: *const Scanner, name: Str) ?*const Function {
        const mod_name, const member = qualified(self.module, name);
        if (self.globals.functions.getPtr(mod_name)) |members| return members.get(member);
        return null;
    }

    fn collectEnclosingAliases(self: *Scanner, e: *const m.Expr, target: *const m.Expr) error{OutOfMemory}!bool {
        if (e == target) return true;
        switch (e.data) {
            .block => |stmts| {
                const base = self.aliases.items.len;
                for (stmts) |s| {
                    if (try self.collectEnclosingAliases(s.value, target)) return true;
                    if (s.binding) |n| if (!eq(n, "_")) try self.aliases.append(self.a, .{ .name = n, .expr = s.value });
                }
                self.aliases.shrinkRetainingCapacity(base);
            },
            .call => |call| {
                for (call.args) |arg| if (try self.collectEnclosingAliases(arg, target)) return true;
            },
            .lambda => |l| {
                if (try self.collectEnclosingAliases(l.body, target)) return true;
            },
            .match => |x| {
                if (try self.collectEnclosingAliases(x.value, target)) return true;
                for (x.arms) |arm| if (try self.collectEnclosingAliases(arm.body, target)) return true;
            },
            .binary => |b| {
                if (try self.collectEnclosingAliases(b.lhs, target)) return true;
                if (try self.collectEnclosingAliases(b.rhs, target)) return true;
            },
            .neg, .unsafe_block => |inner| return self.collectEnclosingAliases(inner, target),
            else => {},
        }
        return false;
    }

    fn recordCallTarget(self: *Scanner, loc: m.Loc, display_name: Str, target_name: Str, is_capture: bool, depth: u8) error{OutOfMemory}!void {
        if (depth > 8) return;
        if (self.lookupAlias(target_name)) |aliased| {
            switch (aliased.data) {
                .name => |n| {
                    if (!eq(n, target_name)) return self.recordCallTarget(loc, cleanDisplayName(n), n, is_capture, depth + 1);
                },
                .lambda => |l| {
                    if (!is_capture) return self.scanExpr(l.body, depth + 1);
                    return self.scanExpr(l.body, depth + 1);
                },
                .call => |c| {
                    // e.g. let xs = list.reverse([later])
                    for (c.args) |arg| try self.recordCallableExpr(arg, loc, is_capture, depth + 1);
                    return;
                },
                else => {},
            }
        }
        if (self.lookupParam(target_name)) |p| {
            if (p.ty) |t| if (eq(t.name, "fn")) {
                if ((self.kind == .placement and t.native_only) or (self.kind == .suspension and !t.no_suspend)) {
                    try self.edges.append(self.a, .{
                        .loc = loc,
                        .caller = self.caller,
                        .callee = p.name,
                        .goal_reason = goalSuffix(self.kind),
                        .is_capture = is_capture,
                    });
                }
            };
            return;
        }
        const mod_name, _ = qualified(self.module, target_name);
        if (self.kind == .placement) {
            if ((eq(mod_name, "flint/io") and self.globals.uses_permits) or std.mem.startsWith(u8, mod_name, "c/")) {
                try self.edges.append(self.a, .{
                    .loc = loc,
                    .caller = self.caller,
                    .callee = display_name,
                    .goal_reason = ", which is @native_only",
                    .is_capture = is_capture,
                });
                return;
            }
        }
        if (self.lookupGlobal(target_name)) |f| {
            if (isGoalFn(f, self.kind)) {
                try self.edges.append(self.a, .{
                    .loc = loc,
                    .caller = self.caller,
                    .callee = display_name,
                    .goal_reason = goalSuffix(self.kind),
                    .is_capture = is_capture,
                });
            } else if (!f.decl.public and f.decl.export_name == null and f.module.path.len > 0 and f.module.path[0] != '<') {
                try self.edges.append(self.a, .{
                    .loc = loc,
                    .caller = self.caller,
                    .callee = display_name,
                    .target = f,
                    .is_capture = is_capture,
                });
            }
        }
    }

    fn recordCallableExpr(self: *Scanner, e: *const m.Expr, fallback_loc: m.Loc, is_capture: bool, depth: u8) error{OutOfMemory}!void {
        if (depth > 8) return;
        switch (e.data) {
            .lambda => |l| try self.scanExpr(l.body, depth + 1),
            .name => |n| try self.recordCallTarget(if (e.loc.line > 0) e.loc else fallback_loc, cleanDisplayName(n), n, is_capture, depth + 1),
            .block => |stmts| {
                const base = self.aliases.items.len;
                defer self.aliases.shrinkRetainingCapacity(base);
                for (stmts, 0..) |s, i| {
                    if (i + 1 == stmts.len) {
                        try self.recordCallableExpr(s.value, fallback_loc, is_capture, depth + 1);
                    } else {
                        try self.scanExpr(s.value, depth + 1);
                        if (s.binding) |n| if (!eq(n, "_")) try self.aliases.append(self.a, .{ .name = n, .expr = s.value });
                    }
                }
            },
            .match => |x| {
                try self.scanExpr(x.value, depth + 1);
                for (x.arms) |arm| try self.recordCallableExpr(arm.body, fallback_loc, is_capture, depth + 1);
            },
            .call => |c| {
                for (c.args) |arg| try self.recordCallableExpr(arg, fallback_loc, is_capture, depth + 1);
            },
            else => {},
        }
    }

    fn scanExpr(self: *Scanner, e: *const m.Expr, depth: u8) error{OutOfMemory}!void {
        if (depth > 16) return;
        switch (e.data) {
            .int, .float, .string => {},
            .lambda => {}, // Uninvoked lambdas do not run in the enclosing context.
            .name => |name| {
                if (self.include_captures) {
                    if (self.lookupAlias(name) != null) {
                        try self.recordCallTarget(e.loc, cleanDisplayName(name), name, true, depth + 1);
                    }
                }
            },
            .neg, .unsafe_block => |inner| try self.scanExpr(inner, depth + 1),
            .binary => |b| {
                try self.scanExpr(b.lhs, depth + 1);
                try self.scanExpr(b.rhs, depth + 1);
            },
            .block => |stmts| {
                const base = self.aliases.items.len;
                defer self.aliases.shrinkRetainingCapacity(base);
                for (stmts) |s| {
                    try self.scanExpr(s.value, depth + 1);
                    if (s.binding) |n| if (!eq(n, "_")) try self.aliases.append(self.a, .{ .name = n, .expr = s.value });
                }
            },
            .match => |x| {
                try self.scanExpr(x.value, depth + 1);
                for (x.arms) |arm| {
                    const base = self.aliases.items.len;
                    defer self.aliases.shrinkRetainingCapacity(base);
                    try self.bindPatternAliases(arm.pattern, x.value);
                    try self.scanExpr(arm.body, depth + 1);
                }
            },
            .call => |call| {
                if (eq(call.name, "echo$")) {
                    if (self.kind == .placement and self.globals.uses_permits) {
                        try self.edges.append(self.a, .{
                            .loc = e.loc,
                            .caller = self.caller,
                            .callee = "echo",
                            .goal_reason = ", which is @native_only",
                            .is_echo = true,
                        });
                    }
                    for (call.args) |arg| try self.scanExpr(arg, depth + 1);
                    return;
                }
                if (eq(call.name, "assert$") or eq(call.name, "panic$")) {
                    if (call.args.len > 1) try self.scanExpr(call.args[1], depth + 1);
                    return;
                }
                if (std.mem.startsWith(u8, call.name, "access$")) {
                    if (call.args.len > 0) try self.scanExpr(call.args[0], depth + 1);
                    return;
                }
                // Check direct target (including forwarding helpers and task.scope).
                if (self.lookupAlias(call.name) == null and self.lookupParam(call.name) == null) {
                    if (self.lookupGlobal(call.name)) |f| {
                        const is_scope = f.task() and eq(f.decl.name, "scope");
                        if (f.forwards() or is_scope) {
                            for (call.args, 0..) |arg, i| {
                                const is_cb = is_scope or (i < f.decl.params.len and f.decl.params[i].noescape);
                                if (is_cb) {
                                    try self.recordCallableExpr(arg, arg.loc, false, depth + 1);
                                } else {
                                    try self.scanExpr(arg, depth + 1);
                                }
                            }
                            return;
                        }
                        if (f.launches()) {
                            if (self.kind == .suspension and isGoalFn(f, .suspension)) {
                                try self.edges.append(self.a, .{
                                    .loc = e.loc,
                                    .caller = self.caller,
                                    .callee = cleanDisplayName(call.name),
                                    .goal_reason = ", which may suspend",
                                });
                            }
                            for (call.args) |arg| try self.scanExpr(arg, depth + 1);
                            return;
                        }
                    }
                }
                if (!constructor(call.name)) {
                    try self.recordCallTarget(e.loc, cleanDisplayName(call.name), call.name, false, depth + 1);
                }
                for (call.args) |arg| try self.scanExpr(arg, depth + 1);
            },
        }
    }

    fn bindPatternAliases(self: *Scanner, p: m.Pattern, subject: *const m.Expr) error{OutOfMemory}!void {
        switch (p.data) {
            .name => |n| if (!eq(n, "_") and !constructor(n)) try self.aliases.append(self.a, .{ .name = n, .expr = subject }),
            .constructor => |c| {
                for (c.args) |arg| try self.bindPatternAliases(arg, subject);
            },
            else => {},
        }
    }
};

fn attachCausalChain(
    a: std.mem.Allocator,
    d: *m.Diagnostic,
    globals: *const Globals,
    kind: Conflict,
    start_owner: *const Function,
    start_expr: ?*const m.Expr,
    include_captures: bool,
) error{OutOfMemory}!void {
    if (kind == .borrow) return;

    const Node = struct {
        func: *const Function,
        parent: ?usize,
        edge: ChainEdge,
    };
    var queue: std.ArrayList(Node) = .empty;
    var visited: std.AutoHashMapUnmanaged(*const Function, void) = .empty;

    // Seed edges from the starting point (either a callback expression or a function body).
    var root_scanner: Scanner = .{
        .a = a,
        .globals = globals,
        .module = start_owner.module,
        .params = start_owner.decl.params,
        .caller = if (start_expr == null) start_owner.decl.name else "",
        .kind = kind,
        .include_captures = include_captures,
    };

    if (start_expr) |se| {
        _ = try root_scanner.collectEnclosingAliases(start_owner.decl.body, se);
        switch (se.data) {
            .lambda => |l| try root_scanner.scanExpr(l.body, 0),
            .name => |n| {
                // Direct function reference (e.g. task.map([1], cleanup) or task.map([1], first))
                var resolved_name: Str = n;
                var resolved_expr: ?*const m.Expr = se;
                var hops: u8 = 0;
                while (hops < 8) : (hops += 1) {
                    if (root_scanner.lookupAlias(resolved_name)) |aliased| {
                        resolved_expr = aliased;
                        if (aliased.data == .name) {
                            resolved_name = aliased.data.name;
                            continue;
                        }
                        break;
                    }
                    break;
                }
                if (resolved_expr != null and resolved_expr.?.data == .lambda) {
                    try root_scanner.scanExpr(resolved_expr.?.data.lambda.body, 0);
                } else if (root_scanner.lookupGlobal(resolved_name)) |f| {
                    if (isGoalFn(f, kind)) {
                        if (f.decl.loc.line > 0 and f.decl.loc.path.len > 0 and f.decl.loc.path[0] != '<') {
                            const msg = try formatChainEdge(a, .{
                                .loc = f.decl.loc,
                                .caller = "",
                                .callee = cleanDisplayName(resolved_name),
                                .direct_decl = true,
                            }, kind);
                            try d.setLabels(&.{.{ .loc = f.decl.loc, .message = msg }});
                        }
                        return;
                    } else if (!f.decl.public and f.decl.export_name == null and f.module.path.len > 0 and f.module.path[0] != '<') {
                        try visited.put(a, f, {});
                        var fn_scanner: Scanner = .{
                            .a = a,
                            .globals = globals,
                            .module = f.module,
                            .params = f.decl.params,
                            .caller = f.decl.name,
                            .kind = kind,
                            .include_captures = false,
                        };
                        try fn_scanner.scanExpr(f.decl.body, 0);
                        root_scanner.edges = fn_scanner.edges;
                    }
                } else {
                    try root_scanner.recordCallTarget(se.loc, cleanDisplayName(resolved_name), resolved_name, false, 0);
                }
            },
            else => try root_scanner.recordCallableExpr(se, se.loc, include_captures, 0),
        }
    } else {
        try visited.put(a, start_owner, {});
        try root_scanner.scanExpr(start_owner.decl.body, 0);
    }

    var chain: std.ArrayList(ChainEdge) = .empty;
    var found = false;

    for (root_scanner.edges.items) |edge| {
        if (edge.goal_reason.len != 0) {
            try chain.append(a, edge);
            found = true;
            break;
        }
        if (edge.target) |target| {
            if (!(try visited.getOrPut(a, target)).found_existing) {
                try queue.append(a, .{ .func = target, .parent = null, .edge = edge });
            }
        }
    }

    var head: usize = 0;
    while (!found and head < queue.items.len and queue.items.len < 256) : (head += 1) {
        const cur = queue.items[head];
        var scanner: Scanner = .{
            .a = a,
            .globals = globals,
            .module = cur.func.module,
            .params = cur.func.decl.params,
            .caller = cur.func.decl.name,
            .kind = kind,
            .include_captures = false,
        };
        try scanner.scanExpr(cur.func.decl.body, 0);
        for (scanner.edges.items) |edge| {
            if (edge.goal_reason.len != 0) {
                var rev: std.ArrayList(ChainEdge) = .empty;
                try rev.append(a, edge);
                var idx: ?usize = head;
                while (idx) |i| {
                    try rev.append(a, queue.items[i].edge);
                    idx = queue.items[i].parent;
                }
                var k = rev.items.len;
                while (k > 0) {
                    k -= 1;
                    try chain.append(a, rev.items[k]);
                }
                found = true;
                break;
            }
            if (edge.target) |target| {
                if (!(try visited.getOrPut(a, target)).found_existing) {
                    try queue.append(a, .{ .func = target, .parent = head, .edge = edge });
                }
            }
        }
    }

    if (!found or chain.items.len == 0) return;

    // Emit at most 4 steps: all steps if <= 4, otherwise first 2 and last 2.
    var labels: [4]m.SecondaryLabel = undefined;
    var count: usize = 0;
    const total = chain.items.len;
    const indices: []const usize = if (total <= 4)
        ([_]usize{ 0, 1, 2, 3 })[0..total]
    else
        &.{ 0, 1, total - 2, total - 1 };
    for (indices) |idx| {
        const step = chain.items[idx];
        if (step.loc.line == 0 or step.loc.path.len == 0 or step.loc.path[0] == '<') continue;
        labels[count] = .{ .loc = step.loc, .message = try formatChainEdge(a, step, kind) };
        count += 1;
    }
    if (count > 0) try d.setLabels(labels[0..count]);
}

fn expectContract(source: Str, diagnostic: ?Str) !void {
    const parse = @import("parser.zig").parse;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: m.Diagnostic = .{ .allocator = a };
    errdefer std.debug.print("{s}\n{s}\n", .{ source, d.message });
    const modules = [_]m.Module{
        try parse(a, &d, "main", "main.fl", source),
        try parse(a, &d, "db", "db.fl", db_source),
        try parse(a, &d, "flint/list", "<flint/list>", @embedFile("list.fl")),
        try parse(a, &d, "flint/result", "result.fl", @embedFile("result.fl")),
        try parse(a, &d, "flint/task", "<flint/task>", @embedFile("task.fl")),
        try parse(a, &d, "handle", "handle.fl", handle_source),
    };
    if (diagnostic) |message| {
        try std.testing.expectError(error.InvalidProgram, check(a, &d, &modules, null));
        try std.testing.expect(std.mem.find(u8, d.message, message) != null);
    } else try check(a, &d, &modules, null);
}

test "inferred C exports distinguish a scalar copy from a loan and enforce host permits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: m.Diagnostic = .{ .allocator = a };
    const source =
        \\import flint/io
        \\type Context { Context(Int) }
        \\@export(c, "make") pub fn make(x) { Context(x) }
        \\@export(c, "read_value") pub fn read_value(@borrow c) { case c { Context(x) -> x } }
    ;
    const parse = @import("parser.zig").parse;
    const lower = @import("specialize.zig").lower;
    const good = try parse(a, &d, "api", "api.fl", source);
    try check(a, &d, &.{good}, try lower(a, &d, &.{good}));
    const bad = try parse(a, &d, "api", "api.fl", source ++ "\npub fn log() { io.println(\"busy\") }");
    try std.testing.expectError(error.InvalidProgram, check(a, &d, &.{bad}, try lower(a, &d, &.{bad})));
    try std.testing.expect(std.mem.find(u8, d.message, "native_only") != null);
}

test "private references into reused modules preserve the first contract diagnostic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: m.Diagnostic = .{ .allocator = a };
    const parse = @import("parser.zig").parse;
    const modules = [_]m.Module{
        try parse(a, &d, "dep", "dep.fl", "pub fn wait() -> Int { 1 } fn helper() -> Int { wait() }"),
        try parse(a, &d, "main", "main.fl", "import dep @no_suspend pub fn main() -> Int { dep.helper() }"),
    };
    try std.testing.expectError(error.InvalidProgram, check(a, &d, &modules, null));
    const expected = d.message;
    d = .{ .allocator = a };
    try std.testing.expectError(error.InvalidProgram, checkChanged(a, &d, &modules, null, &.{ true, false }));
    try std.testing.expectEqualStrings(expected, d.message);
}

test "scoped statement cleanup cannot suspend through a local alias" {
    // DESIGN §§17–19: db_source evaluates both arguments to finish. Add a
    // wait only on the cleanup path, leaving the provider's promise intact.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: m.Diagnostic = .{ .allocator = a };
    const cleanup = "{ let cleanup = fn() { let park = wait park() finalize(stmt) } cleanup() }";
    const source = try std.mem.replaceOwned(u8, a, db_source ++
        "\n@native_only pub fn wait() -> Nil { Nil }", "finalize(stmt)", cleanup);
    const db = try @import("parser.zig").parse(a, &d, "db", "db.fl", source);
    try std.testing.expectError(error.InvalidProgram, check(a, &d, &.{db}, null));
    try std.testing.expect(std.mem.find(u8, d.message, "'with_statement' may suspend") != null);
}

test "scoped continuations can keep a copy but not a loan or a closure over it" {
    const query =
        \\import db
        \\import flint/result
        \\fn identity(x: a) -> a { x }
        \\@native_only @no_suspend fn run(path: String) {
        \\  use conn <- db.with_connection(path)
        \\  use stmt <- db.with_statement(conn, "SELECT ?")
        \\  use _ <- result.try(db.bind_int(stmt, 1, 7) |> result.map_error(db.BindFailed))
        \\
    ;
    try expectContract(query ++ "db.query_string(stmt) }", null);
    try expectContract(query ++ "let copy = db.query_string(stmt) Ok(fn() { copy }) }", null);
    try expectContract(query ++ "let alias = stmt Ok(fn() { db.query_string(alias) }) }", "'stmt' escapes");
    try expectContract(query ++ "Ok(identity(conn)) }", "'conn' escapes through identity");
    try expectContract(query ++ "case True { True -> Error(db.NoRow) False -> Ok(stmt) } }", "'stmt' escapes");
}

test "scoped handles cannot escape through unannotated parameters or erased callbacks" {
    const source =
        \\import db
        \\@native_only @no_suspend
        \\fn apply(f: @native_only @no_suspend fn(@native_only @no_suspend fn(a) -> b) -> c, x: @native_only @no_suspend fn(a) -> b) -> c { f(x) }
        \\@native_only @no_suspend
        \\fn open(cb: @native_only @no_suspend fn(db.Connection) -> Result(a, db.Error)) -> Result(a, db.Error) { db.with_connection("x.db", cb) }
        \\@native_only @no_suspend
        \\fn count(conn: db.Connection) -> Result(Nil, db.Error) { db.exec(conn, "SELECT 1") }
        \\
    ;
    const steal = "@native_only @no_suspend fn steal(conn: db.Connection) -> Result(db.Connection, db.Error) { Ok(conn) }";
    try expectContract(source ++ steal, "'conn' escapes through return");
    try expectContract(source ++ "@native_only @no_suspend fn run() { apply(open, fn(conn) { Ok(conn) }) }", "'nested callback' must @borrow");
    try expectContract(source ++ "@native_only @no_suspend fn run() { let g = open apply(g, fn(conn) { Ok(conn) }) }", "'nested callback' must @borrow");
    const pick = "@native_only @no_suspend fn pass(cb: @native_only @no_suspend fn(a) -> b) -> Result(a, db.Error) { Error(db.NoRow) } @native_only @no_suspend fn run() { ";
    try expectContract(source ++ pick ++ "let g = case True { True -> pass False -> open } apply(g, fn(conn) { Ok(conn) }) }", "'nested callback' must @borrow");
    try expectContract(source ++ pick ++ "let g = case True { True -> open False -> pass } apply(g, fn(conn) { Ok(conn) }) }", "'nested callback' must @borrow");
    try expectContract(source ++ pick ++ "apply(pass, fn(conn) { Ok(conn) }) }", null);
    try expectContract(source ++ "@native_only @no_suspend fn run(path: String) { let f = fn(conn) { Ok(conn) } db.with_connection(path, f) }", "must @borrow");
    try expectContract(source ++ "@native_only @no_suspend fn run(path: String) { db.with_connection(path, { fn(conn) { Ok(conn) } }) }", "'conn' escapes");
    try expectContract(source ++ "@native_only @no_suspend fn run(path: String) { db.with_connection(path, count) }", null);
    try expectContract(source ++ "@native_only @no_suspend fn run() { open(count) }", null);
    try expectContract(source ++ "@native_only @no_suspend fn run(path: String) { use conn <- db.with_connection(path) count(conn) }", null);
    try expectContract(source ++ "@native_only @no_suspend fn run(path: String) { let f = fn(conn: db.Connection) { count(conn) } db.with_connection(path, f) }", null);
}

test "user @scoped handles get the SQLite loan rules outside their module" {
    const source =
        \\import handle
        \\import flint/task
        \\fn identity(x: a) -> a { x }
        \\fn apply(f: fn(fn(a) -> b) -> c, x: fn(a) -> b) -> c { f(x) }
        \\fn open(cb: fn(handle.Handle) -> Result(a, String)) -> Result(a, String) { handle.with_handle(1, cb) }
        \\fn count(h: handle.Handle) -> Result(Int, String) { Ok(handle.read(h)) }
        \\fn pass(cb: fn(a) -> b) -> Result(a, String) { Error("none") }
        \\
    ;
    try expectContract(source ++ "fn run() { use h <- handle.with_handle(1) Ok(handle.read(h)) }", null);
    try expectContract(source ++ "fn run() { use h <- handle.with_handle(1) let copy = handle.read(h) Ok(fn() { copy }) }", null);
    try expectContract(source ++ "fn run() { handle.with_handle(1, count) }", null);
    try expectContract(source ++ "fn run() { open(count) }", null);
    try expectContract(source ++ "fn run() { apply(pass, fn(h) { Ok(h) }) }", null);
    try expectContract(source ++ "fn steal(h: handle.Handle) -> Result(handle.Handle, String) { Ok(h) }", "'h' escapes through return");
    try expectContract(source ++ "fn run() { use h <- handle.with_handle(1) Ok(h) }", "'h' escapes through return");
    try expectContract(source ++ "fn run() { use h <- handle.with_handle(1) Ok(fn() { handle.read(h) }) }", "'h' escapes");
    try expectContract(source ++ "fn run() { use h <- handle.with_handle(1) Ok(identity(h)) }", "'h' escapes through identity");
    try expectContract(source ++ "fn run() { let f = fn(h) { Ok(h) } handle.with_handle(1, f) }", "scoped callback must @borrow its scoped handle");
    try expectContract(source ++ "fn run() { handle.with_handle(1, { fn(h) { Ok(h) } }) }", "'h' escapes");
    try expectContract(source ++ "fn run() { apply(open, fn(h) { Ok(h) }) }", "'nested callback' must @borrow its scoped handle");
    try expectContract(source ++ "fn run() { let g = case True { True -> pass False -> open } apply(g, fn(h) { Ok(h) }) }", "'nested callback' must @borrow");
    try expectContract(source ++ "fn run() { let g = case True { True -> open False -> pass } apply(g, fn(h) { Ok(h) }) }", "'nested callback' must @borrow");
    try expectContract(source ++ "fn run(@borrow h: handle.Handle) { task.map([1], fn(x) { let ignored = h x }) }", "shareable");
    try expectContract(source ++ "fn run(hs: List(handle.Handle)) { task.map([1], fn(x) { let ignored = hs x }) }", "shareable");
}

test "@scoped applies only to opaque type declarations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parse = @import("parser.zig").parse;
    for ([_]Str{ "@scoped pub type H { H(Int) }", "@scoped pub fn f() { 1 }", "@scoped pub const n = 1", "@scoped pub opaque type H = Int", "pub opaque type H { @scoped H(Int) }" }) |source| {
        var d: m.Diagnostic = .{ .allocator = a };
        try std.testing.expectError(error.InvalidProgram, parse(a, &d, "main", "main.fl", source));
    }
    var d: m.Diagnostic = .{ .allocator = a };
    const ok = try parse(a, &d, "main", "main.fl", "/// A handle.\n@deprecated(\"old\")\n@scoped\npub opaque type H { H(Int) }");
    try std.testing.expect(ok.types[0].scoped and ok.types[0].is_opaque and ok.types[0].deprecated != null);
}

test "check @noescape and @borrow where declared even without a caller" {
    try expectContract("type Box { Box(Int) } fn read(@borrow x: Box) -> Int { case x { Box(n) -> n } }", null);
    try expectContract("type Box { Box(String) } fn read(@borrow x: Box) -> String { case x { Box(s) -> s } }", "escapes");
    try expectContract("fn save(@noescape cb: fn() -> Int) { let call = cb fn() { call() } }", "'cb' escapes");
    try expectContract("fn store(f) { f } fn bad(@borrow x: Int) { store(fn() { x + 1 }) 0 }", "escapes through store");
    try expectContract("type Pair { Pair(Int, Int) } fn read(@borrow x: Int) { case Pair(x, 7) { Pair(_, n) -> n } }", null);
}

test "worker captures follow nested closures, data and aliases through the join" {
    const source = "import flint/task import db ";
    const tree = source ++ "type Tree(a) { Leaf(List(a)) Branch(Tree(a), Tree(a)) } ";
    try expectContract(tree ++ "fn run(t: Tree(String)) { task.map([1], fn(x) { let ignored = t x }) }", null);
    try expectContract(tree ++ "fn run(t: Tree(db.Statement)) { task.map([1], fn(x) { let ignored = t x }) }", "shareable");
    try expectContract(source ++ "type Tree { Leaf(List(String)) Branch(Tree, Tree) } fn run(@borrow tree: Tree) { let data = Ok(tree) let f = fn(x) { let ignored = data x } task.map_limit([1], fn(x) { f(x) }, concurrency: 1) }", null);
    try expectContract(source ++ "type Tree { Leaf(List(db.Statement)) Branch(Tree, Tree) } fn run(tree: Tree) { let data = Ok(tree) let f = fn(x) { let ignored = data x } task.map_limit([1], fn(x) { f(x) }, concurrency: 1) }", "shareable");
    try expectContract(source ++ "fn run(@borrow s: db.Statement) { task.try_map([1], fn(x) { let inner = fn() { let ignored = s x } Ok(inner()) }) }", "shareable");
    try expectContract(source ++ "fn run(f: fn(Int) -> Int) { task.map([1], f) }", "shareable");
    try expectContract(source ++ "fn run(f: fn() -> Int) { task.scope(fn(s) { let h = task.start(s, fn() { f() }) 0 }) }", "shareable");
    try expectContract(source ++ "fn run() { let launch = task.try_map_limit Nil }", "called directly");
}

test "worker placement includes indirect cleanup but scope runs on the caller" {
    const source = "import flint/task @native_only fn cleanup(x) { x } ";
    try expectContract(source ++ "@native_only fn run() { task.scope(fn(s) { cleanup(1) }) }", null);
    try expectContract(source ++ "fn run() { task.scope(fn(s) { cleanup(1) }) }", null);
    try expectContract(source ++ "pub fn run() -> Int { task.scope(fn(s) { cleanup(1) }) }", "@native_only");
    try expectContract(source ++ "@native_only fn run() { task.map([1], cleanup) }", "@native_only");
    try expectContract(source ++ "@native_only fn run() { task.try_map_limit([1], fn(x) { let finish = cleanup let done = finish(x) Ok(x) }, concurrency: 1) }", "@native_only");
    try expectContract(source ++ "@native_only fn run() { let finish = fn() { cleanup(1) } task.scope(fn(s) { let h = task.start(s, fn() { let unused = finish 0 }) 0 }) }", "shareable");
    try expectContract(source ++ "pub fn wait(x: Int) -> Int { x } fn run() { task.map([1], wait) }", null);
}

test "higher-order inputs accept every callback allowed by the caller" {
    const source =
        \\pub fn wait(x: Int) -> Int { x }
        \\@no_suspend fn apply(f: @no_suspend fn(Int) -> Int, x: Int) -> Int { f(x) }
        \\@no_suspend fn ignore(f: fn(Int) -> Int, x: Int) -> Int { x }
        \\@no_suspend fn via(f: @no_suspend fn(fn(Int) -> Int, Int) -> Int, x: Int) -> Int { f(wait, x) }
        \\@no_suspend fn hash(x: Int) -> Int {
    ;
    try expectContract(source ++ "apply(wait, x) }", "may suspend");
    try expectContract(source ++ "via(apply, x) }", "nested callback");
    try expectContract(source ++ "let g = case True { True -> ignore False -> apply } via(g, x) }", "nested callback");
    try expectContract(source ++ "let g = case True { True -> Ok(apply) False -> Error(0) } case g { Ok(h) -> h(wait, x) Error(_) -> 0 } }", "nested callback");
    try expectContract(source ++ "case Ok(apply) { Ok(h) -> h(hash, x) Error(_) -> 0 } }", null);
    try expectContract(source ++ "let g = fn(f: @no_suspend fn(Int) -> Int, y: Int) { f(y) } via(g, x) }", "nested callback");
    try expectContract(source ++ "via(ignore, x) }", null);
    try expectContract(source ++ "via(fn(f, y) { y }, x) }", null);
    try expectContract(source ++ "via(ignore, x) } fn narrower(g: @no_suspend fn(@no_suspend fn(Int) -> Int, Int) -> Int) { g(hash, 1) } fn run() { narrower(ignore) }", null);
}

test "nested placement reverses at inputs and preserves direction at results" {
    const source =
        \\@native_only @no_suspend fn native(x: Int) -> Int { x }
        \\@no_suspend fn safe(x: Int) -> Int { x }
        \\fn worker(f: @no_suspend fn(Int) -> Int) -> Int { f(1) }
        \\fn wide(f: @native_only @no_suspend fn(Int) -> Int) -> Int { 1 }
        \\fn via(g: fn(@native_only @no_suspend fn(Int) -> Int) -> Int) { g(native) }
        \\fn factory(g: fn() -> @no_suspend fn(Int) -> Int) { let f = g() f(1) }
    ;
    try expectContract(source ++ "fn run() { via(worker) }", "@native_only");
    try expectContract(source ++ "fn run() { via(wide) }", null);
    try expectContract(source ++ "fn make() -> @native_only @no_suspend fn(Int) -> Int { native } fn run() { factory(make) }", "@native_only");
    try expectContract(source ++ "fn make() -> fn(Int) -> Int { safe } fn run() { factory(make) }", "may suspend");
    try expectContract(source ++ "fn make() -> @no_suspend fn(Int) -> Int { safe } fn run() { factory(make) }", null);
    try expectContract(source ++ "fn good(g: fn(fn(Int) -> Int) -> Int) -> fn(@no_suspend fn(Int) -> Int) -> Int { g }", null);
    try expectContract(source ++ "fn bad(g: fn(@no_suspend fn(Int) -> Int) -> Int) -> fn(fn(Int) -> Int) -> Int { g }", "may suspend");
    try expectContract("fn good(g: fn(fn(@no_suspend fn() -> Int) -> Int) -> Int) -> fn(fn(fn() -> Int) -> Int) -> Int { g }", null);
    try expectContract("fn bad(g: fn(fn(fn() -> Int) -> Int) -> Int) -> fn(fn(@no_suspend fn() -> Int) -> Int) -> Int { g }", "may suspend");
}

test "private placement reaches worker boundaries through cycles, captures and returns" {
    const source =
        \\import flint/task
        \\@native_only @no_suspend fn native(x: Int) -> Int { x }
        \\@no_suspend fn first(x: Int) -> Int { let next = second next(x) }
        \\fn second(x: Int) -> Int { case x { 0 -> first(1) _ -> native(x) } }
        \\
    ;
    try expectContract(source ++ "@native_only @no_suspend pub fn api() -> Int { first(1) }", null);
    try expectContract(source ++ "pub fn api() -> Int { let unused = first 1 }", null);
    try expectContract(source ++ "pub fn api() -> Int { first(1) }", "'api' requires @native_only");
    try expectContract(source ++ "fn run() { task.map([1], first) }", "@native_only");
    try expectContract(source ++ "fn run() { let f = first let g = fn(x) { let unused = f x } task.map([1], g) }", "captured callback");
    try expectContract(source ++ "fn make() { first }", "@native_only");
    try expectContract(source ++ "fn make() -> @native_only @no_suspend fn(Int) -> Int { first }", null);
    try expectContract(source ++ "fn store(x) { x } fn run() { store(first) }", "@native_only");
}

test "private cycles propagate only invoked effects through aliases and forwarding" {
    const source =
        \\import flint/list
        \\pub fn wait(x: Int) -> Int { x }
        \\@no_suspend fn run() { list.map([1], fn(x) { first(x) }) }
        \\fn first(x) { let g = second g(x) }
        \\fn second(x) { case x { 0 -> first(1) _ ->
    ;
    try expectContract(source ++ "{ let unused = fn() { wait(x) } x } } }", null);
    try expectContract(source ++ "third(x) } } fn third(x) { wait(x) }", "'run' may suspend");
}

test "list traversals forward callback effects without retaining the callback" {
    const source = "import flint/list @native_only @no_suspend fn native(x: Int) { x } ";
    try expectContract(source ++ "fn run(xs) { list.map(xs, native) }", null);
    try expectContract(source ++ "fn run(xs) { list.map(xs, native) } pub fn api() -> List(Int) { run([]) }", "'api' requires @native_only");
    try expectContract(source ++ "@native_only @no_suspend fn run(xs) { list.map(xs, native) }", null);
    try expectContract(source ++ "fn run(@borrow x: Int) { list.map([1], fn(n) { n + x }) }", null);
}

test "reversing stored callbacks preserves their suspension bound without invoking them" {
    const source =
        \\import flint/list
        \\pub fn wait(x: Int) -> Int { x }
        \\fn later(x) { wait(x) }
        \\fn now(x) { x + 1 }
        \\@no_suspend fn run() {
        \\  let reverse = list.reverse
        \\  let map = list.map
        \\
    ;
    try expectContract(source ++ "let unused = reverse([later]) 0 }", null);
    const invoke = " case xs { [] -> [] [f, .._] -> map([], f) } }";
    try expectContract(source ++ "let xs = reverse([now, now])" ++ invoke, null);
    try expectContract(source ++ "let xs = reverse([now, later])" ++ invoke, "'run' may suspend");
    try expectContract(source ++ "let xs = reverse([wait])" ++ invoke, "'run' may suspend");
    try expectContract("import flint/list @no_suspend fn run(xs: List(fn(Int) -> Int)) { case list.reverse(xs) { [] -> 0 [f, .._] -> f(1) } }", "may suspend");
}

test "placement and suspension propagate independently through result callbacks" {
    const source =
        \\import flint/result
        \\@native_only @no_suspend fn native(x: Int) { x }
        \\pub fn wait(x: Int) { Ok(x) }
        \\
    ;
    try expectContract(source ++ "@no_suspend fn run(x) { result.map_error(x, native) }", null);
    try expectContract(source ++ "@no_suspend fn run(x) { result.map_error(x, native) } pub fn api() -> Int { run(1) }", "'api' requires @native_only");
    try expectContract(source ++ "@native_only @no_suspend fn run(x) { let f = wait result.try(x, f) }", "may suspend");
    try expectContract(source ++ "@no_suspend fn run(x) { result.try(x, fn(n) { Ok(n) }) }", null);
    try expectContract(source ++ "@no_suspend fn run(x) { first(x) } fn first(x) { second(x) } fn second(x) { wait(x) }", "'run' may suspend");
    try expectContract(source ++ "fn worker(f: fn(Int) -> Int) { f(1) } @native_only fn run() { worker(native) }", "@native_only");
}
