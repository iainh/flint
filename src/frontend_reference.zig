//! Test and benchmark projection of the production front end. Do not reparse syntax
//! here: the independent Flint implementation must match the actual Zig tree.
const std = @import("std");
const m = @import("model.zig");
const parser = @import("parser.zig");
const project = @import("project.zig");
const W = *std.Io.Writer;
const none = m.Loc{ .path = "", .line = 0, .column = 0 };

// Length-prefix values because decoded literals can contain newlines and NUL.
// A dot closes each node, so different associations cannot compare equal.
fn start(w: W, tag: m.Str, loc: m.Loc, value: m.Str) !void {
    try w.print("{s} {d} {d} {d}:{s}\n", .{ tag, loc.line, loc.column, value.len, value });
}
fn leaf(w: W, tag: m.Str, loc: m.Loc, value: m.Str) !void {
    try start(w, tag, loc, value);
    try w.writeAll(".\n");
}
fn flags(w: W, item: anytype) !void {
    if (item.native_only) try leaf(w, "native_only", none, "");
    if (item.no_suspend) try leaf(w, "no_suspend", none, "");
}
fn ref(w: W, t: m.TypeRef) !void {
    try start(w, "ref", t.loc, t.name);
    try flags(w, t);
    for (t.args) |arg| try ref(w, arg);
    try w.writeAll(".\n");
}
fn function(w: W, f: anytype) error{WriteFailed}!void {
    for (f.params) |p| {
        try start(w, "param", p.loc, p.name);
        if (p.label.len != 0) try leaf(w, "label", none, p.label);
        if (p.borrowed) try leaf(w, "borrow", none, "");
        if (p.noescape) try leaf(w, "noescape", none, "");
        if (p.ty) |t| try ref(w, t);
        try w.writeAll(".\n");
    }
    if (f.result) |t| try ref(w, t);
    try tree(w, f.body.*);
}
fn tree(w: W, node: anytype) error{WriteFailed}!void {
    var buf: [32]u8 = undefined;
    const value: m.Str = switch (node.data) {
        .int, .float => |n| std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable,
        .name, .string => |s| s,
        else => if (@TypeOf(node) == m.Pattern) node.data.constructor.name else switch (node.data) {
            .binary => |b| @tagName(b.op),
            .call => |call| call.name,
            else => "",
        },
    };
    try start(w, @tagName(node.data), node.loc, value);
    if (@TypeOf(node) == m.Pattern) {
        if (node.data == .constructor) {
            const k = node.data.constructor;
            for (k.args, 0..) |p, i| {
                if (k.labels.len != 0 and k.labels[i].len != 0) try leaf(w, "label", none, k.labels[i]);
                try tree(w, p);
                if (i == 0) if (k.bit_size) |size| try tree(w, size.*);
            }
            if (k.rest) try leaf(w, "rest", none, "");
        }
    } else switch (node.data) {
        .int, .float, .string, .name => {},
        .neg, .unsafe_block => |e| try tree(w, e.*),
        .call => |call| for (call.args, 0..) |e, i| {
            if (call.labels.len != 0 and call.labels[i].len != 0) try leaf(w, "label", none, call.labels[i]);
            try tree(w, e.*);
        },
        .lambda => |f| try function(w, f),
        .binary => |b| {
            try tree(w, b.lhs.*);
            try tree(w, b.rhs.*);
        },
        .block => |stmts| for (stmts) |s| {
            try start(w, "stmt", s.loc, s.binding orelse "");
            if (s.ty) |t| try ref(w, t);
            try tree(w, s.value.*);
            try w.writeAll(".\n");
        },
        .match => |match| {
            try tree(w, match.value.*);
            for (match.arms) |arm| {
                try start(w, "arm", arm.pattern.loc, "");
                try tree(w, arm.pattern);
                try tree(w, arm.body.*);
                try w.writeAll(".\n");
            }
        },
    }
    try w.writeAll(".\n");
}
fn module(w: W, mod: m.Module) !void {
    try start(w, "module", .{ .path = mod.path, .line = 1, .column = 1 }, mod.name);
    for (mod.imports) |imp| try leaf(w, "import", imp.loc, imp.name);
    for (mod.types) |t| {
        try start(w, "type", t.loc, t.name);
        if (t.public) try leaf(w, "pub", none, "");
        for (t.params) |p| try leaf(w, "type_param", none, p);
        if (t.alias) |r| try ref(w, r);
        for (t.variants) |v| {
            try start(w, "variant", v.loc, v.name);
            for (v.fields) |field| try ref(w, field);
            try w.writeAll(".\n");
        }
        try w.writeAll(".\n");
    }
    for (mod.functions) |f| {
        try start(w, "fn", f.loc, f.name);
        if (f.public) try leaf(w, "pub", none, "");
        try flags(w, f);
        if (f.constant) try leaf(w, "const", none, "");
        if (f.export_name) |s| try leaf(w, "export", none, s);
        try function(w, f);
        try w.writeAll(".\n");
    }
    try w.writeAll(".\n");
}
fn dump(init: std.process.Init, d: *m.Diagnostic, w: W) !void {
    const a = d.allocator;
    const args = try init.minimal.args.toSlice(a);
    const snap = try project.Snapshot.read(a, init.io);
    if (std.mem.eql(u8, args[1], "--tokens")) {
        for (snap.files) |file| {
            var l = parser.Lexer{ .rest = file.text, .loc = .{ .path = file.path, .line = 1, .column = 1 }, .d = d };
            try start(w, "file", l.loc, file.path);
            while (true) {
                const t = try l.next();
                if (t.after_newline) try w.writeByte('+');
                try start(w, @tagName(t.kind), t.loc, t.text);
                if (t.kind == .eof) break;
            }
        }
        return;
    }
    var syntax: project.Syntax = .{};
    defer syntax.deinit();
    const manifest = try project.parseManifest(d, snap.manifest);
    const modules = try snap.resolve(a, init.io, d, &syntax, manifest.libraries);
    // Match compiler/src/main.fl's --parallel boundary: resolve imports, then
    // report the module count without paying for tree serialization.
    if (std.mem.eql(u8, args[1], "--parallel")) return w.print("ok={d}\n", .{modules.len});
    for (modules) |mod| try module(w, mod);
}
pub fn main(init: std.process.Init) !u8 {
    var d = m.Diagnostic{ .allocator = init.arena.allocator() };
    var out = std.Io.Writer.Allocating.init(d.allocator);
    dump(init, &d, &out.writer) catch |err| {
        if (err != error.InvalidProgram) return err;
        if (d.issues.items.len != 0) {
            for (d.issues.items) |issue| std.debug.print("{s}\n", .{issue.message});
        } else {
            std.debug.print("{s}\n", .{d.message});
        }
        return 1;
    };
    try std.Io.File.stdout().writeStreamingAll(init.io, out.written());
    return 0;
}
