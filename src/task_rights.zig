//! DESIGN §17, ROADMAP 0.7: check lexical task rights before specialization
//! turns captures into fields. The task module signatures enforce result types.
const std = @import("std");
const m = @import("model.zig");
const Str = m.Str;
const Error = error{ InvalidProgram, OutOfMemory };

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

pub fn check(a: std.mem.Allocator, d: *m.Diagnostic, modules: []const m.Module) !void {
    var c: Check = .{ .a = a, .d = d };
    defer c.rights.deinit(a);
    for (modules) |mod| {
        // Only the embedded wrappers may forward a Scope to actor_launch.
        if (eq(mod.name, "flint/task") or eq(mod.name, "flint/actor") or eq(mod.name, "flint/supervisor")) {
            const path: Str = if (eq(mod.name, "flint/task")) "<flint/task>" else if (eq(mod.name, "flint/actor")) "<flint/actor>" else "<flint/supervisor>";
            if (!eq(mod.path, path)) return d.fail(.{ .path = mod.path, .line = 1, .column = 1 }, "{s} is compiler-owned", .{mod.name});
            continue;
        }
        c.imports = mod.imports;

        for (mod.types) |ty| {
            if (ty.alias) |ref| try c.annotation(ref);
            for (ty.variants) |variant| for (variant.fields) |field| try c.annotation(field);
        }
        for (mod.functions) |f| {
            for (f.params) |p| if (p.ty) |ty| try c.annotation(ty);
            if (f.result) |ty| try c.annotation(ty);
            try c.expr(f.body);
        }
    }
}

const Right = struct {
    name: Str,
    loc: m.Loc,
    state: enum { scope, child, live, taken },
    consumed_at: ?m.Loc = null,
};

const Check = struct {
    a: std.mem.Allocator,
    d: *m.Diagnostic,
    imports: []const m.Import = &.{},
    rights: std.ArrayList(Right) = .empty,
    // Earlier entries are visible for diagnostics but belong to outer bodies.
    boundary: usize = 0,

    fn originLabel(c: *Check, r: Right) Error!m.SecondaryLabel {
        const msg = if (r.state == .scope)
            try std.fmt.allocPrint(c.d.allocator, "task scope '{s}' was introduced here", .{r.name})
        else if (r.state == .child)
            try std.fmt.allocPrint(c.d.allocator, "child scope '{s}' was introduced here", .{r.name})
        else
            try std.fmt.allocPrint(c.d.allocator, "task handle '{s}' was started here", .{r.name});
        return .{ .loc = r.loc, .message = msg };
    }

    fn setOriginLabel(c: *Check, r: Right) Error!void {
        const lbl = try c.originLabel(r);
        try c.d.setLabels(&.{lbl});
    }

    fn task(c: *Check, name: Str, member: Str) bool {
        return c.operation("flint/task", name, member);
    }

    fn operation(c: *Check, comptime module: Str, name: Str, member: Str) bool {
        const dot = std.mem.findScalar(u8, name, '.') orelse return false;
        if (!eq(name[dot + 1 ..], member)) return false;
        if (eq(name[0..dot], "0:" ++ module)) return true;
        for (c.imports) |imp| if (eq(imp.name, module) and eq(imp.qualifier() orelse continue, name[0..dot])) return true;
        return false;
    }

    fn supervisor(c: *Check, name: Str, member: Str) bool {
        return c.operation("flint/supervisor", name, member);
    }

    fn annotation(c: *Check, ty: m.TypeRef) Error!void {
        if (c.task(ty.name, "Scope") or c.task(ty.name, "Handle"))
            return c.d.fail(ty.loc, "'{s}' is confined to the task.scope body", .{ty.name});
        if (c.supervisor(ty.name, "ChildScope"))
            return c.d.fail(ty.loc, "'{s}' is confined to its start callback", .{ty.name});
        for (ty.args) |arg| try c.annotation(arg);
    }

    fn find(c: *Check, name: Str) ?usize {
        for (c.rights.items, 0..) |r, i| if (eq(r.name, name)) return i;
        return null;
    }

    fn binding(c: *Check, loc: m.Loc, name: Str) Error!void {
        if (c.find(name)) |i| {
            try c.setOriginLabel(c.rights.items[i]);
            return c.d.fail(loc, "cannot shadow task right '{s}'", .{name});
        }
    }

    const Launcher = struct { name: Str, arity: usize };
    fn nativeLauncher(c: *Check, name: Str) ?Launcher {
        if (c.operation("flint/actor", name, "start_native")) return .{ .name = "actor.start_native", .arity = 4 };
        if (c.operation("flint/actor", name, "start_native_with_wake")) return .{ .name = "actor.start_native_with_wake", .arity = 5 };
        return null;
    }

    fn ordinary(c: *Check, loc: m.Loc, name: Str) Error!void {
        if (c.task(name, "RawScope") or c.task(name, "RawHandle"))
            return c.d.fail(loc, "opaque task constructor '{s}' is private", .{name});
        if (c.task(name, "scope") or c.task(name, "start") or c.task(name, "await") or c.task(name, "discard") or
            c.operation("flint/actor", name, "start") or c.operation("flint/actor", name, "start_server") or
            c.nativeLauncher(name) != null or
            c.supervisor(name, "start") or c.supervisor(name, "start_factory") or
            c.supervisor(name, "start_child_receiver") or c.supervisor(name, "start_child_server") or
            c.supervisor(name, "start_child_native"))
            return c.d.fail(loc, "'{s}' must be called directly", .{name});
        if (c.find(name)) |i| {
            try c.setOriginLabel(c.rights.items[i]);
            if (i < c.boundary) return c.d.fail(loc, "cannot capture task right '{s}'", .{name});
            return c.d.fail(loc, "task right '{s}' cannot escape or be aliased; use it directly in task.start, actor.start, task.await or task.discard", .{name});
        }
    }

    fn pattern(c: *Check, p: m.Pattern) Error!void {
        switch (p.data) {
            .name => |name| {
                try c.binding(p.loc, name);
                try c.ordinary(p.loc, name);
            },
            .constructor => |k| {
                if (k.bit_size) |size| try c.expr(size);
                try c.ordinary(p.loc, k.name);
                for (k.args) |arg| try c.pattern(arg);
            },
            .int, .float, .string => {},
        }
    }

    // A task.scope body receives a Scope. A supervisor start callback
    // receives a ChildScope as its first parameter; a factory template
    // also receives an ordinary argument.
    const Owner = enum { none, scope, child };

    fn callback(c: *Check, e: *const m.Expr, owner: Owner) Error!void {
        const prev = c.boundary;
        c.boundary = c.rights.items.len;
        defer {
            c.rights.shrinkRetainingCapacity(c.boundary);
            c.boundary = prev;
        }
        const l = e.data.lambda;
        for (l.params, 0..) |p, i| {
            try c.binding(p.loc, p.name);
            const right = i == 0 and owner != .none;
            if (p.ty) |ty| {
                const allowed = right and ty.args.len == 0 and
                    (if (owner == .scope) c.task(ty.name, "Scope") else c.supervisor(ty.name, "ChildScope"));
                if (!allowed) try c.annotation(ty);
            }
            if (right and !eq(p.name, "_"))
                try c.rights.append(c.a, .{ .name = p.name, .loc = p.loc, .state = if (owner == .scope) .scope else .child });
        }
        if (l.result) |ty| try c.annotation(ty);
        try c.expr(l.body);
    }

    fn useRight(c: *Check, arg: *const m.Expr, launcher: ?Str) Error!void {
        return c.useOwner(arg, launcher, .scope);
    }

    fn useOwner(c: *Check, arg: *const m.Expr, launcher: ?Str, want: @FieldType(Right, "state")) Error!void {
        if (arg.data == .name) {
            const name = arg.data.name;
            if (c.find(name)) |i| {
                const r = &c.rights.items[i];
                if (i < c.boundary) {
                    try c.setOriginLabel(r.*);
                    return c.d.fail(arg.loc, "cannot capture task right '{s}'", .{name});
                }
                if (launcher != null and r.state == want) return;
                if (launcher == null and r.state != .scope and r.state != .child) {
                    if (r.state == .taken) {
                        const first = try c.originLabel(r.*);
                        if (r.consumed_at) |prev| {
                            const second_msg = try std.fmt.allocPrint(c.d.allocator, "'{s}' was already consumed here", .{name});
                            try c.d.setLabels(&.{ first, .{ .loc = prev, .message = second_msg } });
                        } else try c.d.setLabels(&.{first});
                        return c.d.fail(arg.loc, "task handle '{s}' was already consumed", .{name});
                    }
                    r.state = .taken;
                    r.consumed_at = arg.loc;
                    return;
                }
            }
        }
        if (launcher) |name| {
            if (want == .child) return c.d.fail(arg.loc, "{s} requires the ChildScope parameter of its start callback", .{name});
            return c.d.fail(arg.loc, "{s} requires the owning task.scope parameter", .{name});
        }
        return c.d.fail(arg.loc, "expected a handle bound directly by let from task.start", .{});
    }

    // A direct start callback receives a ChildScope right. Any other
    // argument is checked as an ordinary expression.
    fn starter(c: *Check, arg: *const m.Expr, child: bool) Error!void {
        if (child and arg.data == .lambda and arg.data.lambda.params.len >= 1) return c.callback(arg, .child);
        return c.expr(arg);
    }

    fn block(c: *Check, stmts: []const m.Statement) Error!void {
        const base = c.rights.items.len;
        defer c.rights.shrinkRetainingCapacity(base);
        for (stmts) |s| {
            if (s.ty) |ty| try c.annotation(ty);
            if (s.binding) |name| try c.binding(s.loc, name);
            const e = s.value;
            if (e.data == .call and c.task(e.data.call.name, "start")) {
                const args = e.data.call.args;
                if (s.binding == null or eq(s.binding.?, "_") or args.len != 2 or args[1].data != .lambda or args[1].data.lambda.params.len != 0)
                    return c.d.fail(e.loc, "expected let handle = task.start(scope, fn() {{ ... }})", .{});
                try c.useRight(args[0], "task.start");
                try c.callback(args[1], .none);
                try c.rights.append(c.a, .{ .name = s.binding.?, .loc = s.loc, .state = .live });
            } else try c.expr(e);
        }
        for (c.rights.items[base..]) |r| if (r.state == .live) {
            if (stmts.len > 0) {
                const end_loc = stmts[stmts.len - 1].value.loc;
                if (end_loc.line != r.loc.line or end_loc.column != r.loc.column) {
                    const exit_msg = try std.fmt.allocPrint(c.d.allocator, "block exits here without awaiting or discarding '{s}'", .{r.name});
                    try c.d.setLabels(&.{.{ .loc = end_loc, .message = exit_msg }});
                }
            }
            return c.d.fail(r.loc, "unused task handle '{s}'; await or discard it on every path", .{r.name});
        };
    }

    fn expr(c: *Check, e: *const m.Expr) Error!void {
        switch (e.data) {
            .int, .float, .string => {},
            .name => |name| try c.ordinary(e.loc, name),
            .neg, .unsafe_block => |inner| try c.expr(inner),
            .binary => |b| {
                try c.expr(b.lhs);
                try c.expr(b.rhs);
            },
            .lambda => try c.callback(e, .none),
            .block => |stmts| try c.block(stmts),
            .call => |call| {
                const args = call.args;
                if (c.task(call.name, "scope")) {
                    if (args.len != 1 or args[0].data != .lambda or args[0].data.lambda.params.len != 1)
                        return c.d.fail(e.loc, "task.scope requires a direct fn(scope) callback", .{});
                    return c.callback(args[0], .scope);
                }
                if (c.task(call.name, "await") or c.task(call.name, "discard")) {
                    if (args.len != 1) return c.d.fail(e.loc, "'{s}' expects one task handle", .{call.name});
                    return c.useRight(args[0], null);
                }
                const server = c.operation("flint/actor", call.name, "start_server");
                if (server or c.operation("flint/actor", call.name, "start")) {
                    const launcher: Str = if (server) "actor.start_server" else "actor.start";
                    if (args.len != 2) return c.d.fail(e.loc, "expected {s}(builder, in: scope)", .{launcher});
                    try c.expr(args[0]);
                    return c.useRight(args[1], launcher);
                }
                // The scope is the last argument once labels are resolved.
                if (c.nativeLauncher(call.name)) |launcher| {
                    if (args.len != launcher.arity) return c.d.fail(e.loc, "expected {s}(..., in: scope)", .{launcher.name});
                    for (args[0 .. args.len - 1]) |arg| try c.expr(arg);
                    return c.useRight(args[args.len - 1], launcher.name);
                }
                if (c.supervisor(call.name, "start") or c.supervisor(call.name, "start_factory")) {
                    const factory = c.supervisor(call.name, "start_factory");
                    const launcher: Str = if (factory) "supervisor.start_factory" else "supervisor.start";
                    if (args.len != @as(usize, if (factory) 3 else 2)) return c.d.fail(e.loc, "expected {s}(..., in: scope)", .{launcher});
                    for (args[0 .. args.len - 1]) |arg| try c.starter(arg, factory);
                    return c.useRight(args[args.len - 1], launcher);
                }
                const child_server = c.supervisor(call.name, "start_child_server");
                if (child_server or c.supervisor(call.name, "start_child_receiver")) {
                    const launcher: Str = if (child_server) "supervisor.start_child_server" else "supervisor.start_child_receiver";
                    if (args.len != 2) return c.d.fail(e.loc, "expected {s}(builder, in: scope)", .{launcher});
                    try c.expr(args[0]);
                    return c.useOwner(args[1], launcher, .child);
                }
                if (c.supervisor(call.name, "start_child_native")) {
                    if (args.len != 4) return c.d.fail(e.loc, "expected supervisor.start_child_native(..., in: scope)", .{});
                    for (args[0..3]) |arg| try c.expr(arg);
                    return c.useOwner(args[3], "supervisor.start_child_native", .child);
                }
                if (c.supervisor(call.name, "worker") or c.supervisor(call.name, "named_worker")) {
                    for (args) |arg| try c.starter(arg, true);
                    return;
                }
                if (c.task(call.name, "start")) return c.d.fail(e.loc, "bind task.start directly with let", .{});
                try c.ordinary(e.loc, call.name);
                for (args) |arg| try c.expr(arg);
            },
            .match => |x| {
                try c.expr(x.value);
                // DESIGN §17: Error is a normal exit too. All arms start after
                // the scrutinee and must leave the same rights for the suffix.
                const before = try c.a.dupe(Right, c.rights.items);
                defer c.a.free(before);
                var after: []Right = &.{};
                defer c.a.free(after);
                for (x.arms, 0..) |arm, i| {
                    if (i != 0) @memcpy(c.rights.items, before);
                    try c.pattern(arm.pattern);
                    try c.expr(arm.body);
                    if (i == 0) {
                        after = try c.a.dupe(Right, c.rights.items);
                    } else for (after, c.rights.items) |r, actual| {
                        if (r.state != actual.state) {
                            const origin = try c.originLabel(r);
                            const drop_loc = if (actual.state == .live) arm.body.loc else x.arms[0].body.loc;
                            const consumed = if (r.state == .taken) r.consumed_at else actual.consumed_at;
                            if (consumed) |prev| {
                                const msg = try std.fmt.allocPrint(c.d.allocator, "'{s}' was consumed in another case arm here", .{r.name});
                                try c.d.setLabels(&.{ origin, .{ .loc = prev, .message = msg } });
                            } else try c.d.setLabels(&.{origin});
                            return c.d.fail(drop_loc, "task handle '{s}' must be awaited or discarded on every path", .{r.name});
                        }
                    }
                }
            },
        }
    }
};

fn expectRights(source: Str, diagnostic: ?Str) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: m.Diagnostic = .{ .allocator = a };
    errdefer std.debug.print("{s}\n{s}\n", .{ source, d.message });
    const mod = try @import("parser.zig").parse(a, &d, "main", "main.fl", source);
    const result = check(std.testing.allocator, &d, &.{mod});
    if (diagnostic) |msg| {
        try std.testing.expectError(error.InvalidProgram, result);
        try std.testing.expect(std.mem.find(u8, d.message, msg) != null);
    } else try result;
}

test "use, pipes and direct callbacks consume handles on each normal path" {
    try expectRights(
        \\import flint/task
        \\fn run() {
        \\  use s <- task.scope()
        \\  let first = task.start(s, fn() { 42 })
        \\  let second = s |> task.start(fn() { 1 })
        \\  case task.await(first) {
        \\    Ok(_) -> second |> task.await
        \\    Error(e) -> { task.discard(second) Error(e) }
        \\  }
        \\}
    , null);
    try expectRights(
        \\import flint/task
        \\fn run(x) {
        \\  task.scope(fn(s: task.Scope) {
        \\    let h = task.start(s, fn() {
        \\      let result = task.scope(fn(inner) {
        \\        let child = task.start(inner, fn() { x })
        \\        task.await(child)
        \\      })
        \\      case result { Ok(n) -> n Error(_) -> 0 }
        \\    })
        \\    task.await(h)
        \\  })
        \\}
    , null);
    try expectRights("import local/task fn f() { let run = task.start run(0) }", null);
}

test "a live handle cannot escape, be shadowed, cross a callback or be consumed twice" {
    const prefix = "import flint/task fn f() { use s <- task.scope() let h = task.start(s, fn() { 1 }) ";
    inline for ([_][2]Str{
        .{ "Ok(0)", "unused task handle 'h'" },
        .{ "task.discard(h) task.await(h)", "already consumed" },
        .{ "case x { Ok(_) -> task.await(h) Error(e) -> Error(e) }", "every path" },
        .{ "case x { True -> task.await(h) False -> task.await(h) } task.discard(h)", "already consumed" },
        .{ "let alias = h task.await(alias)", "cannot escape" },
        .{ "let t = s task.await(h)", "cannot escape" },
        .{ "Ok(h)", "cannot escape" },
        .{ "let h = 0 task.await(h)", "cannot shadow" },
        .{ "case x { Ok(h) -> task.await(h) }", "cannot shadow" },
        .{ "fn(s) { 1 } task.await(h)", "cannot shadow" },
        .{ "use x <- result.try(y) task.await(h)", "cannot capture" },
        .{ "let k = task.start(s, fn() { task.discard(h) 1 }) task.await(k)", "cannot capture" },
        .{ "use inner <- task.scope() let k = task.start(s, fn() { 0 }) task.await(k)", "cannot capture" },
    }) |case| try expectRights(prefix ++ case[0] ++ " }", case[1]);
}

test "only direct task operations can introduce scope and handle rights" {
    inline for ([_][2]Str{
        .{ "fn f(h: task.Handle) { task.await(h) }", "confined" },
        .{ "type Box { Box(List(task.Scope)) }", "confined" },
        .{ "fn f() { task.RawHandle(1) }", "private" },
        .{ "fn f() { let start = task.start start(s, work) }", "called directly" },
        .{ "fn f() { task.scope(body) }", "direct fn" },
        .{ "fn f() { let h = task.start(fake, fn() { 1 }) task.await(h) }", "owning" },
        .{ "fn f() { use s <- task.scope() let _ = task.start(s, fn() { 1 }) Ok(0) }", "let handle" },
        .{ "fn f() { task.await(fake) }", "handle bound directly" },
    }) |case| try expectRights("import flint/task " ++ case[0], case[1]);
}
