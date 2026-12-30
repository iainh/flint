//! Elaborate selective imports and transparent aliases before checking source
//! contracts. Keep the parser's trees (and identifier slices) for the editor.
const std = @import("std");
const m = @import("model.zig");
const Str = m.Str;
const A = std.mem.Allocator;
const Error = error{ InvalidProgram, OutOfMemory };
const Expr = *const m.Expr;
const Ref = m.TypeRef;
const fmt = std.fmt.allocPrint;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn member(mod: *const m.Module, name: Str, is_type: bool) ?bool {
    for (mod.types) |t| {
        if (is_type) {
            if (eq(t.name, name)) return t.public;
        } else for (t.variants) |v| if (eq(v.name, name)) return t.public and !m.nativeHandle(mod.path, t.name);
    }
    if (!is_type) for (mod.functions) |f| if (eq(f.name, name)) return f.public;
    return null;
}

fn builtin(path: Str, name: Str, is_type: bool) ?bool {
    if (eq(path, "flint/io") and !is_type) {
        for ([_]Str{ "print", "println", "eprintln", "println_int", "read_line" }) |n| if (eq(name, n)) return true;
    }
    if (eq(path, "flint/task") and is_type and eq(name, "RuntimeFailure")) return true;
    return null;
}

const Name = struct { path: Str, name: Str };
const Scope = struct {
    mod: *const m.Module,
    types: std.StringHashMapUnmanaged(Name) = .empty,
    values: std.StringHashMapUnmanaged(Name) = .empty,
    aliases: bool = false,

    fn lookupType(s: *Scope, name: Str) ?Name {
        if (std.mem.findScalar(u8, name, '.')) |dot| {
            for (s.mod.imports) |imp| if (eq(imp.qualifier() orelse continue, name[0..dot]))
                return .{ .path = imp.name, .name = name[dot + 1 ..] };
            return null;
        }
        return s.types.get(name);
    }
};

pub fn resolve(a: A, d: *m.Diagnostic, modules: []const m.Module) Error![]const m.Module {
    var r = Resolver{ .a = a, .d = d };
    const scopes = try a.alloc(Scope, modules.len);
    for (modules, scopes) |*mod, *s| {
        s.* = .{ .mod = mod };
        for (mod.types) |t| if (t.alias != null) {
            s.aliases = true;
            break;
        };
        try r.index.put(a, mod.name, s);
    }
    // Install every import before expanding aliases in any module.
    for (scopes) |*s| {
        var qualifiers: std.StringHashMapUnmanaged(void) = .empty;
        for (s.mod.imports) |imp| {
            if (imp.qualifier()) |q| if ((try qualifiers.getOrPut(a, q)).found_existing)
                return d.fail(imp.loc, "duplicate import '{s}'", .{q});
            for (imp.members) |item| {
                if (std.mem.startsWith(u8, imp.name, "c/")) return d.fail(item.loc, "raw C imports must be qualified", .{});
                const target = r.index.get(imp.name);
                const visible = builtin(imp.name, item.name, item.is_type) orelse if (target) |t| member(t.mod, item.name, item.is_type) else null;
                const kind: Str = if (item.is_type) "type" else "declaration";
                if (visible == null) return d.fail(item.loc, "unknown {s} '{s}.{s}'", .{ kind, imp.name, item.name });
                if (!visible.?) return d.fail(item.loc, "private {s} '{s}.{s}'", .{ kind, imp.name, item.name });
                const names = if (item.is_type) &s.types else &s.values;
                const reserved: []const Str = if (item.is_type) &.{ "Int", "Bool", "Nil", "String", "Result", "List", "Array", "Key", "Dict", "Set", "Trie" } else &.{ "True", "False", "Nil", "Ok", "Error" };
                for (reserved) |n| if (eq(n, item.alias)) return d.fail(item.loc, "duplicate {s} '{s}'", .{ kind, item.alias });
                if (names.contains(item.alias) or member(s.mod, item.alias, item.is_type) != null)
                    return d.fail(item.loc, "duplicate {s} '{s}'", .{ kind, item.alias });
                try names.put(a, item.alias, .{ .path = imp.name, .name = item.name });
            }
        }
    }
    const out = try a.dupe(m.Module, modules);
    for (scopes, out) |*s, *mod| {
        if (!s.aliases and s.values.count() == 0 and s.types.count() == 0) {
            for (mod.imports) |imp| {
                if (imp.alias != null) break;
                if (r.index.get(imp.name)) |other| if (other.aliases) break;
            } else continue;
        }
        r.scope = s;
        const types = try a.dupe(m.TypeDecl, mod.types);
        mod.types = types;
        for (types) |*t| {
            if (t.alias) |ref| {
                t.alias = try r.expand(ref);
                for (t.params) |param| if (!uses(t.alias.?, param)) return d.fail(t.loc, "unused type parameter '{s}'", .{param});
            }
            const variants = try a.dupe(m.Variant, t.variants);
            t.variants = variants;
            for (variants) |*v| {
                const fields = try a.dupe(Ref, v.fields);
                v.fields = fields;
                for (fields) |*ref| ref.* = try r.expand(ref.*);
            }
        }
        const functions = try a.dupe(m.FnDecl, mod.functions);
        mod.functions = functions;
        for (functions) |*f| try r.function(f);
    }
    return out;
}

fn uses(ref: Ref, name: Str) bool {
    if (eq(ref.name, name)) return true;
    for (ref.args) |child| if (uses(child, name)) return true;
    return false;
}

const Sub = struct { decl: *const m.TypeDecl, args: []const Ref };
const Resolver = struct {
    a: A,
    d: *m.Diagnostic,
    index: std.StringHashMapUnmanaged(*Scope) = .empty,
    scope: *Scope = undefined,
    locals: std.ArrayList(Str) = .empty,
    active: std.ArrayList(*const m.TypeDecl) = .empty,
    depth: usize = 0,
    nodes: usize = 0,

    // Resolve arguments in the caller, but the RHS in its defining module.
    // Only nominal references survive expansion, with an unspellable absolute
    // path so even a transitive dependency cannot be captured at the use site.
    fn expand(r: *Resolver, ref: Ref) Error!Ref {
        r.nodes = 0;
        const out = try r.expandInner(r.scope, ref, null);
        // A repeated type parameter shares storage but later passes visit
        // every occurrence. Bound that expanded size as well as parser depth.
        r.nodes = 0;
        try r.checkSize(out, 0);
        return out;
    }

    fn checkSize(r: *Resolver, ref: Ref, depth: usize) Error!void {
        r.nodes += 1;
        if (depth >= 256 or r.nodes > 65536) return r.d.fail(ref.loc, "type alias expansion too deep", .{});
        for (ref.args) |arg| try r.checkSize(arg, depth + 1);
    }

    fn expandInner(r: *Resolver, s: *Scope, ref: Ref, sub: ?Sub) Error!Ref {
        r.nodes += 1;
        if (r.depth >= 256 or r.nodes > 65536) return r.d.fail(ref.loc, "type alias expansion too deep", .{});
        r.depth += 1;
        defer r.depth -= 1;
        if (sub) |binding| for (binding.decl.params, binding.args) |param, arg| {
            if (!eq(param, ref.name)) continue;
            if (ref.args.len != 0) return r.d.fail(ref.loc, "'{s}' takes no type arguments", .{param});
            return arg;
        };
        var out = ref;
        const args = try r.a.dupe(Ref, ref.args);
        out.args = args;
        for (args) |*arg| arg.* = try r.expandInner(s, arg.*, sub);
        const imported = s.lookupType(ref.name);
        const q = imported orelse Name{ .path = s.mod.name, .name = ref.name };
        const target = r.index.get(q.path) orelse return out;
        for (target.mod.types) |*decl| {
            if (!eq(decl.name, q.name)) continue;
            if (s != target and !decl.public) return r.d.fail(ref.loc, "private type '{s}'", .{ref.name});
            if (decl.alias) |rhs| {
                if (decl.params.len != args.len) return r.d.fail(ref.loc, "wrong number of type arguments for {s}: expected {d}, got {d}", .{ ref.name, decl.params.len, args.len });
                for (r.active.items) |prev| if (prev == decl) return r.d.fail(ref.loc, "cyclic type alias '{s}'", .{decl.name});
                try r.active.append(r.a, decl);
                defer _ = r.active.pop();
                var expanded = try r.expandInner(target, rhs, .{ .decl = decl, .args = args });
                expanded.loc = ref.loc;
                return expanded;
            }
            if (sub != null or imported != null) out.name = try fmt(r.a, "0:{s}.{s}", .{ q.path, q.name });
            return out;
        }
        if (imported != null) out.name = try fmt(r.a, "0:{s}.{s}", .{ q.path, q.name });
        return out;
    }

    fn function(r: *Resolver, f: anytype) Error!void {
        const base = r.locals.items.len;
        defer r.locals.shrinkRetainingCapacity(base);
        const params = try r.a.dupe(m.Param, f.params);
        f.params = params;
        for (params) |*p| {
            if (p.ty) |ref| p.ty = try r.expand(ref);
            try r.locals.append(r.a, p.name);
        }
        if (f.result) |ref| f.result = try r.expand(ref);
        f.body = try r.expr(f.body);
    }

    fn value(r: *Resolver, name: Str) !Str {
        const q = r.scope.values.get(name) orelse return name;
        for (r.locals.items) |n| if (eq(n, name)) return name;
        return fmt(r.a, "0:{s}.{s}", .{ q.path, q.name });
    }

    fn pattern(r: *Resolver, p: *m.Pattern) Error!void {
        switch (p.data) {
            .name => |*n| if (std.ascii.isUpper(n.*[0]) or std.mem.findScalar(u8, n.*, '.') != null) {
                n.* = try r.value(n.*);
            } else try r.locals.append(r.a, n.*),
            .constructor => |*k| {
                k.name = try r.value(k.name);
                const args = try r.a.dupe(m.Pattern, k.args);
                k.args = args;
                for (args) |*arg| try r.pattern(arg);
            },
            else => {},
        }
    }

    fn expr(r: *Resolver, e: Expr) Error!Expr {
        const base = r.locals.items.len;
        defer r.locals.shrinkRetainingCapacity(base);
        const out = try r.a.create(m.Expr);
        out.* = e.*;
        switch (out.data) {
            .int, .string => {},
            .name => |*n| n.* = try r.value(n.*),
            .call => |*k| {
                k.name = try r.value(k.name);
                const args = try r.a.dupe(Expr, k.args);
                k.args = args;
                for (args) |*arg| arg.* = try r.expr(arg.*);
            },
            .lambda => |*f| try r.function(f),
            .neg, .unsafe_block => |*x| x.* = try r.expr(x.*),
            .binary => |*x| {
                x.lhs = try r.expr(x.lhs);
                x.rhs = try r.expr(x.rhs);
            },
            .block => |*xs| {
                const stmts = try r.a.dupe(m.Statement, xs.*);
                xs.* = stmts;
                for (stmts) |*stmt| {
                    if (stmt.ty) |ref| stmt.ty = try r.expand(ref);
                    stmt.value = try r.expr(stmt.value);
                    if (stmt.binding) |n| try r.locals.append(r.a, n);
                }
            },
            .match => |*x| {
                x.value = try r.expr(x.value);
                const arms = try r.a.dupe(m.Arm, x.arms);
                for (arms, 0..) |*arm, i| {
                    try r.pattern(&arm.pattern);
                    arm.body = if (i > 0 and x.arms[i - 1].body == arm.body) arms[i - 1].body else try r.expr(arm.body);
                    r.locals.shrinkRetainingCapacity(base);
                }
                x.arms = arms;
            },
        }
        return out;
    }
};
