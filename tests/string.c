// cc -DFLINT_NO_MAIN tests/string.c src/string.c src/runtime.c -o test-string
#include "../src/rt.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <string.h>

#define TEXT(s) fl_literal(s, sizeof(s) - 1)

static Word ok(Word result) {
    assert(fl_tag(result) == 0);
    Word value = fl_field(result, 0);
    fl_drop(result);
    return value;
}

static void error_nil(Word result) {
    assert(fl_tag(result) == 1 && fl_field(result, 0) == 0);
    fl_drop(result);
}

static Word take(Word list, Word expected) {
    assert(fl_tag(list) == 1);
    Word head = fl_field(list, 0), tail = fl_field(list, 1);
    fl_drop(list);
    assert(fl_str_eq(head, expected));
    return tail;
}

static void end(Word list) {
    assert(fl_tag(list) == 0);
    fl_drop(list);
}

int main(void) {
    Word text = fl_concat(TEXT("é\0"), TEXT("🍁z"));
    assert(fl_string_byte_length(fl_copy(text)) == 8);
    assert(fl_str_eq(ok(fl_string_byte_slice(fl_copy(text), 2, 5)), TEXT("\0🍁")));
    assert(fl_str_eq(ok(fl_string_byte_slice(fl_copy(text), 8, 0)), TEXT("")));
    error_nil(fl_string_byte_slice(fl_copy(text), 1, 1));
    error_nil(fl_string_byte_slice(fl_copy(text), 3, 3));
    error_nil(fl_string_byte_slice(fl_copy(text), 4, 0));
    error_nil(fl_string_byte_slice(fl_copy(text), -1, 1));
    error_nil(fl_string_byte_slice(fl_copy(text), 0, -1));
    error_nil(fl_string_byte_slice(fl_copy(text), 9, 0));
    error_nil(fl_string_byte_slice(fl_copy(text), 7, INT64_MAX));

    Word clusters = TEXT("e\u0301👩🏽‍💻🇨🇦\r\n");
    assert(fl_str_eq(fl_string_drop_start(fl_copy(clusters), 2), TEXT("🇨🇦\r\n")));
    assert(fl_str_eq(fl_string_drop_end(fl_copy(clusters), 2), TEXT("e\u0301👩🏽‍💻")));
    assert(fl_str_eq(fl_string_drop_start(fl_copy(clusters), INT64_MIN), fl_copy(clusters)));
    assert(fl_str_eq(fl_string_drop_end(fl_copy(clusters), 0), fl_copy(clusters)));
    assert(fl_str_eq(fl_string_drop_start(fl_copy(clusters), 4), TEXT("")));
    assert(fl_str_eq(fl_string_drop_end(fl_copy(clusters), INT64_MAX), TEXT("")));
    assert(fl_str_eq(fl_string_reverse(clusters), TEXT("\r\n🇨🇦👩🏽‍💻e\u0301")));
    assert(fl_str_eq(fl_string_reverse(fl_copy(text)), TEXT("z🍁\0é")));
    assert(fl_str_eq(fl_string_reverse(TEXT("stressed")), TEXT("desserts")));
    assert(fl_str_eq(fl_string_reverse(TEXT("")), TEXT("")));
    assert(fl_str_eq(fl_string_reverse(TEXT("각क्ष")), TEXT("क्ष각")));
    assert(fl_str_eq(fl_string_drop_end(TEXT("🇨🇦🇺"), 1), TEXT("🇨🇦")));

    assert(fl_str_eq(fl_string_trim_end(TEXT("")), TEXT("")));
    assert(fl_str_eq(fl_string_trim_end(TEXT("\u3000\xc2\x85\t\r\n")), TEXT("")));
    assert(fl_str_eq(fl_string_trim_end(TEXT(" é\0🍁\u00a0\u200a ")), TEXT(" é\0🍁")));
    assert(fl_str_eq(fl_string_trim_end(TEXT("x \0\n")), TEXT("x \0")));
    assert(fl_str_eq(fl_string_trim_end(TEXT("x \u200b")), TEXT("x \u200b")));

    assert(fl_string_starts_with(fl_copy(text), TEXT("é\0")));
    assert(!fl_string_starts_with(fl_copy(text), TEXT("é\0x")));
    assert(fl_string_ends_with(fl_copy(text), TEXT("🍁z")));
    assert(!fl_string_ends_with(fl_copy(text), TEXT("é")));
    assert(!fl_string_ends_with(TEXT("a"), TEXT("ba")));
    assert(fl_string_starts_with(fl_copy(text), TEXT("")));
    assert(fl_string_ends_with(fl_copy(text), TEXT("")));
    assert(ok(fl_string_find(fl_copy(text), TEXT("🍁"))) == 3);
    assert(ok(fl_string_find(TEXT("ababa"), TEXT("ba"))) == 1);
    assert(ok(fl_string_find(TEXT(""), TEXT(""))) == 0);
    error_nil(fl_string_find(fl_copy(text), TEXT("\0z")));

    assert((uint64_t)fl_string_hash(TEXT("foobar")) == UINT64_C(0x85944171f73967e8));
    assert(fl_string_hash(fl_copy(text)) == fl_string_hash(TEXT("é\0🍁z")));
    assert(fl_string_hash(fl_copy(text)) != fl_string_hash(TEXT("é\0🍁x")));

    Word list = fl_string_split(text, TEXT("\0"));
    list = take(list, TEXT("é"));
    end(take(list, TEXT("🍁z")));
    list = fl_string_split(TEXT("éxéé"), TEXT("é"));
    list = take(list, TEXT(""));
    list = take(list, TEXT("x"));
    list = take(list, TEXT(""));
    end(take(list, TEXT("")));
    list = fl_string_split(TEXT("aaa"), TEXT("aa"));
    end(take(take(list, TEXT("")), TEXT("a")));
    list = fl_string_split(TEXT("ae\u0301"), TEXT(""));
    end(take(take(list, TEXT("a")), TEXT("e\u0301")));
    end(fl_string_split(TEXT(""), TEXT("")));
    end(take(fl_string_split(TEXT(""), TEXT(",")), TEXT("")));
    char commas[4096];
    memset(commas, ',', sizeof commas);
    list = fl_string_split(fl_literal(commas, sizeof commas), TEXT(","));
    for (size_t i = 0; i <= sizeof commas; i++) list = take(list, TEXT(""));
    end(list);
    return 0;
}
