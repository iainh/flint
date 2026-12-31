//! Elaborate selective imports and transparent aliases before checking source
//! contracts. Keep the parser's trees (and identifier slices) for the editor.
const std = @import("std");
const m = @import("model.zig");
const diag = @import("diagnostics.zig");
const Str = m.Str;
const A = std.mem.Allocator;
const Error = error{ InvalidProgram, OutOfMemory };
const Expr = *const m.Expr;
const Ref = m.TypeRef;
const fmt = std.fmt.allocPrint;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn privateMemberHint(a: A, mod: *const m.Module, name: Str, is_type: bool) !Str {
    if (is_type) {
        return fmt(a, "'{s}' is private to module '{s}'. Mark it 'pub type' in '{s}' to export it.", .{ name, mod.name, mod.name });
    }
    for (mod.types) |t| {
        for (t.variants) |v| if (eq(v.name, name)) {
            if (t.public and (t.is_opaque or m.nativeHandle(mod.path, t.name))) {
                return fmt(a, "'{s}' is declared 'pub opaque type' in '{s}', so its constructors and fields cannot be used outside '{s}'.", .{ t.name, mod.name, mod.name });
            }
            return fmt(a, "'{s}' is private to module '{s}'. Mark it 'pub type' in '{s}' to export it.", .{ t.name, mod.name, mod.name });
        };
    }
    return fmt(a, "'{s}' is private to module '{s}'. Mark it 'pub' in '{s}' to export it.", .{ name, mod.name, mod.name });
}

fn suggestExportedMember(a: A, mod: *const m.Module, name: Str, is_type: bool) !Str {
    var best = diag.BestMatch.init(name);
    if (is_type) {
        for (mod.types) |t| if (t.public) best.consider(t.name);
    } else {
        for (mod.functions) |f| if (f.public) best.consider(f.name);
        for (mod.types) |t| if (t.constructorsPublic() and !m.nativeHandle(mod.path, t.name)) {
            for (t.variants) |v| best.consider(v.name);
        };
    }
    if (best.result()) |suggestion| {
        return fmt(a, "Did you mean '{s}'?", .{suggestion});
    }
    return "";
}

fn member(mod: *const m.Module, name: Str, is_type: bool) ?bool {
    for (mod.types) |t| {
        if (is_type) {
            if (eq(t.name, name)) return t.public;
        } else for (t.variants) |v| if (eq(v.name, name)) return t.constructorsPublic() and !m.nativeHandle(mod.path, t.name);
    }
    if (!is_type) for (mod.functions) |f| if (eq(f.name, name)) return f.public;
    return null;
}

// Opaque built-ins have no source declaration to look up in member().
fn collectionType(path: Str) ?Str {
    if (eq(path, "flint/dict")) return "Dict";
    if (eq(path, "flint/set")) return "Set";
    return null;
}

fn builtin(path: Str, name: Str, is_type: bool) ?bool {
    if (eq(path, "flint/io") and !is_type) {
        for ([_]Str{ "print", "println", "print_error", "println_error", "println_int", "read_line" }) |n| if (eq(name, n)) return true;
    }
    if (eq(path, "flint/task") and is_type and eq(name, "RuntimeFailure")) return true;
    if (is_type and eq(name, collectionType(path) orelse "")) return true;
    return null;
}

const Name = struct { path: Str, name: Str };
const Scope = struct {
    mod: *const m.Module,
    types: std.StringHashMapUnmanaged(Name) = .empty,
    values: std.StringHashMapUnmanaged(Name) = .empty,
    deprecated: std.StringHashMapUnmanaged(Str) = .empty,
    needs_resolution: bool = false,

    fn qualified(s: *Scope, name: Str) ?Name {
        const dot = std.mem.findScalar(u8, name, '.') orelse return null;
        for (s.mod.imports) |imp| if (eq(imp.qualifier() orelse continue, name[0..dot]))
            return .{ .path = imp.name, .name = name[dot + 1 ..] };
        return null;
    }
};

pub fn resolve(a: A, d: *m.Diagnostic, modules: []const m.Module) Error![]const m.Module {
    var r = Resolver{ .a = a, .d = d };
    const scopes = try a.alloc(Scope, modules.len);
    for (modules, scopes) |*mod, *s| {
        s.* = .{ .mod = mod };
        // Report once per source occurrence even when syntax or specializations are reused.
        for (mod.todos) |loc| try d.warnings.append(d.allocator, .{ .loc = loc, .width = 4, .message = "todo expression will crash if run" });
        for (mod.types) |t| {
            if (t.is_opaque and !t.public) return d.fail(t.loc, "opaque types must be public", .{});
            if (t.alias != null or t.deprecated != null) s.needs_resolution = true;
            for (t.variants) |v| {
                if (v.deprecated != null and t.deprecated != null) return d.fail(v.loc, "custom type already deprecated", .{});
                const msg = v.deprecated orelse t.deprecated orelse continue;
                s.needs_resolution = true;
                try s.deprecated.put(a, v.name, msg);
            }
        }
        for (mod.functions) |f| if (f.deprecated) |msg| {
            s.needs_resolution = true;
            try s.deprecated.put(a, f.name, msg);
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
                if (visible == null) {
                    const hint = if (target) |t| try suggestExportedMember(a, t.mod, item.name, item.is_type) else "";
                    return d.failWith(item.loc, "", hint, "unknown {s} '{s}.{s}'", .{ kind, imp.name, item.name });
                }
                if (!visible.?) {
                    const hint = if (target) |t| try privateMemberHint(a, t.mod, item.name, item.is_type) else "";
                    return d.failWith(item.loc, "", hint, "private {s} '{s}.{s}'", .{ kind, imp.name, item.name });
                }
                const names = if (item.is_type) &s.types else &s.values;
                const reserved: []const Str = if (item.is_type) &.{ "Int", "Float", "Bool", "Nil", "String", "Result", "List", "Array", "Dict", "Set", "Trie" } else &.{ "True", "False", "Nil", "Ok", "Error" };
                for (reserved) |n| {
                    if (!eq(n, item.alias)) continue;
                    if (item.is_type and eq(n, item.name) and eq(n, collectionType(imp.name) orelse "")) break;
                    return d.fail(item.loc, "duplicate {s} '{s}'", .{ kind, item.alias });
                }
                if (names.contains(item.alias) or member(s.mod, item.alias, item.is_type) != null)
                    return d.fail(item.loc, "duplicate {s} '{s}'", .{ kind, item.alias });
                try names.put(a, item.alias, .{ .path = imp.name, .name = item.name });
            }
        }
    }
    const out = try a.dupe(m.Module, modules);
    for (scopes, out) |*s, *mod| {
        if (!mod.named_args and !s.needs_resolution and s.values.count() == 0 and s.types.count() == 0) {
            for (mod.imports) |imp| {
                if (imp.alias != null or collectionType(imp.name) != null) break;
                if (r.index.get(imp.name)) |other| if (other.needs_resolution) break;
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
        const imported = s.types.get(ref.name) orelse s.qualified(ref.name) orelse if ((eq(ref.name, "BitArray") or eq(ref.name, "UtfCodepoint")) and member(s.mod, ref.name, true) == null)
            Name{ .path = "flint/bit_array", .name = ref.name }
        else
            null;
        const q = imported orelse Name{ .path = s.mod.name, .name = ref.name };
        if (imported != null and eq(q.name, collectionType(q.path) orelse "")) {
            out.name = q.name;
            return out;
        }
        const target = r.index.get(q.path) orelse return out;
        for (target.mod.types) |*decl| {
            if (!eq(decl.name, q.name)) continue;
            if (s != target and !decl.public) {
                const hint = try privateMemberHint(r.a, target.mod, q.name, true);
                return r.d.failWith(ref.loc, "", hint, "private type '{s}'", .{ref.name});
            }
            // The alias RHS is checked once at its declaration, not for each expansion.
            if (sub == null) if (decl.deprecated) |msg| try r.warn(ref.loc, ref.name, msg);
            if (decl.alias) |rhs| {
                if (decl.params.len != args.len) return r.d.fail(ref.loc, "wrong number of type arguments for {s}: expected {d}, got {d}", .{ ref.name, decl.params.len, args.len });
                for (r.active.items) |prev| if (prev == decl) return r.d.fail(ref.loc, "cyclic type alias '{s}'", .{decl.name});
                try r.active.append(r.a, decl);
                defer _ = r.active.pop();
                var expanded = try r.expandInner(target, rhs, .{ .decl = decl, .args = args });
                expanded.loc = ref.loc;
                expanded.label = ref.label;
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

    fn warn(r: *Resolver, loc: m.Loc, name: Str, msg: Str) !void {
        // Identifiers are ASCII. Mark only the member, not its qualifier.
        const prefix = if (std.mem.findScalarLast(u8, name, '.')) |i| i + 1 else 0;
        var at = loc;
        at.column += @intCast(prefix);
        try r.d.warnings.append(r.d.allocator, .{ .loc = at, .width = name.len - prefix, .deprecated = true, .message = try fmt(r.d.allocator, "'{s}' is deprecated: {s}", .{ name, msg }) });
    }

    fn value(r: *Resolver, loc: m.Loc, name: Str) !Str {
        const imported = r.scope.values.get(name);
        const q = imported orelse r.scope.qualified(name);
        const message = if (q) |item|
            if (r.index.get(item.path)) |target| target.deprecated.get(item.name) else null
        else
            r.scope.deprecated.get(name);
        if (imported == null and message == null) return name;
        for (r.locals.items) |n| if (eq(n, name)) return name;
        if (message) |msg| try r.warn(loc, name, msg);
        if (imported) |item| return fmt(r.a, "0:{s}.{s}", .{ item.path, item.name });
        return name;
    }

    // Normalize before contract checking so loan and callback checks see
    // the same parameter slots, and evaluation order, as specialization.
    fn slots(r: *Resolver, loc: m.Loc, name: Str, update: bool) Error![]const Str {
        var scope = r.scope;
        var local = name;
        if (std.mem.findScalar(u8, name, '.')) |dot| {
            const path = if (std.mem.startsWith(u8, name, "0:")) name[2..dot] else if (scope.qualified(name)) |q| q.path else {
                const alias = name[0..dot];
                const hint = try r.suggestAlias(alias);
                return r.d.failWith(loc, "", hint, "unknown module '{s}'", .{alias});
            };
            scope = r.index.get(path) orelse return r.d.fail(loc, "'{s}' has no labelled arguments", .{name});
            local = name[dot + 1 ..];
        } else for (r.locals.items) |n| if (eq(n, name)) return r.d.fail(loc, "local '{s}' has no labelled arguments", .{name});
        for (scope.mod.types) |t| for (t.variants) |v| {
            if (!eq(v.name, local)) continue;
            if (scope != r.scope and !t.constructorsPublic()) {
                const hint = try privateMemberHint(r.a, scope.mod, local, false);
                return r.d.failWith(loc, "", hint, "private declaration '{s}'", .{name});
            }
            const labels = try r.a.alloc(Str, v.fields.len);
            for (v.fields, labels) |field, *label| label.* = field.label;
            if (update and (labels.len == 0 or labels[labels.len - 1].len == 0)) break;
            return labels;
        };
        if (update) return r.d.fail(loc, "record update requires a constructor with labelled fields", .{});
        if (eq(name, "Ok") or eq(name, "Error")) return &.{""};
        if (eq(name, "True") or eq(name, "False") or eq(name, "Nil")) return &.{};
        for (scope.mod.functions) |f| if (eq(f.name, local)) {
            const labels = try r.a.alloc(Str, f.params.len);
            for (f.params, labels) |param, *label| label.* = param.label;
            return labels;
        };
        return r.d.failWith(loc, "", try r.suggestCallable(scope, name, local), "unknown name '{s}'", .{name});
    }

    fn suggestAlias(r: *Resolver, alias: Str) !Str {
        var proj_it = r.index.keyIterator();
        while (proj_it.next()) |mod_name| {
            if (eq(mod_name.*, r.scope.mod.name) or eq(mod_name.*, "flint/builtin")) continue;
            if (eq(diag.moduleBasename(mod_name.*), alias)) {
                return fmt(r.a, "Add 'import {s}' to use '{s}'.", .{ mod_name.*, alias });
            }
        }
        if (diag.stdModuleForAlias(alias)) |mod_name| {
            return fmt(r.a, "Add 'import {s}' to use '{s}'.", .{ mod_name, alias });
        }
        var best = diag.BestMatch.init(alias);
        for (r.scope.mod.imports) |imp| if (imp.qualifier()) |q| best.consider(q);
        var p_it = r.index.keyIterator();
        while (p_it.next()) |mod_name| {
            if (eq(mod_name.*, r.scope.mod.name) or eq(mod_name.*, "flint/builtin")) continue;
            best.consider(diag.moduleBasename(mod_name.*));
        }
        for (diag.std_modules) |mod_name| best.consider(diag.moduleBasename(mod_name));
        const suggestion = best.result() orelse return "";
        for (r.scope.mod.imports) |imp| if (imp.qualifier()) |q| if (eq(q, suggestion)) {
            return fmt(r.a, "Did you mean '{s}'?", .{suggestion});
        };
        var p2 = r.index.keyIterator();
        while (p2.next()) |mod_name| {
            if (eq(mod_name.*, r.scope.mod.name) or eq(mod_name.*, "flint/builtin")) continue;
            if (eq(diag.moduleBasename(mod_name.*), suggestion)) {
                return fmt(r.a, "Did you mean '{s}' (from 'import {s}')?", .{ suggestion, mod_name.* });
            }
        }
        if (diag.stdModuleForAlias(suggestion)) |mod_name| {
            return fmt(r.a, "Did you mean '{s}' (from 'import {s}')?", .{ suggestion, mod_name });
        }
        return fmt(r.a, "Did you mean '{s}'?", .{suggestion});
    }

    fn suggestCallable(r: *Resolver, scope: *Scope, raw_name: Str, local: Str) !Str {
        const dot = std.mem.findScalar(u8, raw_name, '.');
        if (dot) |d| {
            const prefix = if (std.mem.startsWith(u8, raw_name, "0:")) raw_name[2 .. d + 1] else raw_name[0 .. d + 1];
            var best = diag.BestMatch.init(local);
            for (scope.mod.functions) |f| if (scope == r.scope or f.public) best.consider(f.name);
            for (scope.mod.types) |t| if (scope == r.scope or (t.constructorsPublic() and !m.nativeHandle(scope.mod.path, t.name))) {
                for (t.variants) |v| best.consider(v.name);
            };
            if (best.result()) |suggestion| return fmt(r.a, "Did you mean '{s}{s}'?", .{ prefix, suggestion });
            return "";
        }
        var best = diag.BestMatch.init(local);
        for (r.locals.items) |n| best.consider(n);
        for (r.scope.mod.functions) |f| best.consider(f.name);
        for (r.scope.mod.types) |t| for (t.variants) |v| best.consider(v.name);
        var vit = r.scope.values.keyIterator();
        while (vit.next()) |k| best.consider(k.*);
        if (best.result()) |suggestion| return fmt(r.a, "Did you mean '{s}'?", .{suggestion});
        return "";
    }

    fn order(r: *Resolver, comptime T: type, loc: m.Loc, k: anytype) Error![]T {
        const update = T == Expr and k.labels.len != 0 and eq(k.labels[0], "..");
        const rest = T == m.Pattern and k.rest;
        if (!rest and k.labels.len == 0) return r.a.dupe(T, k.args);
        const labels = try r.slots(loc, k.name, update);
        // A fully supplied call consumes its own labels. The pipe input
        // belongs to the returned function, not to a labelled slot.
        const returned = T == Expr and k.piped and k.args.len == labels.len + 1;
        const skip: usize = @intFromBool(update or returned);
        const result = try r.a.alloc(T, labels.len + skip);
        const used = try r.a.alloc(bool, labels.len);
        @memset(used, false);
        if (skip != 0) result[0] = k.args[0];
        // Gleam reserves named slots first. Positional values, including
        // a pipe input or use callback, fill the remaining slots in order.
        for (k.labels[skip..], skip..) |label, i| {
            if (label.len == 0 or eq(label, "|>")) continue;
            const slot = for (labels, 0..) |n, j| {
                if (eq(n, label)) break j;
            } else {
                var best = diag.BestMatch.init(label);
                for (labels) |n| if (n.len != 0) best.consider(n);
                const hint = if (best.result()) |suggestion| try fmt(r.a, "Did you mean '{s}:'?", .{suggestion}) else "";
                return r.d.failWith(k.args[i].loc, "", hint, "unknown label '{s}' for '{s}'", .{ label, k.name });
            };
            if (used[slot]) return r.d.fail(k.args[i].loc, "duplicate label '{s}'", .{label});
            used[slot] = true;
            result[slot + skip] = k.args[i];
        }
        var next: usize = 0;
        for (k.args[skip..], skip..) |arg, i| {
            if (k.labels.len != 0 and k.labels[i].len != 0 and !eq(k.labels[i], "|>")) continue;
            if (update) return r.d.fail(loc, "record updates require labelled fields", .{});
            while (next < used.len and used[next]) next += 1;
            if (next == used.len) return r.d.fail(loc, "too many arguments for '{s}'", .{k.name});
            used[next] = true;
            result[next + skip] = arg;
        }
        // Gleam permits a redundant spread on purely positional variants,
        // including constructors with no fields.
        if (rest and k.args.len == labels.len) for (labels) |label| {
            if (label.len != 0) return r.d.fail(loc, "rest pattern must omit a field", .{});
        };
        for (used, 0..) |present, i| {
            if (present) continue;
            if (!rest and !update) return r.d.fail(loc, "missing argument '{s}' for '{s}'", .{ labels[i], k.name });
            if (T == m.Pattern) {
                result[i] = .{ .loc = loc, .data = .{ .name = "_" } };
            } else {
                const inherited = try r.a.create(m.Expr);
                inherited.* = .{ .loc = loc, .data = .{ .name = "inherit$" } };
                result[i + skip] = inherited;
            }
        }
        k.labels = if (update) &.{".."} else &.{};
        if (T == m.Pattern) k.rest = false;
        return result;
    }

    fn pattern(r: *Resolver, p: *m.Pattern) Error!void {
        switch (p.data) {
            .name => |*n| if (std.ascii.isUpper(n.*[0]) or std.mem.findScalar(u8, n.*, '.') != null) {
                n.* = try r.value(p.loc, n.*);
            } else try r.locals.append(r.a, n.*),
            .constructor => |*k| {
                if (k.bit_size) |size| k.bit_size = try r.expr(size);
                k.name = try r.value(p.loc, k.name);
                const rest = k.rest;
                const args = try r.order(m.Pattern, p.loc, k);
                if (rest and (eq(k.name, "True") or eq(k.name, "False") or eq(k.name, "Nil"))) {
                    p.data = .{ .name = k.name };
                    return;
                }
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
        if (e.data == .name or e.data == .call) {
            const name = if (e.data == .name) e.data.name else e.data.call.name;
            if (std.mem.findScalar(u8, name, '.')) |dot| {
                const prefix = name[0..dot];
                const local = for (r.locals.items) |n| {
                    if (eq(n, prefix)) break true;
                } else false;
                if (local or r.scope.qualified(name) == null and (r.scope.values.contains(prefix) or member(r.scope.mod, prefix, false) != null)) {
                    const receiver = try r.a.create(m.Expr);
                    receiver.* = .{ .loc = e.loc, .data = .{ .name = try r.value(e.loc, prefix) } };
                    const access = try r.a.create(m.Expr);
                    access.* = .{ .loc = e.loc, .data = .{ .call = .{ .name = try fmt(r.a, "access${s}", .{name[dot + 1 ..]}), .args = try r.a.dupe(Expr, &.{receiver}) } } };
                    if (e.data == .name) return access;
                    out.data.call.name = "0field";
                    const body = try r.expr(out);
                    const block = try r.a.create(m.Expr);
                    block.* = .{ .loc = e.loc, .data = .{ .block = try r.a.dupe(m.Statement, &.{
                        .{ .loc = e.loc, .binding = "0field", .value = access },
                        .{ .loc = e.loc, .binding = null, .value = body },
                    }) } };
                    return block;
                }
            }
        }
        switch (out.data) {
            .int, .float, .string => {},
            .name => |*n| n.* = try r.value(e.loc, n.*),
            .call => |*k| {
                k.name = try r.value(e.loc, k.name);
                const args = try r.order(Expr, e.loc, k);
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
