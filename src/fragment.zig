//! DESIGN §13: cached machine code has no object-format-specific relocations.
//! Resolve local jumps during encoding, but defer section offsets, symbol IDs
//! and source coordinates until packing. Events reserve space in the code.
const std = @import("std");
const m = @import("model.zig");
const arm = @import("target.zig").arm64;
const Bytes = std.Io.Writer.Allocating;
const Fragment = @This();
pub const instruction_bytes = if (arm) 4 else 1;

code: Bytes,
events: Bytes,

pub const Kind = enum(u8) {
    row,
    call,
    constant,
    path,
    line,
    column,
    address,
    literal,
    singleton,

    fn hasData(k: Kind) bool {
        return switch (k) {
            .call, .address, .constant, .literal, .singleton => true,
            .row, .path, .line, .column => false,
        };
    }

    pub fn width(k: Kind) usize {
        return switch (k) {
            .row => 0,
            .call => 4,
            .address, .constant, .path, .literal, .singleton => if (arm) 8 else 4,
            .line, .column => 8,
        };
    }
};

pub fn init(a: std.mem.Allocator) Fragment {
    return .{ .code = Bytes.init(a), .events = Bytes.init(a) };
}

pub fn text(f: *Fragment) *std.Io.Writer {
    return &f.code.writer;
}

pub fn mark(f: *Fragment, kind: Kind, data: m.Str) !void {
    const w = &f.events.writer;
    try w.writeInt(u32, @intCast(f.text().end), .little);
    try w.writeByte(@backingInt(kind));
    if (kind.hasData()) {
        try w.writeInt(u32, @intCast(data.len), .little);
        try w.writeAll(data);
    }
    try f.text().splatByteAll(0, kind.width());
}

pub fn call(f: *Fragment, name: m.Str) !void {
    if (!arm) try f.text().writeByte(0xe8);
    try f.mark(.call, name);
}

pub fn finish(f: *Fragment) !m.Str {
    const n = f.text().end;
    try f.text().writeAll(f.events.written());
    try f.text().writeInt(u32, @intCast(n), .little);
    return f.code.written();
}

pub const Event = struct {
    at: u32,
    kind: Fragment.Kind,
    data: m.Str,

    pub fn read(r: *std.Io.Reader) !Event {
        if (r.bufferedLen() < 5) return error.TruncatedEvent;
        const at = try r.takeInt(u32, .little);
        const kind = try r.takeEnum(Fragment.Kind, .little);
        const data = if (kind.hasData()) blk: {
            if (r.bufferedLen() < 4) return error.TruncatedEvent;
            const len = try r.takeInt(u32, .little);
            if (kind == .singleton and len != 4) return error.InvalidTag;
            if (len > r.bufferedLen()) return error.TruncatedEvent;
            break :blk try r.take(len);
        } else "";
        return .{ .at = at, .kind = kind, .data = data };
    }
};

// Validate the entire record before modifying any shared section. Storage
// checks the digest; here we check framing, operand ranges and row count.
pub fn valid(data: m.Str, rows: usize) bool {
    if (data.len < 4) return false;
    const end = data.len - 4;
    const size = std.mem.readInt(u32, data[end..][0..4], .little);
    const minimum = if (arm) 20 else 5; // fixed frame setup and return sequence
    if (size < minimum or size > end or size % instruction_bytes != 0) return false;
    var r = std.Io.Reader.fixed(data[size..end]);
    var pos: usize = 0;
    var count_rows: usize = 0;
    while (r.bufferedLen() != 0) {
        const e = Event.read(&r) catch return false;
        if (e.kind == .row) count_rows += 1;
        if (count_rows == 0 or e.at < pos or e.at % instruction_bytes != 0) return false;
        pos = e.at + e.kind.width();
        if (pos > size) return false;
    }
    return count_rows == rows;
}
