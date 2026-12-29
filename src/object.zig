//! ELF64 relocatable object for little-endian hosts. See the ELF gABI,
//! chapter 4, and the AMD64 psABI §4.4 for the relocation expressions.
const std = @import("std");
const elf = std.elf;
const m = @import("model.zig");
const Object = @This();
const Bytes = std.Io.Writer.Allocating;
const Section = enum(u16) {
    null,
    text,
    rodata,
    debug_line,
    debug_abbrev,
    debug_info,
    eh_frame,
    rela_text,
    rela_debug_line,
    rela_debug_info,
    rela_eh_frame,
    symtab,
    strtab,
    stack,
};
const count = @typeInfo(Section).@"enum".field_names.len;
const Rel = enum(u32) { absolute = 1, pc32 = 2, plt32 = 4, absolute32 = 10 };

sections: [count]Bytes,
symbols: std.StringHashMap(u32),
strings: std.StringHashMapUnmanaged(i64) = .empty,
singletons: std.StringHashMapUnmanaged(i64) = .empty,
files: std.array_hash_map.String(void) = .empty,
pc: usize = 0,
line: i64 = 1,

fn section(o: *Object, s: Section) *std.Io.Writer {
    return &o.sections[@backingInt(s)].writer;
}

pub fn text(o: *Object) *std.Io.Writer {
    return o.section(.text);
}

fn string(o: *Object, s: m.Str) !u32 {
    const b = o.section(.strtab);
    const offset = b.end;
    try b.writeAll(s);
    try b.writeByte(0);
    return @intCast(offset);
}

fn symbol(o: *Object, name: u32, index: Section, info: u8) !u32 {
    const b = o.section(.symtab);
    const sym = elf.Elf64_Sym{ .st_name = name, .st_info = info, .st_shndx = @backingInt(index), .st_other = 0, .st_value = 0, .st_size = 0 };
    const id = b.end / @sizeOf(elf.Elf64_Sym);
    try b.writeAll(std.mem.asBytes(&sym));
    return @intCast(id);
}

fn global(o: *Object, name: m.Str) !u32 {
    const entry = try o.symbols.getOrPut(name);
    if (!entry.found_existing) entry.value_ptr.* = try o.symbol(try o.string(name), .null, 0x12); // GLOBAL FUNC
    return entry.value_ptr.*;
}

fn reloc(o: *Object, target: Section, kind: Rel, id: u32, addend: i64) !void {
    const b = o.section(target);
    const r = elf.Elf64_Rela{ .r_offset = b.end, .r_info = (@as(u64, id) << 32) | @backingInt(kind), .r_addend = addend };
    const dest: Section = switch (target) {
        .text => .rela_text,
        .debug_line => .rela_debug_line,
        .debug_info => .rela_debug_info,
        .eh_frame => .rela_eh_frame,
        else => unreachable,
    };
    try o.section(dest).writeAll(std.mem.asBytes(&r));
    try b.splatByteAll(0, if (kind == .absolute) 8 else 4);
}

// DESIGN §13: resolve local jumps during encoding, but defer section offsets,
// symbol IDs and source coordinates until packing. Each event marks a text
// offset and (except for rows) reserves its operand in the instruction stream.
pub const Fragment = struct {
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

        fn width(k: Kind) usize {
            return switch (k) {
                .row => 0,
                .call, .address, .constant, .path, .literal, .singleton => 4,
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
        try f.text().writeByte(0xe8);
        try f.mark(.call, name);
    }

    pub fn finish(f: *Fragment) !m.Str {
        const n = f.text().end;
        try f.text().writeAll(f.events.written());
        try f.text().writeInt(u32, @intCast(n), .little);
        return f.code.written();
    }
};

const Event = struct {
    at: u32,
    kind: Fragment.Kind,
    data: m.Str,

    fn read(r: *std.Io.Reader) !Event {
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
    if (size < 5 or size > end) return false;
    var r = std.Io.Reader.fixed(data[size..end]);
    var pos: usize = 0;
    var count_rows: usize = 0;
    while (r.bufferedLen() != 0) {
        const e = Event.read(&r) catch return false;
        if (e.kind == .row) count_rows += 1;
        if (count_rows == 0 or e.at < pos) return false;
        pos = e.at + e.kind.width();
        if (pos > size) return false;
    }
    return count_rows == rows;
}

pub fn append(o: *Object, name: m.Str, data: m.Str, rows: []const m.Loc) !void {
    const start = o.text().end;
    const end = data.len - 4;
    const size = std.mem.readInt(u32, data[end..][0..4], .little);
    var r = std.Io.Reader.fixed(data[size..end]);
    var pos: usize = 0;
    var row: usize = 0;
    while (r.bufferedLen() != 0) {
        const e = try Event.read(&r);
        try o.text().writeAll(data[pos..e.at]);
        // Both CALL and RIP-relative LEA count from the end of disp32.
        switch (e.kind) {
            .row => {
                try o.location(rows[row]);
                row += 1;
            },
            .call => try o.reloc(.text, .plt32, try o.global(e.data), -4),
            .address => try o.reloc(.text, .pc32, try o.global(e.data), -4),
            .constant => try o.constant(e.data),
            .literal, .singleton => try o.immutable(e),
            .path => try o.constant(rows[row - 1].path),
            .line => try o.text().writeInt(u64, rows[row - 1].line, .little),
            .column => try o.text().writeInt(u64, rows[row - 1].column, .little),
        }
        pos = e.at + e.kind.width();
    }
    try o.text().writeAll(data[pos..size]);
    try o.function(name, start);
}

// runtime.c: Header includes the tag. Only strings add a length word.
// The immortal count keeps fl_copy and release from writing to .rodata.
fn immutable(o: *Object, e: Event) !void {
    const literal = e.kind == .literal;
    const pool = if (literal) &o.strings else &o.singletons;
    const entry = try pool.getOrPut(o.symbols.allocator, e.data);
    if (!entry.found_existing) {
        const b = o.section(.rodata);
        // ELF gABI ch. 4: sh_addralign aligns the section, not each value.
        while (b.end % 8 != 0) try b.writeByte(0);
        entry.value_ptr.* = @intCast(b.end);
        try b.writeInt(u64, std.math.maxInt(u64), .little);
        try b.writeInt(u64, 0, .little);
        if (literal) {
            try b.writeInt(u64, 0, .little);
            try b.writeInt(u64, e.data.len, .little);
            try b.writeAll(e.data);
            try b.writeByte(0);
        } else try b.writeInt(u64, std.mem.readInt(u32, e.data[0..4], .little), .little);
    }
    try o.reloc(.text, .pc32, @backingInt(Section.rodata), entry.value_ptr.* - 4);
}

fn constant(o: *Object, bytes: m.Str) !void {
    const b = o.section(.rodata);
    try o.reloc(.text, .pc32, @backingInt(Section.rodata), @as(i64, @intCast(b.end)) - 4);
    try b.writeAll(bytes);
    try b.writeByte(0);
}

fn length(b: *std.Io.Writer, start: usize) void {
    std.mem.writeInt(u32, b.buffered()[start..][0..4], @intCast(b.end - start - 4), .little);
}

pub fn init(a: std.mem.Allocator) !Object {
    if (comptime @import("builtin").cpu.arch.endian() != .little) @compileError("ELF writer requires little endian");
    var o = Object{ .sections = @splat(Bytes.init(a)), .symbols = std.StringHashMap(u32).init(a) };
    _ = try o.string("");
    _ = try o.symbol(0, .null, 0);
    // The first four section indices double as local STT_SECTION symbols.
    for ([_]Section{ .text, .rodata, .debug_line, .debug_abbrev }) |s| _ = try o.symbol(0, s, 3);

    // LSB Core §10.6: one CIE, zR augmentation, PC-relative signed
    // four-byte code addresses. On entry CFA = rsp+8, RIP at CFA-8.
    try o.section(.eh_frame).writeAll(&.{ 20, 0, 0, 0, 0, 0, 0, 0, 1, 'z', 'R', 0, 1, 0x78, 16, 1, 0x1b, 0x0c, 7, 8, 0x90, 1, 0, 0 });

    // DWARF 4 §6.2: one line program. Use explicit opcodes for every row,
    // defining files on first use. The initial file register is 1.
    const b = o.section(.debug_line);
    try b.writeAll(&.{ 0, 0, 0, 0, 4, 0, 0, 0, 0, 0, 1, 1, 1, 0xfb, 14, 13, 0, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 1, 0, 0 });
    length(b, 6);
    try b.writeAll(&.{ 0, 9, 2 }); // set_address
    try o.reloc(.debug_line, .absolute, @backingInt(Section.text), 0);
    return o;
}

fn location(o: *Object, loc: m.Loc) !void {
    const w = o.section(.debug_line);
    const entry = try o.files.getOrPut(o.symbols.allocator, loc.path);
    if (!entry.found_existing) {
        try w.writeByte(0);
        try w.writeLeb128(loc.path.len + 5);
        try w.writeByte(3); // define_file
        try w.writeAll(loc.path);
        try w.writeAll(&.{ 0, 0, 0, 0 });
    }
    try w.writeByte(4); // set_file
    try w.writeLeb128(entry.index + 1);
    try w.writeByte(5); // set_column
    try w.writeLeb128(loc.column);
    try w.writeByte(2); // advance_pc
    try w.writeLeb128(o.text().end - o.pc);
    try w.writeByte(3); // advance_line
    try w.writeLeb128(@as(i64, loc.line) - o.line);
    try w.writeByte(1); // copy
    o.pc = o.text().end;
    o.line = loc.line;
}

fn function(o: *Object, name: m.Str, start: usize) !void {
    const id = try o.global(name);
    const size = o.text().end - start;
    const sym: *align(1) elf.Elf64_Sym = @ptrCast(o.section(.symtab).buffered()[id * @sizeOf(elf.Elf64_Sym) ..].ptr);
    sym.st_shndx = @backingInt(Section.text);
    sym.st_value = start;
    sym.st_size = size;

    // Match push rbp (1 byte), mov rbp,rsp (3), and the final leave;ret.
    // CFA stays rbp+16 regardless of spills and outgoing argument space.
    const b = o.section(.eh_frame);
    const pos = b.end;
    try b.splatByteAll(0, 4);
    try b.writeInt(u32, @intCast(pos + 4), .little);
    try o.reloc(.eh_frame, .pc32, @backingInt(Section.text), @intCast(start));
    try b.writeInt(u32, @intCast(size), .little);
    try b.writeAll(&.{ 0, 0x41, 0x0e, 16, 0x86, 2, 0x43, 0x0d, 6, 0x04 });
    try b.writeInt(u32, @intCast(size - 5), .little);
    try b.writeAll(&.{ 0x0c, 7, 8, 0xc6 });
    while (b.end % 8 != 0) try b.writeByte(0);
    length(b, pos);
}

fn debugInfo(o: *Object) !void {
    const lines = o.section(.debug_line);
    try lines.writeByte(2);
    try lines.writeLeb128(o.text().end - o.pc);
    try lines.writeAll(&.{ 0, 1, 1 }); // end_sequence
    length(lines, 0);
    // CU: stmt_list (sec_offset), low_pc (addr), high_pc (size), name (string).
    try o.section(.debug_abbrev).writeAll(&.{ 1, 0x11, 0, 0x10, 0x17, 0x11, 1, 0x12, 6, 3, 8, 0, 0, 0 });
    const info = o.section(.debug_info);
    try info.writeAll(&.{ 0, 0, 0, 0, 4, 0 });
    try o.reloc(.debug_info, .absolute32, @backingInt(Section.debug_abbrev), 0);
    try info.writeAll(&.{ 8, 1 });
    try o.reloc(.debug_info, .absolute32, @backingInt(Section.debug_line), 0);
    try o.reloc(.debug_info, .absolute, @backingInt(Section.text), 0);
    try info.writeInt(u32, @intCast(o.text().end), .little);
    try info.writeAll("Flint\x00");
    length(info, 0);
}

pub fn finish(o: *Object) !m.Str {
    try o.debugInfo();
    var h = std.mem.zeroes(elf.Elf64_Ehdr);
    h.e_ident[0..7].* = "\x7fELF\x02\x01\x01".*;
    h.e_type = .REL;
    h.e_machine = @import("target.zig").elf_machine;
    h.e_version = 1;
    h.e_ehsize = @sizeOf(elf.Elf64_Ehdr);
    h.e_shoff = h.e_ehsize;
    h.e_shentsize = @sizeOf(elf.Elf64_Shdr);
    h.e_shnum = count;
    h.e_shstrndx = @backingInt(Section.strtab);
    var headers = std.mem.zeroes([count]elf.Elf64_Shdr);
    for (&headers, 0..) |*sh, i| {
        const s: Section = @fromBackingInt(@intCast(i));
        if (s == .null) continue;
        sh.sh_name = try o.string(switch (s) {
            .stack => ".note.GNU-stack",
            .rela_text => ".rela.text",
            .rela_debug_line => ".rela.debug_line",
            .rela_debug_info => ".rela.debug_info",
            .rela_eh_frame => ".rela.eh_frame",
            else => try std.fmt.allocPrint(o.symbols.allocator, ".{s}", .{@tagName(s)}),
        });
        sh.sh_addralign = 1;
        sh.sh_type = elf.SHT_PROGBITS;
        switch (s) {
            .text => {
                sh.sh_flags = elf.SHF_ALLOC | elf.SHF_EXECINSTR;
                sh.sh_addralign = 16;
            },
            .rodata, .eh_frame => {
                sh.sh_flags = elf.SHF_ALLOC;
                sh.sh_addralign = 8;
            },
            .strtab => sh.sh_type = elf.SHT_STRTAB,
            .symtab => {
                sh.sh_type = elf.SHT_SYMTAB;
                sh.sh_link = h.e_shstrndx;
                sh.sh_info = 5;
                sh.sh_entsize = @sizeOf(elf.Elf64_Sym);
                sh.sh_addralign = 8;
            },
            .rela_text, .rela_debug_line, .rela_debug_info, .rela_eh_frame => {
                sh.sh_type = elf.SHT_RELA;
                sh.sh_link = @backingInt(Section.symtab);
                sh.sh_info = @backingInt(switch (s) {
                    .rela_text => Section.text,
                    .rela_debug_line => Section.debug_line,
                    .rela_debug_info => Section.debug_info,
                    else => Section.eh_frame,
                });
                sh.sh_entsize = @sizeOf(elf.Elf64_Rela);
                sh.sh_addralign = 8;
            },
            else => {},
        }
    }
    var result = Bytes.init(o.symbols.allocator);
    const out = &result.writer;
    try out.writeAll(std.mem.asBytes(&h));
    try out.splatByteAll(0, @sizeOf(@TypeOf(headers)));
    for (headers[1..], o.sections[1..]) |*sh, *data| {
        while (out.end % sh.sh_addralign != 0) try out.writeByte(0);
        sh.sh_offset = out.end;
        sh.sh_size = data.writer.end;
        try out.writeAll(data.written());
    }
    @memcpy(out.buffered()[h.e_shoff..][0..@sizeOf(@TypeOf(headers))], std.mem.asBytes(&headers));
    return out.buffered();
}
