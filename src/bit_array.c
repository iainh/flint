#include "rt.h"
#include <string.h>

// The two front ends encode the unit in the low nine bits (1..256).
enum { LITTLE = 512, SIGNED = 1024 };

static Word width(Word size, Word flags) {
    Word unit = flags & 511;
    return unit && unit <= 256 && size >= 0 && size <= INT64_MAX / unit ? size * unit : -1;
}

static Word invalid(Word input) {
    fl_drop(input);
    return fl_make1(1, 0, 0);
}

static Word ok(Word value) { return fl_make1(0, 1, value); }

Word fl_bit_array_from_string(Word text) {
    Word len = fl_length(text);
    if (len > INT64_MAX / 8) fl_trap("bit_array", 0, 0, "input too large");
    return fl_make3(0, 1, text, 0, len * 8);
}

Word fl_bit_array_bit_size(Word bits) {
    Word len = fl_field_borrow(bits, 2);
    fl_drop(bits);
    return len;
}

Word fl_bit_array_starts_with(Word bits, Word prefix) {
    int result = fl_bits_prefix(fl_bits(bits), fl_bits(prefix));
    fl_drop(bits);
    fl_drop(prefix);
    return result;
}

// Write high bits first. The destination is zeroed, so adjoining chunks can
// share a byte without overwriting the last bits of the previous segment.
static void put(unsigned char *out, Word pos, unsigned value, unsigned n) {
    unsigned offset = pos % 8;
    unsigned pair = (value & ((1u << n) - 1)) << (16 - offset - n);
    out[pos / 8] |= pair >> 8;
    if (offset + n > 8) out[pos / 8 + 1] = pair;
}

static void copy_bits(unsigned char *out, Word pos, FlBits src) {
    Word i = 0;
    if (src.len >= 8 && !(pos % 8) && !(src.start % 8)) {
        memcpy(out + pos / 8, src.data + src.start / 8, src.len / 8);
        i = src.len - src.len % 8;
    }
    while (i < src.len) {
        unsigned n = src.len - i < 8 ? (unsigned)(src.len - i) : 8;
        put(out, pos + i, fl_chunk(src, i, n), n);
        i += n;
    }
}

static FlBuffer allocate_bits(Word n) {
    FlBuffer buffer = {0};
    buffer.len = n / 8 + (n % 8 != 0);
    if (!fl_buffer_grow(&buffer, buffer.len)) fl_trap("bit_array", 0, 0, "out of memory");
    memset(buffer.data, 0, buffer.len);
    return buffer;
}

static Word finish(FlBuffer *buf, Word len) {
    return fl_make3(0, 1, fl_buffer_finish(buf), 0, len);
}

static Word total(Word a, Word b) {
    if (b < 0 || b > INT64_MAX - a) fl_trap("bit_array", 0, 0, "invalid segment size");
    return a + b;
}

// Make room for n more bits after acc's and consume acc. Like Erlang's
// writable binaries, a literal appends in place while it owns its bytes
// alone, keeping power-of-two spare room, so building it copies each byte
// O(1) times. A shared accumulator keeps its bytes: copy them instead.
static FlBuffer extend(Word acc, Word n, Word *len) {
    FlBits a = fl_bits(acc);
    *len = total(a.len, n);
    uint64_t used = a.len / 8 + (a.len % 8 != 0), size = *len / 8 + (*len % 8 != 0), cap = 8;
    while (cap < size) cap *= 2;
    FlBuffer buf = {0};
    if (!a.start && (uint64_t)fl_length(fl_field_borrow(acc, 0)) == used) {
        if (!fl_buffer_reuse(&buf, fl_take_field(acc, 0), cap)) fl_trap("bit_array", 0, 0, "out of memory");
        // A view can end inside its last byte. Clear the bits after it.
        if (a.len % 8) buf.data[used - 1] &= (char)(0xff00 >> (a.len % 8));
    } else {
        if (!fl_buffer_grow(&buf, cap)) fl_trap("bit_array", 0, 0, "out of memory");
        memset(buf.data, 0, used);
        copy_bits((unsigned char *)buf.data, 0, a);
        fl_drop(acc);
    }
    memset(buf.data + used, 0, size - used);
    buf.len = size;
    return buf;
}

// Unlike finish, keep the spare room for the next push.
static Word appended(FlBuffer *buf, Word len) {
    buf->cap = buf->len;
    return finish(buf, len);
}

Word fl_bit_array_concat(Word list) {
    Word len = 0, pos = 0;
    for (Word xs = list; fl_tag(xs); xs = fl_field_borrow(xs, 1))
        len = total(len, fl_bits(fl_field_borrow(xs, 0)).len);
    FlBuffer buf = allocate_bits(len);
    for (Word xs = list; fl_tag(xs); xs = fl_field_borrow(xs, 1)) {
        FlBits part = fl_bits(fl_field_borrow(xs, 0));
        copy_bits((unsigned char *)buf.data, pos, part);
        pos += part.len;
    }
    fl_drop(list);
    return finish(&buf, len);
}

Word fl_bit_array_to_string(Word input) {
    FlBits b = fl_bits(input);
    if (b.len % 8) return invalid(input);
    Word text;
    if (b.start == 0 && b.len / 8 == fl_length(fl_field_borrow(input, 0))) {
        text = fl_field(input, 0);
    } else {
        FlBuffer buf = allocate_bits(b.len);
        copy_bits((unsigned char *)buf.data, 0, b);
        text = fl_buffer_finish(&buf);
    }
    fl_drop(input);
    if (!fl_valid_utf8((const unsigned char *)fl_bytes(text), fl_length(text))) return invalid(text);
    return ok(text);
}

Word fl_bit_array_push_bits(Word acc, Word value, Word size, Word flags) {
    FlBits a = fl_bits(acc), b = fl_bits(value);
    Word n = size == -1 ? b.len : width(size, flags);
    if (n < 0 || n > b.len) fl_trap("bit_array", 0, 0, "segment outside input");
    if (!n) { fl_drop(value); return acc; }
    if (!a.len && n == b.len) { fl_drop(acc); return value; }
    b.len = n;
    Word len;
    FlBuffer buf = extend(acc, n, &len);
    copy_bits((unsigned char *)buf.data, a.len, b);
    fl_drop(value);
    return appended(&buf, len);
}

// Gustafsson & Sagonas, Native code compilation of Erlang's bit syntax
// (2002), §6.2. A byte boundary need not be a machine-word boundary:
// fixed-size memcpy permits either and never touches a neighbouring byte.
// Both Flint targets are little endian. Callers check the full bit range
// before entering these helpers, including for views with nonzero starts.
static uint64_t byte_order(uint64_t value, Word n, Word flags) {
    if (flags & LITTLE) return value;
    return __builtin_bswap64(value) >> (64 - n);
}

// Little endian reverses the order of octets, not the bits within them.
// A partial most-significant octet therefore comes last in little endian.
static void write_number(unsigned char *out, Word pos, Word value, Word n, Word flags) {
    if (!(pos % 8)) {
        unsigned char *dst = out + pos / 8;
        switch (n) {
        case 8: *dst = (unsigned char)value; return;
        case 16: case 32: case 64: {
            uint64_t bits = byte_order(value, n, flags);
            if (n == 16) memcpy(dst, &bits, 2);
            else if (n == 32) memcpy(dst, &bits, 4);
            else memcpy(dst, &bits, 8);
            return;
        }
        }
    }
    for (Word i = 0; i < n;) {
        unsigned count = n - i < 8 ? (unsigned)(n - i) : 8;
        Word shift = flags & LITTLE ? i : n - i - count;
        unsigned chunk = shift < 64 ? (unsigned)(value >> shift) : value < 0 ? 255 : 0;
        put(out, pos + i, chunk, count);
        i += count;
    }
}

static Word number(FlBits b, Word n, Word flags) {
    uint64_t value = 0;
    if (!(b.start % 8) && (n == 8 || n == 16 || n == 32 || n == 64)) {
        const unsigned char *src = b.data + b.start / 8;
        if (n == 8) value = *src;
        else {
            if (n == 16) memcpy(&value, src, 2);
            else if (n == 32) memcpy(&value, src, 4);
            else memcpy(&value, src, 8);
            value = byte_order(value, n, flags);
        }
    } else for (Word i = 0; i < n;) {
        unsigned count = n - i < 8 ? (unsigned)(n - i) : 8;
        Word shift = flags & LITTLE ? i : n - i - count;
        if (shift < 64) value |= (uint64_t)fl_chunk(b, i, count) << shift;
        i += count;
    }
    if ((flags & SIGNED) && n > 0 && n < 64 && (value >> (n - 1))) value |= UINT64_MAX << n;
    return (Word)value;
}

Word fl_bit_array_push_int(Word acc, Word value, Word size, Word flags) {
    if (size <= 0) return acc;
    Word pos = fl_bits(acc).len, len;
    Word n = width(size, flags);
    FlBuffer buf = extend(acc, n, &len);
    write_number((unsigned char *)buf.data, pos, value, n, flags);
    return appended(&buf, len);
}

// Both readers defend the memory boundary: a bad internal call must never
// read beyond a slice.
Word fl_bit_array_int_at(Word input, Word offset, Word n, Word flags) {
    FlBits b = fl_bits(input);
    if (offset < 0 || n <= 0 || n > 64 || offset > b.len - n)
        fl_trap("bit_array", 0, 0, "invalid fixed read");
    b.start += offset;
    b.len -= offset;
    Word value = number(b, n, flags);
    fl_drop(input);
    return value;
}

Word fl_bit_array_part(Word input, Word offset, Word length) {
    Word size = fl_field_borrow(input, 2);
    if (offset < 0 || length < 0 || offset > size || length > size - offset) fl_trap("bit_array", 0, 0, "invalid view");
    Word part = length ? fl_make3(0, 1, fl_field(input, 0), fl_field_borrow(input, 1) + offset, length) : fl_bit_array_empty();
    fl_drop(input);
    return part;
}

Word fl_bit_array_float_to_bits(Word x) { return x; }
Word fl_bit_array_float_from_bits(Word x) { return x; }
