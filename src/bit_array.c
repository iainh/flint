#include "rt.h"
#include <string.h>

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

static Word total(Word a, Word b) {
    if (b < 0 || b > INT64_MAX - a) fl_trap("bit_array", 0, 0, "invalid segment size");
    return a + b;
}

// Make room for n more bits after acc's and consume acc. Like Erlang's
// writable binaries, a literal appends in place while it owns its bytes
// alone, keeping power-of-two spare room, so building it copies each byte
// O(1) times. A shared accumulator keeps its bytes: copy them instead. As in
// Perceus (Reinking et al., doi:10.1145/3453483.3454032), an accumulator that
// nobody else owns also lends its box to the result.
typedef struct { FlBuffer bytes; Word len, box; } Output;

static Output extend(Word acc, Word n) {
    FlBits a = fl_bits(acc);
    Output out = { .len = total(a.len, n) };
    uint64_t used = a.len / 8 + (a.len % 8 != 0), size = out.len / 8 + (out.len % 8 != 0);
    uint64_t cap = size <= 8 ? 8 : UINT64_C(1) << (64 - __builtin_clzll(size - 1));
    if (!a.start && (uint64_t)fl_length(fl_field_borrow(acc, 0)) == used) {
        Word *fields = fl_exclusive_fields(acc);
        if (fields) out.box = acc;
        if (!fl_buffer_reuse(&out.bytes, fields ? fields[0] : fl_take_field(acc, 0), cap))
            fl_trap("bit_array", 0, 0, "out of memory");
        // A view can end inside its last byte. Clear the bits after it.
        if (a.len % 8) out.bytes.data[used - 1] &= (char)(0xff00 >> (a.len % 8));
    } else {
        if (!fl_buffer_grow(&out.bytes, cap)) fl_trap("bit_array", 0, 0, "out of memory");
        memset(out.bytes.data, 0, used);
        copy_bits((unsigned char *)out.bytes.data, 0, a);
        fl_drop(acc);
    }
    memset(out.bytes.data + used, 0, size - used);
    out.bytes.len = size;
    return out;
}

static Word appended(Output *out) {
    out->bytes.cap = out->bytes.len; // keep the spare room for the next push
    Word bytes = fl_buffer_finish(&out->bytes);
    if (!out->box) return fl_make3(0, 1, bytes, 0, out->len);
    Word *fields = fl_exclusive_fields(out->box);
    fields[0] = bytes;
    fields[2] = out->len;
    return out->box;
}

// flint/bit_array calls these with a segment that exists, of up to 64 bits.
Word fl_bit_array_push_low(Word acc, Word value, Word n) {
    Word pos = fl_bits(acc).len;
    Output out = extend(acc, n);
    while (n) {
        unsigned count = n % 8 ? n % 8 : 8;
        n -= count;
        put((unsigned char *)out.bytes.data, pos, (unsigned)(value >> n), count);
        pos += count;
    }
    return appended(&out);
}

Word fl_bit_array_join(Word acc, Word value) {
    FlBits b = fl_bits(value);
    Word pos = fl_bits(acc).len;
    Output out = extend(acc, b.len);
    copy_bits((unsigned char *)out.bytes.data, pos, b);
    fl_drop(value);
    return appended(&out);
}

Word fl_bit_array_float_to_bits(Word x) { return x; }
Word fl_bit_array_float_from_bits(Word x) { return x; }
