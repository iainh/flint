//! DESIGN §17: `task.await(h)` returns the child's value or leaves the scope
//! body without resuming it. task_rights.zig confines every await to the
//! body of its own `task.scope` callback, so the failure path only has to
//! leave that one function. Rewrite each await into
//!
//!     case await_status(h) { Ok(v) -> <rest of the body> Error(_) -> abandon() }
//!
//! so `abandon()` always sits in tail position. Ordinary ownership then drops
//! every live value on that path, and the runtime adapter reads the abandoned
//! flag instead of the placeholder result (src/task_scope.c).
//!
//! The continuation ("rest of the body") is an expression with one hole. It
//! may mention outer names, so it must never move under a binding that could
//! shadow them. When an await sits inside a block or case arm and the
//! continuation is not closed, evaluate that construct to a local
//! `Result(_, Nil)` first and branch on it once, outside the construct.
const std = @import("std");
const m = @import("model.zig");
const Str = m.Str;
const Expr = m.Expr;
const Error = error{ InvalidProgram, OutOfMemory };

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

pub fn rewrite(a: std.mem.Allocator, d: *m.Diagnostic, modules: []const m.Module) Error![]const m.Module {
    var out: ?[]m.Module = null;
    for (modules, 0..) |mod, i| {
        if (eq(mod.name, "flint/task")) continue;
        for (mod.imports) |imp| {
            if (eq(imp.name, "flint/task")) break;
        } else continue;
        var r: Rewrite = .{ .a = a, .d = d, .imports = mod.imports };
        var functions: ?[]m.FnDecl = null;
        for (mod.functions, 0..) |f, j| {
            const body = try r.expr(f.body);
            if (body == f.body) continue;
            if (functions == null) functions = try a.dupe(m.FnDecl, mod.functions);
            functions.?[j].body = body;
        }
        const changed = functions orelse continue;
        if (out == null) out = try a.dupe(m.Module, modules);
        out.?[i].functions = changed;
    }
    return out orelse modules;
}

// A continuation is an expression containing exactly one `hole` name. It is
// closed when it mentions no other name, so it can move under any binding.
const K = struct { expr: *const Expr, hole: Str, closed: bool };
const Fail = enum { abandon, step };

const Rewrite = struct {
    a: std.mem.Allocator,
    d: *m.Diagnostic,
    imports: []const m.Import,
    next: usize = 0,

    fn task(r: *Rewrite, name: Str, member: Str) bool {
        const dot = std.mem.findScalar(u8, name, '.') orelse return false;
        if (!eq(name[dot + 1 ..], member)) return false;
        if (eq(name[0..dot], "0:flint/task")) return true;
        for (r.imports) |imp| if (eq(imp.name, "flint/task") and eq(imp.qualifier() orelse continue, name[0..dot])) return true;
        return false;
    }

    fn fresh(r: *Rewrite, prefix: Str) !Str {
        r.next += 1;
        return std.fmt.allocPrint(r.a, "0{s}{d}", .{ prefix, r.next });
    }

    fn node(r: *Rewrite, loc: m.Loc, data: @FieldType(Expr, "data")) !*const Expr {
        const e = try r.a.create(Expr);
        e.* = .{ .loc = loc, .data = data };
        return e;
    }

    fn ref(r: *Rewrite, loc: m.Loc, n: Str) !*const Expr {
        return r.node(loc, .{ .name = n });
    }

    fn call(r: *Rewrite, loc: m.Loc, callee: Str, args: []const *const Expr) !*const Expr {
        return r.node(loc, .{ .call = .{ .name = callee, .args = try r.a.dupe(*const Expr, args) } });
    }

    fn block(r: *Rewrite, stmts: []const m.Statement) !*const Expr {
        return r.node(stmts[stmts.len - 1].value.loc, .{ .block = try r.a.dupe(m.Statement, stmts) });
    }

    fn hole(r: *Rewrite, loc: m.Loc) !struct { Str, *const Expr } {
        const n = try r.fresh("hole");
        return .{ n, try r.ref(loc, n) };
    }

    // An await inside a nested lambda belongs to another scope body (or is
    // rejected by task_rights.zig). Scope bodies are rewritten bottom-up.
    fn has(r: *Rewrite, e: *const Expr) bool {
        return switch (e.data) {
            .int, .float, .string, .name, .lambda => false,
            .neg, .unsafe_block => |x| r.has(x),
            .binary => |b| r.has(b.lhs) or r.has(b.rhs),
            .block => |stmts| for (stmts) |s| {
                if (r.has(s.value)) break true;
            } else false,
            .call => |c| r.task(c.name, "await") or for (c.args) |arg| {
                if (r.has(arg)) break true;
            } else false,
            .match => |x| r.has(x.value) or for (x.arms) |arm| {
                if (r.has(arm.body)) break true;
            } else false,
        };
    }

    // Rebuild only what contains a scope callback; share everything else.
    fn expr(r: *Rewrite, e: *const Expr) Error!*const Expr {
        switch (e.data) {
            .int, .float, .string, .name => return e,
            .neg => |x| {
                const y = try r.expr(x);
                return if (y == x) e else r.node(e.loc, .{ .neg = y });
            },
            .unsafe_block => |x| {
                const y = try r.expr(x);
                return if (y == x) e else r.node(e.loc, .{ .unsafe_block = y });
            },
            .binary => |b| {
                const l = try r.expr(b.lhs);
                const rhs = try r.expr(b.rhs);
                if (l == b.lhs and rhs == b.rhs) return e;
                var copy = b;
                copy.lhs = l;
                copy.rhs = rhs;
                return r.node(e.loc, .{ .binary = copy });
            },
            .lambda => |l| {
                const body = try r.expr(l.body);
                if (body == l.body) return e;
                var copy = l;
                copy.body = body;
                return r.node(e.loc, .{ .lambda = copy });
            },
            .block => |stmts| {
                var out: ?[]m.Statement = null;
                for (stmts, 0..) |s, i| {
                    const v = try r.expr(s.value);
                    if (v == s.value) continue;
                    if (out == null) out = try r.a.dupe(m.Statement, stmts);
                    out.?[i].value = v;
                }
                return if (out) |o| r.node(e.loc, .{ .block = o }) else e;
            },
            .match => |x| {
                const value = try r.expr(x.value);
                var arms: ?[]m.Arm = null;
                for (x.arms, 0..) |arm, i| {
                    const body = if (i > 0 and arm.body == x.arms[i - 1].body and arms != null) arms.?[i - 1].body else try r.expr(arm.body);
                    if (body == arm.body) continue;
                    if (arms == null) arms = try r.a.dupe(m.Arm, x.arms);
                    arms.?[i].body = body;
                }
                if (value == x.value and arms == null) return e;
                return r.node(e.loc, .{ .match = .{ .value = value, .arms = arms orelse x.arms } });
            },
            .call => |c| {
                var args: ?[]*const Expr = null;
                for (c.args, 0..) |arg, i| {
                    const v = try r.expr(arg);
                    if (v == arg) continue;
                    if (args == null) args = try r.a.dupe(*const Expr, c.args);
                    args.?[i] = v;
                }
                // task_rights.zig: a scope takes one direct fn(scope) callback.
                if (r.task(c.name, "scope") and c.args.len == 1 and c.args[0].data == .lambda) {
                    const lambda = (args orelse c.args)[0];
                    var l = lambda.data.lambda;
                    if (r.has(l.body)) {
                        const n, const h = try r.hole(l.body.loc);
                        l.body = try r.cps(l.body, .{ .expr = h, .hole = n, .closed = true }, .abandon);
                        if (args == null) args = try r.a.dupe(*const Expr, c.args);
                        args.?[0] = try r.node(lambda.loc, .{ .lambda = l });
                    }
                }
                const changed = args orelse return e;
                var copy = c;
                copy.args = changed;
                return r.node(e.loc, .{ .call = copy });
            },
        }
    }

    // Replace the continuation's hole. Holes never occur under a lambda.
    fn apply(r: *Rewrite, k: K, v: *const Expr) Error!*const Expr {
        return r.subst(k.expr, k.hole, v);
    }

    fn subst(r: *Rewrite, e: *const Expr, h: Str, v: *const Expr) Error!*const Expr {
        switch (e.data) {
            .name => |n| return if (eq(n, h)) v else e,
            .int, .float, .string, .lambda => return e,
            .neg => |x| return r.node(e.loc, .{ .neg = try r.subst(x, h, v) }),
            .unsafe_block => |x| return r.node(e.loc, .{ .unsafe_block = try r.subst(x, h, v) }),
            .binary => |b| {
                var copy = b;
                copy.lhs = try r.subst(b.lhs, h, v);
                copy.rhs = try r.subst(b.rhs, h, v);
                return r.node(e.loc, .{ .binary = copy });
            },
            .block => |stmts| {
                const out = try r.a.dupe(m.Statement, stmts);
                for (out) |*s| s.value = try r.subst(s.value, h, v);
                return r.node(e.loc, .{ .block = out });
            },
            .match => |x| {
                const arms = try r.a.dupe(m.Arm, x.arms);
                for (arms) |*arm| arm.body = try r.subst(arm.body, h, v);
                return r.node(e.loc, .{ .match = .{ .value = try r.subst(x.value, h, v), .arms = arms } });
            },
            .call => |c| {
                var copy = c;
                const args = try r.a.dupe(*const Expr, c.args);
                for (args) |*arg| arg.* = try r.subst(arg.*, h, v);
                copy.args = args;
                return r.node(e.loc, .{ .call = copy });
            },
        }
    }

    fn failure(r: *Rewrite, loc: m.Loc, fail: Fail) !*const Expr {
        return switch (fail) {
            .abandon => r.call(loc, "0:flint/task.abandon", &.{}),
            .step => r.call(loc, "Error", &.{try r.ref(loc, "Nil")}),
        };
    }

    // case scrutinee { Ok(bound) -> success Error(_) -> fail }
    fn branch(r: *Rewrite, loc: m.Loc, scrutinee: *const Expr, bound: Str, success: *const Expr, fail: Fail) !*const Expr {
        const ok = try r.a.dupe(m.Pattern, &.{.{ .loc = loc, .data = .{ .name = bound } }});
        const err = try r.a.dupe(m.Pattern, &.{.{ .loc = loc, .data = .{ .name = "_" } }});
        const arms = try r.a.dupe(m.Arm, &.{
            .{ .pattern = .{ .loc = loc, .data = .{ .constructor = .{ .name = "Ok", .args = ok } } }, .body = success },
            .{ .pattern = .{ .loc = loc, .data = .{ .constructor = .{ .name = "Error", .args = err } } }, .body = try r.failure(loc, fail) },
        });
        return r.node(loc, .{ .match = .{ .value = scrutinee, .arms = arms } });
    }

    // Evaluate a binding construct to Result(_, Nil), then continue outside it.
    fn wrap(r: *Rewrite, e: *const Expr, k: K, fail: Fail) Error!*const Expr {
        const n, const h = try r.hole(e.loc);
        const inner = try r.cps(e, .{ .expr = try r.call(e.loc, "Ok", &.{h}), .hole = n, .closed = true }, .step);
        const t = try r.fresh("step");
        return r.branch(e.loc, inner, t, try r.apply(k, try r.ref(e.loc, t)), fail);
    }

    fn cps(r: *Rewrite, e: *const Expr, k: K, fail: Fail) Error!*const Expr {
        if (!r.has(e)) return r.apply(k, e);
        const loc = e.loc;
        switch (e.data) {
            .int, .float, .string, .name, .lambda => unreachable,
            // foreign.zig usually strips unsafe blocks first. Where one
            // remains, the rewritten inner expression stays inside it.
            .unsafe_block => |x| {
                const n, const h = try r.hole(loc);
                return r.cps(x, .{ .expr = try r.apply(k, try r.node(loc, .{ .unsafe_block = h })), .hole = n, .closed = false }, fail);
            },
            .neg => |x| {
                const n, const h = try r.hole(loc);
                return r.cps(x, .{ .expr = try r.apply(k, try r.node(loc, .{ .neg = h })), .hole = n, .closed = false }, fail);
            },
            .binary => |b| {
                // The parser already turned && and || into case expressions.
                // Treat the operands like two arguments, evaluated in order.
                const n, const h = try r.hole(loc);
                var copy = b;
                if (!r.has(b.rhs)) {
                    copy.lhs = h;
                    return r.cps(b.lhs, .{ .expr = try r.apply(k, try r.node(loc, .{ .binary = copy })), .hole = n, .closed = false }, fail);
                }
                copy.rhs = h;
                if (!r.has(b.lhs) and pure(b.lhs))
                    return r.cps(b.rhs, .{ .expr = try r.apply(k, try r.node(loc, .{ .binary = copy })), .hole = n, .closed = false }, fail);
                const t = try r.fresh("arg");
                copy.lhs = try r.ref(loc, t);
                const rest = try r.cps(b.rhs, .{ .expr = try r.apply(k, try r.node(loc, .{ .binary = copy })), .hole = n, .closed = false }, fail);
                const n2, const h2 = try r.hole(loc);
                return r.cps(b.lhs, .{ .expr = try r.block(&.{
                    .{ .loc = loc, .binding = t, .value = h2 },
                    .{ .loc = loc, .binding = null, .value = rest },
                }), .hole = n2, .closed = false }, fail);
            },
            .call => |c| {
                if (r.task(c.name, "await")) {
                    const t = try r.fresh("await");
                    const status = try r.call(loc, "0:flint/task.await_status", c.args);
                    return r.branch(loc, status, t, try r.apply(k, try r.ref(loc, t)), fail);
                }
                // declarations.zig has already put labelled arguments in
                // declaration order. Only a record update keeps its ".."
                // label; its inherit$ placeholders are names and stay put.
                return r.arguments(e, c, 0, &.{}, k, fail);
            },
            .block => |stmts| {
                if (!k.closed) return r.wrap(e, k, fail);
                return r.statements(stmts, k, fail);
            },
            .match => |x| {
                const n, const h = try r.hole(loc);
                const awaits = for (x.arms) |arm| {
                    if (r.has(arm.body)) break true;
                } else false;
                if (!awaits) return r.cps(x.value, .{ .expr = try r.apply(k, try r.node(loc, .{ .match = .{ .value = h, .arms = x.arms } })), .hole = n, .closed = false }, fail);
                if (!k.closed) return r.wrap(e, k, fail);
                const arms = try r.a.dupe(m.Arm, x.arms);
                for (arms, 0..) |*arm, i| {
                    if (i > 0 and x.arms[i].body == x.arms[i - 1].body) {
                        arm.body = arms[i - 1].body;
                        continue;
                    }
                    arm.body = try r.armBody(arm.body, k, fail);
                }
                return r.cps(x.value, .{ .expr = try r.node(loc, .{ .match = .{ .value = h, .arms = arms } }), .hole = n, .closed = false }, fail);
            },
        }
    }

    // sema.zig recognizes a guarded arm by its two-statement guard$ block.
    fn armBody(r: *Rewrite, body: *const Expr, k: K, fail: Fail) Error!*const Expr {
        if (body.data == .block and body.data.block.len == 2 and eq(body.data.block[0].binding orelse "", "guard$")) {
            const stmts = body.data.block;
            if (r.has(stmts[0].value)) return r.d.fail(stmts[0].value.loc, "task.await cannot appear in a case guard", .{});
            const out = try r.a.dupe(m.Statement, stmts);
            out[1].value = try r.cps(stmts[1].value, k, fail);
            return r.node(body.loc, .{ .block = out });
        }
        return r.cps(body, k, fail);
    }

    fn statements(r: *Rewrite, stmts: []const m.Statement, k: K, fail: Fail) Error!*const Expr {
        const i = for (stmts, 0..) |s, i| {
            if (r.has(s.value)) break i;
        } else return r.apply(k, try r.block(stmts));
        const s = stmts[i];
        const n, const h = try r.hole(s.value.loc);
        var bound = s;
        bound.value = h;
        const tail = if (i + 1 == stmts.len) (if (s.binding == null)
            try r.cps(s.value, k, fail)
        else
            // A block ending in let evaluates to the bound value.
            try r.cps(s.value, .{ .expr = try r.apply(k, try r.block(&.{bound})), .hole = n, .closed = false }, fail)) else blk: {
            const rest = try r.statements(stmts[i + 1 ..], k, fail);
            break :blk try r.cps(s.value, .{ .expr = try r.block(&.{ bound, .{ .loc = s.loc, .binding = null, .value = rest } }), .hole = n, .closed = false }, fail);
        };
        if (i == 0) return tail;
        const out = try r.a.alloc(m.Statement, i + 1);
        @memcpy(out[0..i], stmts[0..i]);
        out[i] = .{ .loc = s.loc, .binding = null, .value = tail };
        return r.block(out);
    }

    fn pure(e: *const Expr) bool {
        return switch (e.data) {
            .int, .float, .string, .name => true,
            else => false,
        };
    }

    // Evaluate arguments left to right. Before an argument that can leave,
    // bind every earlier effectful argument so it still runs first.
    fn arguments(r: *Rewrite, e: *const Expr, c: @FieldType(@FieldType(Expr, "data"), "call"), i: usize, done: []const *const Expr, k: K, fail: Fail) Error!*const Expr {
        const loc = e.loc;
        var last: usize = 0;
        for (c.args, 0..) |arg, j| if (r.has(arg)) {
            last = j;
        };
        const arg = c.args[i];
        const n, const h = try r.hole(arg.loc);
        if (i == last) {
            const args = try r.a.alloc(*const Expr, c.args.len);
            @memcpy(args[0..i], done);
            args[i] = h;
            @memcpy(args[i + 1 ..], c.args[i + 1 ..]);
            var copy = c;
            copy.args = args;
            return r.cps(arg, .{ .expr = try r.apply(k, try r.node(loc, .{ .call = copy })), .hole = n, .closed = false }, fail);
        }
        const next = try r.a.alloc(*const Expr, i + 1);
        @memcpy(next[0..i], done);
        if (!r.has(arg) and pure(arg)) {
            next[i] = arg;
            return r.arguments(e, c, i + 1, next, k, fail);
        }
        const t = try r.fresh("arg");
        next[i] = try r.ref(arg.loc, t);
        const rest = try r.arguments(e, c, i + 1, next, k, fail);
        return r.cps(arg, .{ .expr = try r.block(&.{
            .{ .loc = arg.loc, .binding = t, .value = h },
            .{ .loc = arg.loc, .binding = null, .value = rest },
        }), .hole = n, .closed = false }, fail);
    }
};
