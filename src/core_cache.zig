//! Private, versioned Core encoding (DESIGN §§13–14). Value and block IDs
//! already belong to one function. All other references must be relocated.
//! cache.zig checks the complete record's integrity before decoding.
const std = @import("std");
const m = @import("model.zig");
const A = std.mem.Allocator;
const Str = m.Str;
const Ty = m.Ty;
const TypeTag = enum { named, result, previous };

const LocContext = struct {
    pub fn hash(_: LocContext, loc: m.Loc) u64 {
        var h = std.hash.Wyhash.init(0);
        std.hash.autoHashStrat(&h, loc, .Deep);
        return h.final();
    }
    pub fn eql(_: LocContext, x: m.Loc, y: m.Loc) bool {
        return x.line == y.line and x.column == y.column and std.mem.eql(u8, x.path, y.path);
    }
};

pub const Writer = struct {
    a: A,
    bytes: std.ArrayList(u8) = .empty,
    symbols: []const Str,
    // A 0closures dispatcher combines lambdas from several files, so two
    // locations can share a line and column.
    positions: std.HashMapUnmanaged(m.Loc, u32, LocContext, std.hash_map.default_max_load_percentage) = .empty,
    seen: std.AutoHashMapUnmanaged(Ty, u32) = .empty,

    // Result forms a DAG, not a tree. Backreferences are local to this
    // record; expanding both payloads recursively can take exponential space.
    fn ty(w: *Writer, types: []const m.Type, t: Ty) A.Error!void {
        if (w.seen.get(t)) |ref| {
            try w.write(TypeTag.previous);
            return w.write(ref);
        }
        const info = types[t];
        if (std.mem.eql(u8, info.name, "Result")) {
            try w.write(TypeTag.result);
            for (info.variants) |fields| try w.ty(types, fields[0]);
        } else {
            try w.write(TypeTag.named);
            try w.write(info.name);
        }
        try w.seen.put(w.a, t, w.seen.count());
    }

    pub fn function(w: *Writer, types: []const m.Type, f: m.Function, locations: []const m.Loc) !void {
        w.positions.clearRetainingCapacity();
        for (locations, 0..) |loc, i| try w.positions.put(w.a, loc, @intCast(i));
        try w.ty(types, f.result);
        try w.write(@as(u32, @intCast(f.values.len)));
        for (f.values) |t| try w.ty(types, t);
        try w.write(f.blocks);
    }

    // Encode fields in declaration order, without padding or slice pointers.
    pub fn write(w: *Writer, x: anytype) A.Error!void {
        const T = @TypeOf(x);
        if (T == m.Loc) return w.write(w.positions.get(x).?);
        if (T == m.Target) {
            try w.write(std.meta.activeTag(x));
            return switch (x) {
                .function => |i| w.write(w.symbols[i]),
                .builtin => |b| w.write(b),
                .foreign => |symbol| w.write(symbol),
            };
        }
        switch (@typeInfo(T)) {
            .void => {},
            .bool => try w.bytes.append(w.a, @intFromBool(x)),
            .int => std.mem.writeInt(T, try w.bytes.addManyAsArray(w.a, @sizeOf(T)), x, .little),
            .@"enum" => try w.bytes.append(w.a, @intCast(@backingInt(x))),
            .@"union" => {
                try w.write(std.meta.activeTag(x));
                switch (x) {
                    inline else => |v| try w.write(v),
                }
            },
            .@"struct" => inline for (comptime std.meta.fieldNames(T)) |field| try w.write(@field(x, field)),
            .optional => {
                try w.write(x != null);
                if (x) |v| try w.write(v);
            },
            .pointer => {
                try w.write(@as(u32, @intCast(x.len)));
                if (T == Str) return w.bytes.appendSlice(w.a, x);
                for (x) |v| try w.write(v);
            },
            else => @compileError(@typeName(T)),
        }
    }
};

const DecodeError = error{ InvalidRecord, OutOfMemory };
pub const Reader = struct {
    a: A,
    bytes: Str,
    symbols: *const std.StringHashMapUnmanaged(u32),
    names: *const std.StringHashMapUnmanaged(Ty),
    locations: []const m.Loc = &.{},
    seen: std.ArrayList(Ty) = .empty,

    // Restore inference nodes, not Program.types entries. The ordinary
    // freeze pass interns Result pairs in the same order as a clean build.
    fn ty(r: *Reader, c: anytype) DecodeError!Ty {
        const t = switch (try r.read(TypeTag)) {
            .previous => return r.seen.items[try r.index(r.seen.items.len)],
            .named => r.names.get(try r.read(Str)) orelse return error.InvalidRecord,
            .result => try c.node(.{ .result = .{ try r.ty(c), try r.ty(c) } }),
        };
        try r.seen.append(r.a, t);
        return t;
    }

    pub fn function(r: *Reader, c: anytype, symbol: Str, locations: []const m.Loc) !m.Function {
        r.locations = locations;
        const result = try r.ty(c);
        const values = try r.a.alloc(Ty, try r.length());
        for (values) |*t| t.* = try r.ty(c);
        return .{ .symbol = symbol, .result = result, .values = values, .blocks = try r.read([]const m.Block) };
    }

    fn index(r: *Reader, limit: usize) !u32 {
        const i = try r.read(u32);
        if (i >= limit) return error.InvalidRecord;
        return i;
    }
    fn length(r: *Reader) !u32 {
        const n = try r.read(u32);
        if (n > r.bytes.len) return error.InvalidRecord;
        return n;
    }
    fn read(r: *Reader, comptime T: type) DecodeError!T {
        if (T == m.Loc) return r.locations[try r.index(r.locations.len)];
        if (T == m.Target) return switch (try r.read(std.meta.Tag(T))) {
            .function => .{ .function = r.symbols.get(try r.read(Str)) orelse return error.InvalidRecord },
            .builtin => .{ .builtin = try r.read(m.Builtin) },
            .foreign => .{ .foreign = try r.read(Str) },
        };
        switch (@typeInfo(T)) {
            .void => return {},
            .bool => return switch (try r.read(u8)) {
                0 => false,
                1 => true,
                else => error.InvalidRecord,
            },
            .int => {
                if (r.bytes.len < @sizeOf(T)) return error.InvalidRecord;
                defer r.bytes = r.bytes[@sizeOf(T)..];
                return std.mem.readInt(T, r.bytes[0..@sizeOf(T)], .little);
            },
            .@"enum" => return std.enums.fromInt(T, try r.read(u8)) orelse error.InvalidRecord,
            .@"union" => switch (try r.read(std.meta.Tag(T))) {
                inline else => |tag| return @unionInit(T, @tagName(tag), try r.read(@FieldType(T, @tagName(tag)))),
            },
            .@"struct" => {
                var x: T = undefined;
                inline for (comptime std.meta.fieldNames(T)) |field| @field(x, field) = try r.read(@FieldType(T, field));
                return x;
            },
            .optional => |opt| return switch (try r.read(u8)) {
                0 => null,
                1 => try r.read(opt.child),
                else => error.InvalidRecord,
            },
            .pointer => |p| {
                const n = try r.length();
                if (T == Str) {
                    defer r.bytes = r.bytes[n..];
                    return r.bytes[0..n];
                }
                const values = try r.a.alloc(p.child, n);
                for (values) |*v| v.* = try r.read(p.child);
                return values;
            },
            else => @compileError(@typeName(T)),
        }
    }
};
