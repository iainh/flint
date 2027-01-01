#include "rt.h"
#include <string.h>

// The two front ends encode the unit in the low nine bits (1..256).
enum { LITTLE = 512, SIGNED = 1024, UTF16 = 2048, UTF32 = 4096 };

static Word width(Word size, Word flags) {
    Word unit = flags & 511;
    return unit && unit <= 256 && size >= 0 && size <= INT64_MAX / unit ? size * unit : -1;
}

static Word view(Word input, Word offset, Word len) {
    return fl_make3(0, 1, fl_field(input, 0), fl_field_borrow(input, 1) + offset, len);
}

static Word invalid(Word input) {
    fl_drop(input);
    return fl_make1(1, 0, 0);
}

static Word ok(Word value) { return fl_make1(0, 1, value); }

static Word matched(Word input, Word n, Word value, int managed) {
    Word tail = view(input, n, fl_bits(input).len - n);
    fl_drop(input);
    return ok(fl_make2(0, 2 | managed, value, tail));
}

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

Word fl_bit_array_byte_size(Word bits) {
    Word n = fl_bit_array_bit_size(bits);
    return n / 8 + (n % 8 != 0);
}

Word fl_bit_array_slice(Word bits, Word position, Word length) {
    Word bytes = fl_bits(bits).len / 8;
    if (position < 0 || position > bytes || length < -position || length > bytes - position) return invalid(bits);
    if (length < 0) { position += length; length = -length; }
    Word part = view(bits, position * 8, length * 8);
    fl_drop(bits);
    return ok(part);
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

Word fl_bit_array_read_bits(Word input, Word size, Word flags) {
    Word len = fl_bits(input).len;
    Word n = size == -1 ? len : width(size, flags);
    if (n < 0 || n > len || (size == -1 && (flags & 511) == 8 && n % 8)) return invalid(input);
    return matched(input, n, view(input, 0, n), 1);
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

// Gustafsson, Programming Efficiently with Binaries and Bit Strings (2007),
// §5.2: keep the match position instead of constructing intermediate views.
// The compiler guards the complete fixed prefix first. Defend the memory
// boundary here too: a bad internal call must never read beyond a slice.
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

Word fl_bit_array_tail_at(Word input, Word offset) {
    Word len = fl_field_borrow(input, 2);
    if (offset < 0 || offset > len) fl_trap("bit_array", 0, 0, "invalid fixed tail");
    Word tail = offset == len ? fl_bit_array_empty() : view(input, offset, len - offset);
    fl_drop(input);
    return tail;
}

Word fl_bit_array_read_int(Word input, Word size, Word flags) {
    FlBits b = fl_bits(input);
    Word n = width(size, flags);
    if (n < 0 || n > b.len) return invalid(input);
    return matched(input, n, number(b, n, flags), 0);
}

// IEEE 754 binary16 conversions in integer arithmetic. _Float16 casts call
// compiler-rt helpers (__truncdfhf2, __extendhfsf2) that MSVC links lack.
// Round once, to nearest even, directly from double as a cast does.
static uint16_t half_from_double(double d) {
    uint64_t x;
    memcpy(&x, &d, sizeof x);
    uint16_t sign = (uint16_t)(x >> 48) & 0x8000;
    int exp = (int)(x >> 52) & 0x7ff;
    uint64_t mant = x & ((UINT64_C(1) << 52) - 1);
    if (exp == 0x7ff) return sign | 0x7c00 | (mant ? 0x200 | (uint16_t)(mant >> 42) : 0);
    int e = exp - 1023 + 15;
    if (e >= 31) return sign | 0x7c00;
    uint64_t m = mant | (exp ? UINT64_C(1) << 52 : 0);
    int shift = e > 0 ? 42 : 43 - e; // subnormal halves count units of 2^-24
    if (shift > 53) return sign;     // below half the smallest subnormal
    uint64_t q = m >> shift, rest = m & ((UINT64_C(1) << shift) - 1), tie = UINT64_C(1) << (shift - 1);
    if (rest > tie || (rest == tie && (q & 1))) q++;
    // A rounding carry moves into the exponent, up to infinity.
    return sign | (uint16_t)(e > 0 ? ((uint64_t)(e - 1) << 10) + q : q);
}

static double double_from_half(uint16_t h) {
    uint64_t sign = (uint64_t)(h & 0x8000) << 48, mant = h & 0x3ff, x;
    int exp = (h >> 10) & 0x1f;
    if (exp == 0) {
        double d = (double)mant * 0x1p-24;
        return sign ? -d : d;
    }
    if (exp == 31) x = sign | UINT64_C(0x7ff) << 52 | mant << 42 | (mant ? UINT64_C(1) << 51 : 0);
    else x = sign | (uint64_t)(exp - 15 + 1023) << 52 | mant << 42;
    double d;
    memcpy(&d, &x, sizeof d);
    return d;
}

Word fl_bit_array_push_float(Word acc, Word value, Word size, Word flags) {
    double d;
    memcpy(&d, &value, sizeof d);
    switch (width(size, flags)) {
    case 16: { uint16_t h = half_from_double(d); memcpy(&value, &h, sizeof h); break; }
    case 32: { float f = (float)d; memcpy(&value, &f, sizeof f); break; }
    case 64: break;
    default: fl_trap("bit_array", 0, 0, "invalid float size");
    }
    return fl_bit_array_push_int(acc, value, size, flags);
}

Word fl_bit_array_read_float(Word input, Word size, Word flags) {
    FlBits b = fl_bits(input);
    Word n = width(size, flags);
    if ((n != 16 && n != 32 && n != 64) || n > b.len) return invalid(input);
    Word value = number(b, n, flags);
    double d;
    if (n == 16) { uint16_t h; memcpy(&h, &value, sizeof h); d = double_from_half(h); }
    else if (n == 32) { float f; memcpy(&f, &value, sizeof f); d = f; }
    else memcpy(&d, &value, sizeof d);
    memcpy(&value, &d, sizeof d);
    return matched(input, n, value, 0);
}

// Decode exactly one scalar. Bytes after it belong to the next pattern.
static int decode(FlBits b, Word flags, Word *scalar) {
    Word cp;
    int n;
    if (flags & UTF32) {
        if (b.len < 32) return 0;
        n = 32;
        cp = number(b, n, flags & LITTLE);
    } else if (flags & UTF16) {
        if (b.len < 16) return 0;
        n = 16;
        cp = number(b, n, flags & LITTLE);
        if (cp >= 0xd800 && cp <= 0xdbff) {
            if (b.len < 32) return 0;
            b.start += 16;
            Word low = number(b, 16, flags & LITTLE);
            if (low < 0xdc00 || low > 0xdfff) return 0;
            cp = 0x10000 + (cp - 0xd800) * 1024 + low - 0xdc00;
            n = 32;
        }
    } else {
        if (b.len < 8) return 0;
        unsigned char bytes[4];
        unsigned lead = bytes[0] = fl_chunk(b, 0, 8);
        int count = lead < 0x80 ? 1 : lead < 0xe0 ? 2 : lead < 0xf0 ? 3 : 4;
        n = count * 8;
        if (b.len < n) return 0;
        for (int i = 1; i < count; i++) bytes[i] = fl_chunk(b, 8 * i, 8);
        if (!fl_valid_utf8(bytes, count)) return 0;
        cp = count == 1 ? lead : lead & (0x7f >> count);
        for (int i = 1; i < count; i++) cp = (cp << 6) | (bytes[i] & 63);
    }
    if (cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff)) return 0;
    *scalar = cp;
    return n;
}

static int encode(unsigned char *out, Word cp, Word flags) {
    if (flags & UTF32) {
        write_number(out, 0, cp, 32, flags);
        return 4;
    }
    if (flags & UTF16) {
        if (cp < 0x10000) {
            write_number(out, 0, cp, 16, flags);
            return 2;
        }
        cp -= 0x10000;
        write_number(out, 0, 0xd800 + (cp >> 10), 16, flags);
        write_number(out, 16, 0xdc00 + (cp & 1023), 16, flags);
        return 4;
    }
    int count = cp < 128 ? 1 : cp < 2048 ? 2 : cp < 65536 ? 3 : 4;
    for (int i = count - 1; i; i--) {
        out[i] = 0x80 | (cp & 63);
        cp >>= 6;
    }
    out[0] = cp | (count == 1 ? 0 : count == 2 ? 0xc0 : count == 3 ? 0xe0 : 0xf0);
    return count;
}

static Word encoded_text(Word text, Word flags) {
    if (!(flags & (UTF16 | UTF32))) return fl_bit_array_from_string(text);
    Word len = fl_length(text);
    if (len > INT64_MAX / 32) fl_trap("bit_array", 0, 0, "input too large");
    FlBits src = {(const unsigned char *)fl_bytes(text), 0, len * 8};
    FlBuffer buf = allocate_bits(len * 32);
    buf.len = 0;
    while (src.len) {
        Word cp;
        int n = decode(src, 0, &cp);
        if (!n) fl_trap("bit_array", 0, 0, "invalid UTF-8 string");
        buf.len += encode((unsigned char *)buf.data + buf.len, cp, flags);
        src.start += n;
        src.len -= n;
    }
    fl_drop(text);
    return finish(&buf, buf.len * 8);
}

Word fl_bit_array_push_string(Word acc, Word text, Word size, Word flags) {
    (void)size;
    return fl_bit_array_push_bits(acc, encoded_text(text, flags), -1, 1);
}

Word fl_bit_array_push_codepoint(Word acc, Word value, Word size, Word flags) {
    (void)size;
    unsigned char bytes[4];
    int n = encode(bytes, fl_take_field(value, 0), flags);
    Word pos = fl_bits(acc).len, len;
    FlBuffer buf = extend(acc, 8 * n, &len);
    copy_bits((unsigned char *)buf.data, pos, (FlBits){bytes, 0, 8 * n});
    return appended(&buf, len);
}

Word fl_bit_array_read_codepoint(Word input, Word size, Word flags) {
    (void)size;
    Word cp;
    int n = decode(fl_bits(input), flags, &cp);
    if (!n) return invalid(input);
    return matched(input, n, fl_make1(0, 0, cp), 1);
}

Word fl_bit_array_read_string(Word input, Word text, Word flags) {
    Word prefix = encoded_text(text, flags);
    FlBits b = fl_bits(input), p = fl_bits(prefix);
    int match = fl_bits_prefix(b, p);
    fl_drop(prefix);
    if (!match) return invalid(input);
    Word tail = view(input, p.len, b.len - p.len);
    fl_drop(input);
    return ok(tail);
}
