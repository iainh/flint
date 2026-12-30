const std = @import("std");
const testing = std.testing;

const max_header = 8 * 1024;
const max_body = 16 * 1024 * 1024;
pub const max_frame = max_header + max_body;

/// The caller owns the raw body. Only EOF between frames returns null.
pub fn read(a: std.mem.Allocator, reader: *std.Io.Reader) !?[]const u8 {
    const length = try readHeader(reader) orelse return null;
    return try reader.readAllocAll(a, length);
}

/// Look ahead without consuming a partial frame. The caller can toss the
/// returned byte count if this frame supersedes the pending notification.
pub fn queued(reader: *std.Io.Reader) !?struct { body: []const u8, size: usize } {
    while (true) {
        var buffered = std.Io.Reader.fixed(reader.buffered());
        const length = readHeader(&buffered) catch |err| switch (err) {
            error.EndOfStream => null,
            else => return err,
        };
        if (length) |n| if (buffered.bufferedLen() >= n) {
            return .{ .body = buffered.buffered()[0..n], .size = buffered.seek + n };
        };
        var fds = [_]std.posix.pollfd{.{ .fd = std.Io.File.stdin().handle, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&fds, 0) == 0) return null;
        reader.fillMore() catch |err| switch (err) {
            error.EndOfStream => return null,
            else => return err,
        };
    }
}

fn readHeader(reader: *std.Io.Reader) !?usize {
    var header: [max_header]u8 = undefined;
    var start: usize = 0;
    var length: ?usize = null;
    for (&header, 0..) |*byte, i| {
        byte.* = reader.takeByte() catch |err| {
            if (err == error.EndOfStream and i == 0) return null;
            return err;
        };
        if (byte.* != '\n') continue;
        if (i == start or header[i - 1] != '\r') return error.InvalidHeader;
        const line = header[start .. i - 1];
        if (line.len == 0) return length orelse return error.MissingContentLength;
        start = i + 1;

        const colon = std.mem.findScalar(u8, line, ':') orelse return error.InvalidHeader;
        if (colon == 0 or std.mem.findScalar(u8, line, '\r') != null) return error.InvalidHeader;
        if (!std.ascii.eqlIgnoreCase(line[0..colon], "Content-Length")) continue;
        if (length != null) return error.InvalidContentLength;
        const digits = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (digits.len == 0) return error.InvalidContentLength;
        var n: usize = 0;
        for (digits) |c| {
            if (!std.ascii.isDigit(c)) return error.InvalidContentLength;
            n = n * 10 + (c - '0');
            if (n > max_body) return error.BodyTooLarge;
        }
        length = n;
    }
    return error.HeaderTooLarge;
}

pub fn send(a: std.mem.Allocator, writer: *std.Io.Writer, value: anytype) !void {
    const body = try std.json.Stringify.valueAlloc(a, value, .{});
    defer a.free(body);
    try writer.print("Content-Length: {d}\r\n\r\n", .{body.len});
    try writer.writeAll(body);
    try writer.flush();
}

/// Decode a local file URI into a caller-owned absolute UTF-8 path.
pub fn filePath(a: std.mem.Allocator, uri: []const u8) ![]const u8 {
    if (!std.ascii.startsWithIgnoreCase(uri, "file:/")) return error.InvalidFileUri;
    var path = uri[5..];
    if (std.mem.startsWith(u8, path, "//")) {
        const slash = std.mem.findScalarPos(u8, path, 2, '/') orelse return error.InvalidFileUri;
        if (slash != 2 and !std.ascii.eqlIgnoreCase(path[2..slash], "localhost")) return error.InvalidFileUri;
        path = path[slash..];
    }
    if (std.mem.findAny(u8, path, "?#") != null) return error.InvalidFileUri;
    var decoded = std.Io.Writer.Allocating.init(a);
    defer decoded.deinit();
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        var c = path[i];
        if (c == '%') {
            if (path.len - i < 3) return error.InvalidFileUri;
            const hi = std.fmt.charToDigit(path[i + 1], 16) catch return error.InvalidFileUri;
            const lo = std.fmt.charToDigit(path[i + 2], 16) catch return error.InvalidFileUri;
            c = hi << 4 | lo;
            i += 2;
        }
        if (c == 0) return error.InvalidFileUri;
        try decoded.writer.writeByte(c);
    }
    if (!std.unicode.utf8ValidateSlice(decoded.written())) return error.InvalidFileUri;
    return decoded.toOwnedSlice();
}

fn pathChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or switch (c) {
        '/', '-', '.', '_', '~' => true,
        else => false,
    };
}

/// Encode an absolute UTF-8 path into a caller-owned file URI.
pub fn fileUri(a: std.mem.Allocator, absolute_path: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, absolute_path, "/") or
        std.mem.findScalar(u8, absolute_path, 0) != null or
        !std.unicode.utf8ValidateSlice(absolute_path)) return error.InvalidFilePath;
    var uri = std.Io.Writer.Allocating.init(a);
    defer uri.deinit();
    try uri.writer.writeAll("file://");
    try std.Uri.Component.percentEncode(&uri.writer, absolute_path, pathChar);
    return uri.toOwnedSlice();
}

test "fragmented headers and bodies leave the next frame intact" {
    var buf: [3]u8 = undefined;
    var input = testing.Reader.init(&buf, &.{
        .{ .buffer = "Content-Type: application/vscode-jsonrpc; charset=utf-8\r\ncOntent-Len" },
        .{ .buffer = "gth:\t4 \r\n\r" },
        .{ .buffer = "\n\"\xc3" },
        .{ .buffer = "\xa9\"Content-Length: 2\r\n\r\n{}" },
    });
    for ([_][]const u8{ "\"é\"", "{}" }) |expected| {
        const body = (try read(testing.allocator, &input.interface)).?;
        defer testing.allocator.free(body);
        try testing.expectEqualStrings(expected, body);
    }
    try testing.expect(try read(testing.allocator, &input.interface) == null);
}

test "content length counts serialized UTF-8 bytes" {
    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    try send(testing.allocator, &out.writer, .{ .x = "é" });
    try testing.expectEqualStrings("Content-Length: 10\r\n\r\n{\"x\":\"é\"}", out.written());
}

test "reject incomplete, ambiguous and oversized frames" {
    const oversized: [max_header]u8 = @splat('X');
    const Case = struct { []const u8, anyerror };
    for ([_]Case{
        .{ "Content-Length: 2\r\n\r", error.EndOfStream },
        .{ "Content-Length: 2\r\n\r\n{", error.EndOfStream },
        .{ "Content-Length: 2\n\n{}", error.InvalidHeader },
        .{ "X: 2\r\n\r\n", error.MissingContentLength },
        .{ "Content-Length: 1\r\nContent-Length: 2\r\n\r\n", error.InvalidContentLength },
        .{ "Content-Length: 1_0\r\n\r\n", error.InvalidContentLength },
        .{ "Content-Length: 16777217\r\n\r\n", error.BodyTooLarge },
        .{ "Content-Length: 9999999999999999999999999\r\n\r\n", error.BodyTooLarge },
        .{ &oversized, error.HeaderTooLarge },
    }) |case| {
        var r = std.Io.Reader.fixed(case[0]);
        try testing.expectError(case[1], read(testing.allocator, &r));
    }
}

test "file URIs preserve path separators and escape reserved and UTF-8 bytes once" {
    const path = "/tmp/é +%20#?~.fl";
    const uri = try fileUri(testing.allocator, path);
    defer testing.allocator.free(uri);
    try testing.expectEqualStrings("file:///tmp/%C3%A9%20%2B%2520%23%3F~.fl", uri);
    for ([_][]const u8{ uri, "FILE://Localhost/tmp/%c3%a9%20+%2520%23%3f~.fl", "file:/tmp/é%20+%2520%23%3F~.fl" }) |input| {
        const decoded = try filePath(testing.allocator, input);
        defer testing.allocator.free(decoded);
        try testing.expectEqualStrings(path, decoded);
    }
}

test "reject nonlocal URIs and invalid paths" {
    for ([_][]const u8{ "https:///a", "file://remote/a", "file:relative", "file:///a?b", "file:///a#b", "file:///%", "file:///%0g", "file:///%00", "file:///%ff" }) |uri| {
        try testing.expectError(error.InvalidFileUri, filePath(testing.allocator, uri));
    }
    for ([_][]const u8{ "relative", "/a\x00b", "/\xff" }) |path| {
        try testing.expectError(error.InvalidFilePath, fileUri(testing.allocator, path));
    }
}
