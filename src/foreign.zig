//! DESIGN §§3, 13: the importer understands C types. This boundary decides
//! which of those types have a Flint representation and who may call them.
const std = @import("std");
const m = @import("model.zig");
const c = @import("cimport.zig");
const parse = @import("parser.zig").parse;
const Str = m.Str;
const A = std.mem.Allocator;
const eq = std.mem.eql;

fn scalar(d: *m.Diagnostic, loc: m.Loc, ty: c.Scalar) !m.TypeRef {
    return .{ .loc = loc, .name = switch (ty) {
        .void => "Nil",
        .boolean => "Bool",
        .i8, .i16, .i32, .i64, .u8, .u16, .u32 => "Int",
        else => return d.fail(loc, "unsupported C type '{s}' in scalar import", .{@tagName(ty)}),
    } };
}

const Import = struct {
    lib: c.Library,
    decls: std.ArrayList(m.FnDecl) = .empty,
    adapters: std.Io.Writer.Allocating,

    // Emit only referenced functions. Importing sqlite3.h must not introduce
    // link dependencies on every optional extension in the header. Let Clang
    // apply the prototype's integer conversions (notably signed int returns).
    // Parameters share the adapters' fl_ prefix, so they don't shadow a C
    // function named p0. A parenthesized callee calls the function even if
    // the header also defines a function-like macro (C17 §7.1.4p1).
    fn require(self: *Import, a: A, d: *m.Diagnostic, loc: m.Loc, name: Str) !Str {
        // Both specialization and sema recognize uppercase constructors.
        // Like 0spec, a leading digit cannot collide with a source identifier.
        const internal = if (std.ascii.isUpper(name[0])) try std.mem.concat(a, u8, &.{ "0", name }) else name;
        for (self.decls.items) |f| if (eq(u8, f.name, internal)) return f.name;
        for (self.lib.functions) |f| {
            if (!eq(u8, f.name, name)) continue;
            const result = try scalar(d, loc, f.result);
            const params = try a.alloc(m.Param, f.params.len);
            const w = &self.adapters.writer;
            try w.print("__INT64_TYPE__ fl_c_{x}_{s}(", .{ self.lib.name, internal });
            for (params, f.params, 0..) |*param, ty, i| {
                const key = try std.fmt.allocPrint(a, "fl_p{d}", .{i});
                param.* = .{ .name = key, .loc = f.loc, .ty = try scalar(d, loc, ty) };
                if (i != 0) try w.writeAll(", ");
                try w.print("__INT64_TYPE__ {s}", .{key});
            }
            if (params.len == 0) try w.writeAll("void");
            try w.writeAll(") { ");
            if (f.result != .void) try w.writeAll("return ");
            try w.print("({s})(", .{name});
            for (params, f.params, 0..) |param, ty, i| {
                if (i != 0) try w.writeAll(", ");
                // Raw calls use C's explicit narrowing conversions. Do not
                // accidentally pass an int64_t to a narrower builtin. Use
                // predefined types: <stdint.h> would be one more header that
                // only the adapter compile searches for (DESIGN §13).
                const cast: Str = switch (ty) {
                    .i8 => "__INT8_TYPE__",
                    .u8 => "__UINT8_TYPE__",
                    .i16 => "__INT16_TYPE__",
                    .u16 => "__UINT16_TYPE__",
                    .i32 => "__INT32_TYPE__",
                    .u32 => "__UINT32_TYPE__",
                    .i64 => "__INT64_TYPE__",
                    .boolean => "_Bool",
                    else => unreachable, // scalar rejected unsupported parameters.
                };
                try w.print("({s}){s}", .{ cast, param.name });
            }
            try w.writeAll(");");
            if (f.result == .void) try w.writeAll(" return 0;");
            try w.writeAll(" }\n");
            const body = try a.create(m.Expr);
            body.* = .{ .loc = f.loc, .data = .{ .block = &.{} } };
            try self.decls.append(a, .{ .loc = f.loc, .name = internal, .params = params, .result = result, .body = body, .public = true, .native_only = true, .no_suspend = true });
            return internal;
        }
        return d.fail(loc, "unknown C function '{s}'", .{name});
    }
};

const Boundary = struct {
    a: A,
    d: *m.Diagnostic,
    imports: std.StringHashMapUnmanaged(*Import) = .empty,

    // Never mutate the session's parsed nodes: the next editor request may
    // resolve the very same call against a different manifest or header.
    fn lower(b: *Boundary, e: *const m.Expr, allowed: bool) anyerror!*const m.Expr {
        const out = try b.a.create(m.Expr);
        out.* = e.*;
        switch (out.data) {
            .unsafe_block => |block| return b.lower(block, true),
            .name, .call => {
                const name = if (e.data == .call) e.data.call.name else e.data.name;
                if (std.mem.findScalar(u8, name, '.')) |dot| if (b.imports.get(name[0..dot])) |lib| {
                    if (!allowed or e.data != .call) return b.d.fail(e.loc, "raw C function '{s}' requires a direct call in unsafe {{ ... }}", .{name});
                    const internal = try lib.require(b.a, b.d, e.loc, name[dot + 1 ..]);
                    out.data.call.name = try std.mem.concat(b.a, u8, &.{ name[0 .. dot + 1], internal });
                };
                if (e.data == .call) {
                    const args = try b.a.dupe(*const m.Expr, e.data.call.args);
                    for (args) |*arg| arg.* = try b.lower(arg.*, allowed);
                    out.data.call.args = args;
                }
            },
            .lambda => |*x| x.body = try b.lower(x.body, false),
            .neg => |*x| x.* = try b.lower(x.*, allowed),
            .binary => |*x| {
                x.lhs = try b.lower(x.lhs, allowed);
                x.rhs = try b.lower(x.rhs, allowed);
            },
            .block => |*x| {
                const stmts = try b.a.dupe(m.Statement, x.*);
                for (stmts) |*s| s.value = try b.lower(s.value, allowed);
                x.* = stmts;
            },
            .match => |*x| {
                x.value = try b.lower(x.value, allowed);
                const arms = try b.a.dupe(m.Arm, x.arms);
                for (arms) |*arm| {
                    arm.pattern = try b.pattern(arm.pattern, allowed);
                    arm.body = try b.lower(arm.body, allowed);
                }
                x.arms = arms;
            },
            .int, .float, .string => return e,
        }
        return out;
    }

    // Bit array segment sizes are expressions too: <<x:size(lib.f)>>.
    fn pattern(b: *Boundary, p: m.Pattern, allowed: bool) anyerror!m.Pattern {
        if (p.data != .constructor) return p;
        var out = p;
        const k = &out.data.constructor;
        const args = try b.a.dupe(m.Pattern, k.args);
        for (args) |*arg| arg.* = try b.pattern(arg.*, allowed);
        k.args = args;
        if (k.bit_size) |size| k.bit_size = try b.lower(size, allowed);
        return out;
    }
};

pub fn runtimeObject(comptime name: Str, target: @import("target.zig").Target) Str {
    return switch (target) {
        .x86_64_linux_gnu, .aarch64_linux_gnu => @embedFile("runtime-" ++ name ++ ".o"),
        .aarch64_linux_musl => @embedFile("runtime-aarch64-" ++ name ++ ".o"),
    };
}

pub const Bindings = struct {
    modules: []const m.Module,
    imports: []Import,
    sqlite: bool,
    raylib: bool,
    tasks: bool,
    lookup: bool,

    fn recipe(self: Bindings, name: Str) ?*const c.Library {
        for (self.imports) |*imp| if (eq(u8, imp.lib.name, name)) return &imp.lib;
        return null;
    }

    // cc compiles each legacy adapter, the only C that may read project
    // headers. In the final command, -I. would also let ./string.h replace
    // libc's for sqlite.c, raylib.c and owner.c. A C recipe compiles its
    // adapter and built-in consumers with its own arguments instead.
    pub fn sources(self: Bindings, a: A, io: std.Io, stage: Str, argv: *std.ArrayList(Str), target: @import("target.zig").Target, cc: []const Str, link_ns: *i96) !u64 {
        const cwd = std.Io.Dir.cwd();
        var runtime_bytes: u64 = 0;
        inline for (m.runtime_modules) |name| {
            for (self.modules) |mod| {
                if (!eq(u8, mod.path, "<flint/" ++ name ++ ">")) continue;
                const bytes = runtimeObject(name, target);
                const path = try std.fs.path.join(a, &.{ stage, name ++ ".o" });
                try cwd.writeFile(io, .{ .sub_path = path, .data = bytes });
                try argv.append(a, path);
                runtime_bytes += bytes.len;
                break;
            }
        }
        const run = @import("exports.zig").runLinkTool;
        const builtins = .{ .{ "sqlite.c", self.sqlite, "sqlite" }, .{ "sqlite_rt.h", self.sqlite, "" }, .{ "raylib.c", self.raylib, "raylib" }, .{ "rt.h", self.sqlite or self.raylib, "" }, .{ "owner.c", self.lookup, "sqlite" }, .{ "owner.h", self.lookup, "" }, .{ "lookup.o", self.lookup, "" } };
        // Stage every header before compiling a consumer that includes it.
        inline for (builtins) |source| if (source[1]) {
            try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ stage, source[0] }), .data = @embedFile(source[0]) });
        };
        inline for (builtins) |source| {
            const file = source[0];
            if (source[1] and comptime !std.mem.endsWith(u8, file, ".h")) {
                const path = try std.fs.path.join(a, &.{ stage, file });
                const owner = if (comptime std.mem.endsWith(u8, file, ".c")) self.recipe(source[2]) else null;
                if (owner != null and !owner.?.recipe.legacy) {
                    const object = try std.fmt.allocPrint(a, "{s}.o", .{path});
                    const compile = try std.mem.concat(a, Str, &.{ try owner.?.toolchain.compile(a, target, &owner.?.recipe), &.{ "-c", path, "-o", object } });
                    owner.?.toolchain.log(compile);
                    try run(io, compile, link_ns);
                    try argv.append(a, object);
                } else try argv.append(a, path);
            }
        }
        for (self.imports, 0..) |*imp, i| {
            if (imp.decls.items.len == 0) continue;
            const path = try std.fmt.allocPrint(a, "{s}/c{d}.c", .{ stage, i });
            const object = try std.fmt.allocPrint(a, "{s}/c{d}.o", .{ stage, i });
            try cwd.writeFile(io, .{ .sub_path = path, .data = imp.adapters.written() });
            const t = imp.lib.toolchain;
            const prefix = if (!imp.lib.recipe.legacy)
                try t.compile(a, target, &imp.lib.recipe)
            else if (target == .aarch64_linux_musl)
                try std.mem.concat(a, Str, &.{ cc, &.{"-I."} })
            else
                try std.mem.concat(a, Str, &.{ t.clang, cc[1..], try t.userFlags(a), &.{"-I."} });
            const compile = try std.mem.concat(a, Str, &.{ prefix, &.{ "-c", path, "-o", object } });
            t.log(compile);
            try run(io, compile, link_ns);
            try argv.append(a, object);
        }
        return runtime_bytes;
    }

    pub fn libraries(self: Bindings, a: A, argv: *std.ArrayList(Str)) !void {
        for (self.imports) |imp| {
            try argv.appendSlice(a, imp.lib.recipe.libs);
            if (imp.lib.recipe.pthread) try argv.append(a, "-pthread");
        }
    }
};

// Embedded sources are immutable. Keep their trees, but never cache the
// selection of modules or the generated adapters for a particular build.
pub const Embedded = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    modules: std.StringHashMapUnmanaged(m.Module) = .empty,
    navigation: std.StringHashMapUnmanaged(*@import("navigation.zig").Declarations) = .empty,

    fn get(self: *Embedded, d: *m.Diagnostic, comptime name: Str, comptime text: Str) !m.Module {
        if (self.modules.get(name)) |mod| return mod;
        const a = self.arena.allocator();
        var mod = try parse(a, d, name, "<" ++ name ++ ">", text);
        if (mod.needs_bits) try addBits(a, &mod);
        try self.modules.put(a, name, mod);
        return mod;
    }
};

// Syntax-generated calls cannot be shadowed by a user's module alias.
fn addBits(a: A, mod: *m.Module) !void {
    const imp = m.Import{ .loc = .{ .path = mod.path, .line = 1, .column = 1 }, .name = "flint/bit_array", .alias = "bits$" };
    mod.imports = try std.mem.concat(a, m.Import, &.{ mod.imports, &.{imp} });
}

pub fn resolve(a: A, d: *m.Diagnostic, sources: []const m.Module, libs: []const c.Library, embedded: *Embedded) !Bindings {
    const imports = try a.alloc(Import, libs.len);
    for (imports, libs) |*imp, lib| {
        imp.* = .{ .lib = lib, .adapters = .init(a) };
        if (lib.recipe.legacy) {
            for (lib.recipe.headers) |header| try imp.adapters.writer.print("#include <{s}>\n", .{header});
        } else try imp.adapters.writer.writeAll(lib.recipe.preamble);
    }
    var modules: std.ArrayList(m.Module) = .empty;
    var sqlite = false;
    var raylib = false;
    var needed: std.StringHashMapUnmanaged(void) = .empty;
    for (sources) |source| {
        var b = Boundary{ .a = a, .d = d };
        for (source.imports) |imp| {
            try needed.put(a, imp.name, {});
            if (eq(u8, imp.name, "raylib")) {
                for (libs) |lib| {
                    if (!eq(u8, lib.name, "raylib")) continue;
                    for (lib.functions) |f| {
                        if (eq(u8, f.name, "InitWindow")) break;
                    } else return d.fail(imp.loc, "[c.raylib] must import raylib.h", .{});
                    raylib = true;
                }
            }
            const lookup = eq(u8, imp.name, "flint/lookup");
            if (eq(u8, imp.name, "sqlite") or lookup) {
                for (libs) |lib| {
                    if (!eq(u8, lib.name, "sqlite")) continue;
                    for (lib.functions) |f| {
                        if (eq(u8, f.name, "sqlite3_open")) break;
                    } else return d.fail(imp.loc, "[c.sqlite] must import sqlite3.h", .{});
                    if (lookup) {
                        // The owner opens real connections. Require definitions from
                        // sources or link inputs; the final link resolves the symbols.
                        if (!lib.recipe.implemented()) return d.fail(imp.loc, "flint/lookup requires an SQLite implementation in [c.sqlite]: sources, pkg_config or link", .{});
                    } else sqlite = true;
                    break;
                } else if (lookup) return d.fail(imp.loc, "flint/lookup requires [c.sqlite]", .{});
            }
            if (std.mem.startsWith(u8, imp.name, "c/")) for (imports) |*item| {
                if (eq(u8, item.lib.name, imp.name[2..])) try b.imports.put(a, imp.qualifier() orelse continue, item);
            };
        }
        var mod = source;
        if (source.needs_bits) {
            try addBits(a, &mod);
            try needed.put(a, "flint/bit_array", {});
        }
        const functions = try a.dupe(m.FnDecl, source.functions);
        for (functions) |*f| {
            if (f.body.data == .block and f.body.data.block.len == 0) return d.fail(f.loc, "expected a final expression", .{});
            if (b.imports.count() != 0) f.body = try b.lower(f.body, false);
        }
        mod.functions = functions;
        try modules.append(a, mod);
    }
    // Library helpers can depend on each other (list.group builds a Dict,
    // dict.to_list builds a List). Load each module once, in stable order.
    var loaded: [m.embedded_modules.len]bool = @splat(false);
    var changed = true;
    while (changed) {
        changed = false;
        inline for (m.embedded_modules, 0..) |name, i| {
            if (!loaded[i] and needed.contains("flint/" ++ name)) {
                const mod = try embedded.get(d, "flint/" ++ name, @embedFile(name ++ ".fl"));
                for (mod.imports) |imp| try needed.put(a, imp.name, {});
                try modules.append(a, mod);
                loaded[i] = true;
                changed = true;
            }
        }
    }
    if (raylib) try modules.append(a, try embedded.get(d, "raylib", @embedFile("raylib.fl")));
    if (sqlite) try modules.append(a, try embedded.get(d, "sqlite", @embedFile("sqlite.fl")));
    for (imports) |imp| {
        const name = try std.fmt.allocPrint(a, "c/{s}", .{imp.lib.name});
        try modules.append(a, .{ .name = name, .path = "<clang>", .imports = &.{}, .types = &.{}, .functions = imp.decls.items });
    }
    return .{ .modules = modules.items, .imports = imports, .sqlite = sqlite, .raylib = raylib, .tasks = needed.contains("flint/task"), .lookup = needed.contains("flint/lookup") };
}
