#include "rt.h"
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>

// Serial only. As in bench/stdlib.c, count full requests, including the new
// size of realloc even when the allocator grows the block in place.
typedef struct {
    uint64_t calls, allocations, bytes;
} Counts;

static Counts other, *active = &other;
static Counts by_malloc, by_calloc, by_realloc;

static void request(Counts *allocator, size_t size) {
    allocator->allocations++;
    allocator->bytes += size;
    active->allocations++;
    active->bytes += size;
}

void *__real_malloc(size_t);
void *__real_calloc(size_t, size_t);
void *__real_realloc(void *, size_t);

void *__wrap_malloc(size_t n) {
    request(&by_malloc, n);
    return __real_malloc(n);
}

void *__wrap_calloc(size_t n, size_t size) {
    request(&by_calloc, n * size);
    return __real_calloc(n, size);
}

void *__wrap_realloc(void *p, size_t n) {
    request(&by_realloc, n);
    return __real_realloc(p, n);
}

// Count nested calls, but charge allocations only to the outermost wrapped
// operation. For example, src/bytes.c boxes a get result with fl_make.
#define WRAP(name, params, args)                   \
    static Counts by_##name;                       \
    Word __real_##name params;                     \
    Word __wrap_##name params {                    \
        Counts *previous = active;                 \
        by_##name.calls++;                         \
        if (active == &other) active = &by_##name; \
        Word result = __real_##name args;          \
        active = previous;                         \
        return result;                             \
    }

WRAP(fl_literal, (const char *s, Word n), (s, n))
WRAP(fl_make, (Word tag, Word n, uint64_t mask, const Word *fields), (tag, n, mask, fields))
WRAP(fl_bytes_get, (Word b, Word i), (b, i))
WRAP(fl_bytes_get_or, (Word b, Word i, Word fallback), (b, i, fallback))
WRAP(fl_bytes_get_or_borrow, (Word b, Word i, Word fallback), (b, i, fallback))
WRAP(fl_bytes_slice, (Word b, Word i, Word n), (b, i, n))
WRAP(fl_bytes_slice_utf8_or_empty, (Word b, Word i, Word n), (b, i, n))
WRAP(fl_field_borrow, (Word box, Word i), (box, i))
WRAP(fl_str_eq_borrow, (Word a, Word b), (a, b))
WRAP(fl_bytes_decode, (Word b, Word i), (b, i))
WRAP(fl_copy, (Word owner), (owner))
WRAP(fl_str_eq, (Word a, Word b), (a, b))

static Counts by_fl_drop;
void __real_fl_drop(Word);
void __wrap_fl_drop(Word owner) {
    Counts *previous = active;
    by_fl_drop.calls++;
    if (active == &other) active = &by_fl_drop;
    __real_fl_drop(owner);
    active = previous;
}

static void report(const char *name, Counts row) {
    printf("%s,%" PRIu64 ",%" PRIu64 ",%" PRIu64 "\n", name, row.calls, row.allocations, row.bytes);
}

// runtime.c's main sets up args before calling the generated entry point.
Word __real_fl_entry(void);
Word __wrap_fl_entry(void) {
    Word result = __real_fl_entry();
#define REPORT(name) report(#name, by_##name)
    REPORT(malloc);
    REPORT(calloc);
    REPORT(realloc);
    REPORT(fl_literal);
    REPORT(fl_make);
    REPORT(fl_bytes_get);
    REPORT(fl_bytes_get_or);
    REPORT(fl_bytes_get_or_borrow);
    REPORT(fl_bytes_slice);
    REPORT(fl_bytes_slice_utf8_or_empty);
    REPORT(fl_field_borrow);
    REPORT(fl_str_eq_borrow);
    REPORT(fl_bytes_decode);
    REPORT(fl_copy);
    REPORT(fl_drop);
    REPORT(fl_str_eq);
    report("other", other);
    return result;
}
