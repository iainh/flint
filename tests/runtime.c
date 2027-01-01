// cc -DFLINT_NO_MAIN tests/runtime.c src/runtime.c -o test-runtime
#include "../src/rt.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <string.h>
#ifndef _WIN32
#include <sys/resource.h>
#endif
#include "compat.h"

#define TEXT(s) fl_literal(s, sizeof(s) - 1)

static void check_borrows(void) {
    Word box = fl_make(0, 2, 2, (Word[]){-7, TEXT("a\0b")});
    assert(fl_field_borrow(box, 0) == -7);
    Word field = fl_field_borrow(box, 1);
    Word other = TEXT("a\0c");
    assert(fl_str_eq_borrow(field, field));
    assert(!fl_str_eq_borrow(field, other));
    fl_drop(other);
    Word owned = fl_field(box, 1);
    fl_drop(box);
    assert(fl_str_eq(owned, TEXT("a\0b")));

    Word child = TEXT("alias");
    Word fields[64] = {child, -7};
    fields[63] = fl_copy(child);
    Word parent = fl_make(0, 64, (UINT64_C(1) << 63) | 1, fields);
    Word saved = fl_take_field(fl_copy(parent), 0);
    assert(fl_take_field(fl_copy(parent), 1) == -7);
    Word last = fl_take_field(parent, 63);
    assert(fl_str_eq(saved, TEXT("alias")));
    assert(fl_str_eq(last, TEXT("alias")));

    // Slots 0 and 63 own the same child. Slot 5 stays with the box.
    fields[0] = TEXT("alias");
    fields[63] = fl_copy(fields[0]);
    fields[5] = fl_copy(fields[0]);
    const uint64_t ends = (UINT64_C(1) << 63) | 1;
    for (int shared = 0; shared < 2; shared++) {
        for (int i = 0; i < 64; i++) if ((ends | 32) >> i & 1) fl_copy(fields[i]);
        Word both = fl_make(0, 64, ends | 32, fields);
        Word snapshot = shared ? fl_copy(both) : 0;
        fl_take_fields(both, ends);
        assert(fl_str_eq(fields[0], fields[63]));
        if (shared) {
            assert(fl_field_owned(snapshot, 0) && fl_field_owned(snapshot, 63));
            fl_drop(snapshot);
        }
    }
    // Each round gave back what it took: three references remain.
    fl_drop(fields[0]);
    fl_drop(fields[63]);
    assert(fl_str_eq(fields[5], TEXT("alias")));
}

static void check_release(void) {
    // rt.h: the final drop must stop at read-only leaves even when it
    // reaches them through the pending list or a managed array slot.
    static const uint64_t end[] = {UINT64_MAX, 0, 7};
    static const struct {
        uint64_t header[4];
        char bytes[4];
    } text = {{UINT64_MAX, 0, 0, 3}, "a\0b"};
    fl_drop(fl_array_new_managed(3, (Word)&text));
    assert(fl_str_eq(fl_copy((Word)&text), TEXT("a\0b")));
    Word chain = (Word)end;
    Word saved = 0;
    for (int i = 0; i < 200000; i++) {
        Word leaf = TEXT("leaf");
        Word fields[] = {leaf, i, chain, fl_copy(leaf)};
        chain = fl_make(3, 4, 13, fields);
        if (i == 99999) saved = fl_copy(chain);
    }
    // Both branches become pending before either is scanned. Only the
    // separately retained tail may survive the drop of the root.
    Word fields[64] = {chain, -1};
    fields[63] = fl_make(0, 1, 1, (Word[]){TEXT("right")});
    Word root = fl_make(UINT32_MAX, 64, (UINT64_C(1) << 63) | 1, fields);
    assert(fl_tag(root) == UINT32_MAX);
    fl_drop(root);
    assert(fl_tag(saved) == 3 && fl_field(saved, 1) == 99999);
    Word leaf = fl_field(saved, 3);
    fl_drop(saved);
    assert(fl_tag((Word)end) == 7);
    assert(fl_str_eq(leaf, TEXT("leaf")));
}

static void check_lists(void) {
    // DESIGN §22: fl_drop threads pending work through dead boxes. A frame
    // per tail would overflow this stack long before reaching the last cell.
    // The Windows main thread already has a fixed 1 MiB stack.
#ifndef _WIN32
    struct rlimit stack;
    assert(getrlimit(RLIMIT_STACK, &stack) == 0);
    if (stack.rlim_cur > 256 * 1024) stack.rlim_cur = 256 * 1024;
    assert(setrlimit(RLIMIT_STACK, &stack) == 0);
#endif
    Word list = fl_make(0, 0, 0, NULL);
    for (int i = 0; i < 1000000; i++)
        list = fl_make(1, 2, 2, (Word[]){i, list});
    fl_drop(list);

    // List(String) owns both fields. Retain a head across the last tail drop.
    Word tail = fl_make(1, 2, 3, (Word[]){TEXT("shared"), fl_make(0, 0, 0, NULL)});
    Word left = fl_make(1, 2, 3, (Word[]){TEXT("left"), fl_copy(tail)});
    Word right = fl_make(1, 2, 3, (Word[]){TEXT("right"), tail});
    fl_drop(left);
    Word saved = fl_field(right, 1);
    fl_drop(right);
    Word head = fl_field(saved, 0);
    fl_drop(saved);
    assert(fl_str_eq(head, TEXT("shared")));
}

static Word ok(Word result) {
    assert(fl_tag(result) == 0);
    Word value = fl_field(result, 0);
    fl_drop(result);
    return value;
}

static void check_index_error(Word result) {
    assert(fl_tag(result) == 1 && fl_field(result, 0) == 0);
    fl_drop(result);
}

static void check_arrays(void) {
    assert(fl_array_length(fl_array_new(INT64_MIN, 7)) == 0);
    assert(fl_array_length(fl_array_new_managed(0, TEXT("unused"))) == 0);
    check_index_error(fl_array_get(fl_array_new(0, 1), 0));
    check_index_error(fl_array_set(fl_array_new_managed(-1, TEXT("a")), 0, TEXT("b")));

    Word unique = fl_array_new_managed(2, TEXT("base"));
    assert(fl_array_set_or_keep(unique, 1, TEXT("edit")) == unique);
    Word snapshot = fl_copy(unique);
    assert(fl_array_set_or_keep(unique, INT64_MIN, TEXT("unused")) == unique);
    Word branch = fl_array_set_or_keep(unique, 0, TEXT("branch"));
    assert(branch != snapshot);
    assert(fl_str_eq(ok(fl_array_get(snapshot, 0)), TEXT("base")));
    assert(fl_str_eq(ok(fl_array_get(fl_copy(branch), 0)), TEXT("branch")));
    assert(fl_str_eq(ok(fl_array_get(branch, 1)), TEXT("edit")));

    Word original = fl_array_new(129, INT64_MIN);
    Word edited = ok(fl_array_set(fl_copy(original), 128, 42));
    edited = ok(fl_array_set(edited, 0, -7));
    Word len;
    const Word *data = fl_array_data(edited, &len);
    assert(len == 129 && data[0] == -7 && data[128] == 42);
    for (Word i = 1; i < 128; i++) assert(data[i] == INT64_MIN);
    assert(fl_array_length(edited) == 129);
    check_index_error(fl_array_get(fl_copy(original), -1));
    check_index_error(fl_array_get(fl_copy(original), 129));
    check_index_error(fl_array_set(fl_copy(original), INT64_MAX, 7));
    assert(ok(fl_array_get(original, 128)) == INT64_MIN);

    Word before = fl_array_new_managed(129, TEXT("old"));
    Word after = ok(fl_array_set(fl_copy(before), 128, TEXT("new")));
    assert(fl_str_eq(ok(fl_array_get(before, 128)), TEXT("old")));
    check_index_error(fl_array_set(fl_copy(after), -1, TEXT("unused")));
    // Replace a slot with its own value, then retain it across the last drop.
    Word same = ok(fl_array_get(fl_copy(after), 128));
    after = ok(fl_array_set(after, 128, same));
    assert(fl_str_eq(ok(fl_array_get(fl_copy(after), 64)), TEXT("old")));
    assert(fl_str_eq(ok(fl_array_get(after, 128)), TEXT("new")));

    // check_lists has already limited the stack to 256 KiB.
    Word chain = TEXT("end");
    for (int i = 0; i < 100000; i++)
        chain = fl_array_new_managed(2, fl_make(0, 1, 1, &chain));
    fl_drop(chain);
}

static void check_decimal(void) {
    assert(fl_str_eq(fl_to_string(0), TEXT("0")));
    assert(fl_str_eq(fl_to_string(INT64_MIN), TEXT("-9223372036854775808")));
    assert(fl_str_eq(fl_int_format_base(100020003, 10), TEXT("100020003")));
    const Word values[] = {INT64_MIN, INT64_MAX, -199, 0, 200};
    for (size_t i = 0; i < sizeof values / sizeof *values; i++) {
        Word result = fl_parse(fl_to_string(values[i]));
        assert(fl_tag(result) == 0 && fl_field(result, 0) == values[i]);
        fl_drop(result);
    }
    Word result = fl_parse(TEXT("+002"));
    assert(fl_tag(result) == 0 && fl_field(result, 0) == 2);
    fl_drop(result);
    Word bad[] = {TEXT(""), TEXT("-"), TEXT("+"), TEXT(" 1"), TEXT("2 "), TEXT("1\0x"),
                  TEXT("9223372036854775808"), TEXT("-9223372036854775809"), TEXT("-92233720368547758080")};
    for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) {
        result = fl_parse(bad[i]);
        assert(fl_tag(result) == 1 && fl_field(result, 0) == 0);
        fl_drop(result);
    }
    assert(fl_int_random(0) == 0 && fl_int_random(1) == 0 && fl_int_random(-1) == -1);
    assert(fl_int_random(INT64_MIN) < 0 && fl_int_random(INT64_MAX) >= 0);
}

static void check_lines(void) {
    unsigned char bytes[48];
    for (size_t i = 16; i < 32; i++) {
        memset(bytes, 'a', sizeof bytes);
        bytes[i] = 0xc2;
        assert(!fl_valid_utf8(bytes, sizeof bytes));
        bytes[i + 1] = 0x80;
        assert(fl_valid_utf8(bytes, sizeof bytes));
    }
    const char input[] = "\n\xc2\x80\0\xe0\xa0\x80\xf4\x8f\xbf\xbf\r\n"
                         "\xc0\x80\n\xe0\x80\x80\n\xed\xa0\x80\n\xf0\x80\x80\x80\n"
                         "\xf4\x90\x80\x80\n\xc2\n\xe1x\x80\nlast";
    int fds[2];
    assert(pipe(fds) == 0);
    assert(write(fds[1], input, sizeof input - 1) == sizeof input - 1);
    close(fds[1]);
    assert(dup2(fds[0], STDIN_FILENO) == STDIN_FILENO);
    close(fds[0]);
    Word expected[] = {TEXT(""), TEXT("\xc2\x80\0\xe0\xa0\x80\xf4\x8f\xbf\xbf"),
                       0, 0, 0, 0, 0, 0, 0, TEXT("last"), 0};
    for (size_t i = 0; i < sizeof expected / sizeof *expected; i++) {
        Word result = fl_read_line();
        assert(fl_tag(result) == !expected[i]);
        if (expected[i]) assert(fl_str_eq(fl_field(result, 0), expected[i]));
        fl_drop(result);
    }
}

static void check_writer(void) {
    assert(fl_str_eq(fl_writer_finish(fl_writer_new()), TEXT("")));
    Word prefix = fl_writer_write(fl_writer_new(), TEXT("a\0"));
    Word snapshot = fl_writer_finish(fl_copy(prefix));
    Word left = fl_writer_write(fl_copy(prefix), TEXT("b"));
    Word right = fl_writer_write(prefix, TEXT("c"));
    assert(fl_str_eq(snapshot, TEXT("a\0")));
    assert(fl_str_eq(fl_writer_finish(left), TEXT("a\0b")));
    assert(fl_str_eq(fl_writer_finish(right), TEXT("a\0c")));
    // A finished snapshot may itself be appended to its original writer.
    Word line = fl_writer_write(fl_writer_new(), TEXT("x"));
    for (int i = 0; i < 7; ++i) line = fl_writer_write(line, fl_writer_finish(fl_copy(line)));
    Word doubled = fl_writer_finish(line);
    assert(fl_length(doubled) == 128 && fl_bytes(doubled)[128] == 0);
    for (int i = 0; i < 128; ++i) assert(fl_bytes(doubled)[i] == 'x');
    fl_drop(doubled);
    Word w = fl_writer_new();
    for (int i = 0; i < 100000; ++i) w = fl_writer_write(w, TEXT("xyz"));
    Word text = fl_writer_finish(w);
    assert(fl_length(text) == 300000);
    for (int i = 0; i < 300000; ++i) assert(fl_bytes(text)[i] == "xyz"[i % 3]);
    fl_drop(text);
}

// DESIGN §22: an external object runs its hook once, after the last
// reference, including when it is a managed field of a released box or
// is taken out of one. Field zero stays an ordinary scalar.
static int hooks;
static void hook(void *data) { hooks += *(int *)data; }

static void check_external(void) {
    int weight = 1;
    Word e = fl_external_new(42, hook, &weight);
    assert(fl_tag(e) == 0 && fl_field_borrow(e, 0) == 42 && fl_external_data(e) == &weight);
    fl_drop(fl_copy(e));
    assert(hooks == 0);
    Word box = fl_make(3, 2, 2, (Word[]){7, e});
    assert(fl_field_owned(box, 1) && !fl_field_owned(box, 0));
    fl_drop(box);
    assert(hooks == 1);
    Word kept = fl_make(0, 1, 1, (Word[]){fl_external_new(9, hook, &weight)});
    Word taken = fl_take_field(kept, 0);
    assert(hooks == 1 && fl_field_borrow(taken, 0) == 9);
    fl_drop(taken);
    assert(hooks == 2);
}

int main(void) {
    check_borrows();
    check_external();
    check_writer();
    check_release();
    check_lists();
    check_arrays();
    check_decimal();
    check_lines();
    assert(fl_str_eq(fl_concat(TEXT("a\0"), TEXT("b")), TEXT("a\0b")));
    assert(!fl_str_eq(TEXT("a\0b"), TEXT("a\0c")));
    return 0;
}
