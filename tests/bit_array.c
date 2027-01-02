// cc -DFLINT_NO_MAIN tests/bit_array.c src/{runtime,bit_array}.c -o test-bit-array
#include "../src/rt.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <string.h>

enum { BITS = 1 };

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
    Word view = fl_bit_array_part(fl_copy(a), 0, 8);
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
    Word head = fl_bit_array_part(byte(fl_bit_array_empty(), 0xff), 0, 3);
    head = fl_bit_array_push_int(head, 0, 5, BITS);
    same(head, (const unsigned char *)"\xe0", 8);
    fl_drop(head);
    return 0;
}
