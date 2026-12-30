//! Editor-only Core. Specialization has resolved every parameter and result,
//! so bodies cannot constrain each other. Keep numeric IDs only while the
//! entire ordered declaration layout (including imports and visibility) agrees.
const std = @import("std");
const m = @import("model.zig");
const copy = m.own;

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    modules: []const m.Module = &.{},
    functions: []m.Function = &.{},
    results: []const m.Type = &.{},
    limit: usize = 0,

    fn matches(s: *Snapshot, modules: []const m.Module) bool {
        if (s.modules.len != modules.len or s.arena.queryCapacity() > s.limit) return false;
        for (s.modules, modules) |old, mod| {
            if (!same(old.name, mod.name) or !same(old.path, mod.path) or
                !same(old.types, mod.types) or !same(old.imports, mod.imports) or
                old.functions.len != mod.functions.len) return false;
            for (old.functions, mod.functions) |prev, f| {
                if (f.result == null or !same(prev.name, f.name) or prev.public != f.public or
                    !same(prev.params, f.params) or !same(prev.result, f.result)) return false;
                for (f.params) |p| if (p.ty == null) return false;
            }
        }
        return true;
    }

    pub fn load(s: *Snapshot, c: anytype, modules: []const m.Module, functions: []m.Function) ![]bool {
        const hits = try c.a.alloc(bool, functions.len);
        @memset(hits, false);
        if (!s.matches(modules)) {
            s.arena.deinit();
            s.* = .{};
            return hits;
        }
        // Result types are interned during freeze, after all nominal IDs.
        // Seed the same pairs before appending any newly discovered types.
        for (s.results) |t| {
            try c.results.put(c.a, .{ t.variants[0][0], t.variants[1][0] }, @intCast(c.types.items.len));
            try c.types.append(c.a, t);
        }
        var i: usize = 0;
        for (s.modules, modules) |old, mod| {
            for (old.functions, mod.functions) |prev, f| {
                if (same(prev.body, f.body)) {
                    functions[i] = s.functions[i];
                    hits[i] = true;
                }
                i += 1;
            }
        }
        return hits;
    }

    pub fn save(s: *Snapshot, modules: []const m.Module, functions: []const m.Function, results: []const m.Type, hits: []const bool) !void {
        const a = s.arena.allocator();
        errdefer {
            s.arena.deinit();
            s.* = .{};
        }
        const cold = s.modules.len == 0;
        if (cold) {
            s.modules = try copy(a, modules);
            s.functions = try a.alloc(m.Function, functions.len);
        }
        if (results.len != s.results.len) s.results = try copy(a, results);
        var i: usize = 0;
        for (s.modules, modules) |old, mod| {
            for (@constCast(old.functions), mod.functions) |*prev, f| {
                if (!hits[i]) {
                    if (!cold) prev.body = try copy(a, f.body);
                    s.functions[i] = try copy(a, functions[i]);
                }
                i += 1;
            }
        }
        // Old edits share the arena. Bound their lifetime without evicting
        // any blocks while the current verifier still borrows them.
        if (cold) s.limit = s.arena.queryCapacity() + 8 * 1024 * 1024;
    }
};

fn same(x: anytype, y: @TypeOf(x)) bool {
    const T = @TypeOf(x);
    if (T == m.Str) return std.mem.eql(u8, x, y);
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size == .one) return same(x.*, y.*);
            if (x.len != y.len) return false;
            for (x, y) |a, b| if (!same(a, b)) return false;
        },
        .optional => return if (x) |v| same(v, y orelse return false) else y == null,
        .@"struct" => inline for (comptime std.meta.fieldNames(T)) |f| {
            if (!same(@field(x, f), @field(y, f))) return false;
        },
        .@"union" => {
            if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
            switch (x) {
                inline else => |v, tag| return same(v, @field(y, @tagName(tag))),
            }
        },
        else => return x == y,
    }
    return true;
}
