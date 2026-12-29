#define _POSIX_C_SOURCE 200809L
#include "rt.h"
#include <inttypes.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct Header Header;
struct Header {
    union {
        _Atomic uint64_t refs;
        Header *next;
    };
    uint64_t mask;
};

typedef struct {
    Header header;
    Word tag;
    Word fields[];
} Box;

typedef struct {
    Header header;
    size_t len;
    char bytes[];
} String;

_Noreturn void fl_trap(const char *path, Word line, Word column, const char *reason) {
    fprintf(stderr, "%s:%" PRId64 ":%" PRId64 ": %s\n", path, line, column, reason);
    exit(70);
}

static void *allocate(size_t size, uint64_t mask) {
    Header *h = malloc(size);
    if (!h) fl_trap("runtime", 0, 0, "out of memory");
    atomic_init(&h->refs, 1);
    h->mask = mask;
    return h;
}

Word fl_copy(Word owner) {
    Header *h = (Header *)owner;
    uint64_t n = atomic_load_explicit(&h->refs, memory_order_relaxed);
    do {
        if (!n || n == UINT64_MAX) fl_trap("runtime", 0, 0, "invalid reference count");
    } while (!atomic_compare_exchange_weak_explicit(&h->refs, &n, n + 1,
                                                    memory_order_relaxed, memory_order_relaxed));
    return owner;
}

// DESIGN §22, after Lean 4.19 runtime/object.cpp. Only the last owner can
// overwrite refs. Acquire the earlier releases before writing that same word.
static void release(Header *h, Header **pending) {
    if (atomic_fetch_sub_explicit(&h->refs, 1, memory_order_acq_rel) != 1) return;
    if (!h->mask) {
        free(h);
        return;
    }
    h->next = *pending;
    *pending = h;
}

void fl_drop(Word owner) {
    Header *pending = NULL;
    release((Header *)owner, &pending);
    while (pending) {
        Box *box = (Box *)pending;
        pending = pending->next;
        // The mask describes slots, not distinct addresses. Aliases each own a reference.
        uint64_t mask = box->header.mask;
        for (size_t i = 0; mask; i++, mask >>= 1) {
            if (mask & 1) release((Header *)box->fields[i], &pending);
        }
        free(box);
    }
}

Word fl_make(Word tag, Word count, uint64_t mask, const Word *fields) {
    if (count < 0 || count > 64 || (count < 64 && (mask >> count)))
        fl_trap("runtime", 0, 0, "invalid box layout");
    size_t size = (size_t)count * sizeof(Word);
    Box *box = allocate(sizeof(Box) + size, mask);
    box->tag = tag;
    if (size) memcpy(box->fields, fields, size);
    return (Word)box;
}

Word fl_tag(Word box) { return ((Box *)box)->tag; }
Word fl_field(Word box, Word index) {
    // A pattern binding can outlive the matched box. Keep the box borrowed
    // while giving the caller its own reference to a managed field.
    Box *b = (Box *)box;
    Word value = b->fields[index];
    return (b->header.mask >> index) & 1 ? fl_copy(value) : value;
}

static String *new_string(size_t len) {
    if (len >= SIZE_MAX - sizeof(String)) fl_trap("runtime", 0, 0, "string too large");
    String *s = allocate(sizeof(String) + len + 1, 0);
    s->len = len;
    s->bytes[len] = 0;
    return s;
}

const char *fl_bytes(Word string) { return ((String *)string)->bytes; }
Word fl_length(Word string) { return (Word)((String *)string)->len; }

// Source literals are already UTF-8. Keep explicit lengths throughout: U+0000
// is valid text and must neither terminate output nor hide a decimal suffix.
Word fl_literal(const char *bytes, Word len) {
    String *s = new_string((size_t)len);
    if (len) memcpy(s->bytes, bytes, (size_t)len);
    return (Word)s;
}

Word fl_concat(Word a, Word b) {
    String *x = (String *)a, *y = (String *)b;
    if (x->len > SIZE_MAX - y->len) fl_trap("runtime", 0, 0, "string too large");
    String *s = new_string(x->len + y->len);
    memcpy(s->bytes, x->bytes, x->len);
    memcpy(s->bytes + x->len, y->bytes, y->len);
    fl_drop(a);
    fl_drop(b);
    return (Word)s;
}

Word fl_str_eq(Word a, Word b) {
    String *x = (String *)a, *y = (String *)b;
    Word equal = x->len == y->len && !memcmp(x->bytes, y->bytes, x->len);
    fl_drop(a);
    fl_drop(b);
    return equal;
}

static Word error_result(const char *message) {
    Word text = fl_literal(message, (Word)strlen(message));
    return fl_make(1, 1, 1, &text);
}

// RFC 3629 §4 restricts the second byte for four lead bytes, excluding
// overlong encodings, UTF-16 surrogates and values above U+10FFFF.
int fl_valid_utf8(const unsigned char *p, uint64_t len) {
    for (size_t i = 0; i < len;) {
        unsigned lead = p[i++];
        if (lead < 0x80) continue;
        if (lead < 0xc2 || lead > 0xf4) return 0;
        size_t tail = lead < 0xe0 ? 1 : lead < 0xf0 ? 2 : 3;
        if (len - i < tail) return 0;
        if ((lead == 0xe0 && p[i] < 0xa0) || (lead == 0xed && p[i] > 0x9f) ||
            (lead == 0xf0 && p[i] < 0x90) || (lead == 0xf4 && p[i] > 0x8f)) return 0;
        for (size_t j = 0; j < tail; j++) {
            if ((p[i++] & 0xc0) != 0x80) return 0;
        }
    }
    return 1;
}

Word fl_read_line(void) {
    char *line = NULL;
    size_t capacity = 0;
    ssize_t len = getline(&line, &capacity, stdin);
    if (len < 0 || ferror(stdin)) {
        free(line);
        return error_result(feof(stdin) ? "end of input" : "read failed");
    }
    if (len && line[len - 1] == '\n') {
        len--;
        if (len && line[len - 1] == '\r') len--;
    }
    if (!fl_valid_utf8((const unsigned char *)line, (size_t)len)) {
        free(line);
        return error_result("invalid UTF-8");
    }
    Word text = fl_literal(line, len);
    free(line);
    return fl_make(0, 1, 1, &text);
}

Word fl_parse(Word string) {
    String *s = (String *)string;
    int negative = s->len && s->bytes[0] == '-';
    size_t i = negative || (s->len && s->bytes[0] == '+');
    if (i == s->len) goto invalid;
    // Accumulate below zero so the minimum Int never needs a positive magnitude.
    Word limit = negative ? INT64_MIN : -INT64_MAX;
    Word value = 0;
    for (; i < s->len; i++) {
        int digit = s->bytes[i] - '0';
        if (digit < 0 || digit > 9 || value < (limit + digit) / 10) goto invalid;
        value = value * 10 - digit;
    }
    fl_drop(string);
    if (!negative) value = -value;
    return fl_make(0, 1, 0, &value);
invalid:
    fl_drop(string);
    return error_result("invalid integer");
}

Word fl_to_string(Word number) {
    char buf[21]; // sign, 19 decimal digits and terminator
    int len = snprintf(buf, sizeof buf, "%" PRId64, number);
    return fl_literal(buf, len);
}

static Word output(FILE *stream, Word string, int newline) {
    String *s = (String *)string;
    if (fwrite(s->bytes, 1, s->len, stream) != s->len ||
        (newline && fputc('\n', stream) == EOF) || fflush(stream) == EOF)
        fl_trap("runtime", 0, 0, "write failed");
    fl_drop(string);
    return 0;
}

Word fl_print(Word string) { return output(stdout, string, 0); }
Word fl_println(Word string) { return output(stdout, string, 1); }
Word fl_eprintln(Word string) { return output(stderr, string, 1); }

#ifndef FLINT_NO_MAIN
int main(void) { return (int)fl_main(); }
#endif
