// cc -DFLINT_NO_MAIN tests/bit_array.c src/{runtime,bit_array}.c -o test-bit-array
#include "../src/rt.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <string.h>

// Compare bit by bit, so views with any start offset work.
static void same(Word bits, const unsigned char *expected, Word len) {
    FlBits b = fl_bits(bits);
    assert(b.len == len);
    for (Word i = 0; i < len; i++)
        assert(fl_chunk(b, i, 1) == (expected[i / 8] >> (7 - i % 8) & 1u));
}

static Word empty(void) { return fl_make3(0, 1, fl_literal("", 0), 0, 0); }
static Word byte(Word acc, Word value) { return fl_bit_array_push_low(acc, value, 8); }

// Consume bits and return a view of its first len.
static Word front(Word bits, Word len) {
    Word view = fl_make3(0, 1, fl_copy(fl_field_borrow(bits, 0)), 0, len);
    fl_drop(bits);
    return view;
}

int main(void) {
    // Grow one literal through many unaligned segments and capacity steps.
    // Build the expected bits independently, most significant bit first.
    static unsigned char expected[1 << 17];
    Word acc = empty(), len = 0;
    for (Word i = 0; len + 64 < (Word)sizeof expected * 8; i++) {
        Word n = 1 + i * 7 % 13, value = i * 2654435761;
        for (Word k = n - 1; k >= 0; k--, len++)
            if (value >> k & 1) expected[len / 8] |= 0x80 >> len % 8;
        acc = fl_bit_array_push_low(acc, value, n);
    }
    same(acc, expected, len);
    fl_drop(acc);

    // Appending never changes an array that has another owner.
    Word a = byte(byte(empty(), 0xab), 0x01);
    Word b = byte(fl_copy(a), 0xcd);
    Word view = front(fl_copy(a), 8);
    Word c = byte(view, 0xef);
    a = byte(a, 0x23);
    same(a, (const unsigned char *)"\xab\x01\x23", 24);
    same(b, (const unsigned char *)"\xab\x01\xcd", 24);
    same(c, (const unsigned char *)"\xab\xef", 16);
    Word d = fl_bit_array_join(fl_copy(b), fl_copy(b));
    same(d, (const unsigned char *)"\xab\x01\xcd\xab\x01\xcd", 48);
    same(b, (const unsigned char *)"\xab\x01\xcd", 24);
    fl_drop(a);
    fl_drop(b);
    fl_drop(c);
    fl_drop(d);

    // An exclusive view that ends inside its byte still has the bits after
    // it in storage. A segment written there must not inherit them.
    Word head = front(byte(empty(), 0xff), 3);
    head = fl_bit_array_push_low(head, 0, 5);
    same(head, (const unsigned char *)"\xe0", 8);
    fl_drop(head);
    return 0;
}
