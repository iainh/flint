// cc -DFLINT_NO_MAIN tests/bit_array.c src/{runtime,bit_array}.c -o test-bit-array
#include "../src/rt.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <string.h>

enum { BITS = 1, LITTLE = 512, UTF16 = 2048 };

static Word ok(Word result) {
    assert(fl_tag(result) == 0);
    Word value = fl_field(result, 0);
    fl_drop(result);
    return value;
}

// Compare bit by bit, so views with any start offset work.
static void same(Word bits, const unsigned char *expected, Word len) {
    FlBits b = fl_bits(bits);
    assert(b.len == len);
    for (Word i = 0; i < len; i++)
        assert(fl_chunk(b, i, 1) == (expected[i / 8] >> (7 - i % 8) & 1u));
}

static Word byte(Word acc, Word value) { return fl_bit_array_push_int(acc, value, 8, BITS); }

int main(void) {
    // Grow one literal through many unaligned segments and capacity steps.
    // Build the expected bits independently, most significant bit first.
    static unsigned char expected[1 << 17];
    Word acc = fl_bit_array_empty(), len = 0;
    for (Word i = 0; len + 64 < (Word)sizeof expected * 8; i++) {
        Word n = 1 + i * 7 % 13, value = i * 2654435761;
        for (Word k = n - 1; k >= 0; k--, len++)
            if (value >> k & 1) expected[len / 8] |= 0x80 >> len % 8;
        acc = fl_bit_array_push_int(acc, value, n, BITS);
    }
    same(acc, expected, len);
    fl_drop(acc);

    // Appending never changes an array that has another owner.
    Word a = byte(byte(fl_bit_array_empty(), 0xab), 0x01);
    Word b = byte(fl_copy(a), 0xcd);
    Word view = ok(fl_bit_array_slice(fl_copy(a), 0, 1));
    Word c = byte(view, 0xef);
    a = byte(a, 0x23);
    same(a, (const unsigned char *)"\xab\x01\x23", 24);
    same(b, (const unsigned char *)"\xab\x01\xcd", 24);
    same(c, (const unsigned char *)"\xab\xef", 16);
    Word d = fl_bit_array_push_bits(fl_copy(b), fl_copy(b), -1, BITS);
    same(d, (const unsigned char *)"\xab\x01\xcd\xab\x01\xcd", 48);
    same(b, (const unsigned char *)"\xab\x01\xcd", 24);
    fl_drop(a);
    fl_drop(b);
    fl_drop(c);
    fl_drop(d);

    // An exclusive view that ends inside its byte still has the bits after
    // it in storage. A segment written there must not inherit them.
    Word pair = ok(fl_bit_array_read_bits(byte(fl_bit_array_empty(), 0xff), 3, BITS));
    Word head = fl_field(pair, 0);
    fl_drop(pair);
    head = fl_bit_array_push_int(head, 0, 5, BITS);
    same(head, (const unsigned char *)"\xe0", 8);
    fl_drop(head);

    // Codepoints at an unaligned position and as a UTF-16 surrogate pair.
    Word text = fl_bit_array_push_int(fl_bit_array_empty(), 5, 3, BITS);
    text = fl_bit_array_push_codepoint(text, fl_make1(0, 0, 0xe9), -1, 0);
    text = fl_bit_array_push_codepoint(text, fl_make1(0, 0, 0x1f600), -1, UTF16 | LITTLE);
    text = fl_bit_array_push_int(text, 0, 5, BITS);
    // 101, then C3 A9, then 3D D8 00 DE, then five zero bits.
    same(text, (const unsigned char *)"\xb8\x75\x27\xbb\x00\x1b\xc0", 56);
    fl_drop(text);
    Word word = fl_bit_array_push_codepoint(byte(fl_bit_array_empty(), 'A'), fl_make1(0, 0, 0xe9), -1, 0);
    Word string = ok(fl_bit_array_to_string(word));
    assert(fl_length(string) == 3 && !memcmp(fl_bytes(string), "A\xc3\xa9", 3));
    fl_drop(string);
    return 0;
}
