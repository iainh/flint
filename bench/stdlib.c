#define _POSIX_C_SOURCE 200809L
#include "rt.h"
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// GNU ld --wrap redirects undefined references in the linked objects, not
// allocations inside shared libc. Count requested bytes, not peak or live
// memory: realloc requests its entire new size even if it grows in place.
static uint64_t calls, requested;
void *__real_malloc(size_t);
void *__real_calloc(size_t, size_t);
void *__real_realloc(void *, size_t);

void *__wrap_malloc(size_t n) {
    calls++;
    requested += n;
    return __real_malloc(n);
}

void *__wrap_calloc(size_t n, size_t size) {
    calls++;
    requested += n * size;
    return __real_calloc(n, size);
}

void *__wrap_realloc(void *p, size_t n) {
    calls++;
    requested += n;
    return __real_realloc(p, n);
}

static uint64_t now(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) exit(1);
    return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

static void check(int ok, const char *reason) {
    if (!ok) {
        fprintf(stderr, "%s\n", reason);
        exit(1);
    }
}

int main(int argc, char **argv) {
    check(argc == 3, "expected operation and input length");
    const int get = !strcmp(argv[1], "get"), decode = !strcmp(argv[1], "decode");
    const int hash = !strcmp(argv[1], "hash"), writer = !strcmp(argv[1], "writer");
    check(get || decode || hash || writer || !strcmp(argv[1], "concat"), "unknown operation");
    Word len = atoll(argv[2]);
    check(len > 0 && len <= INT32_MAX, "invalid input length");
    char *input = malloc(len);
    check(input && fread(input, 1, len, stdin) == (size_t)len, "short input");

    // Prepare owned arguments outside the measurement. Each emitted line
    // represents one compiler write; both builders consume the same pieces.
    Word source = 0, count = 0, *lines = NULL;
    if (get || decode || hash) {
        source = fl_literal(input, len);
        if (!hash) source = fl_bytes_from_string(source);
    } else {
        for (Word i = 0; i < len; i++) count += input[i] == '\n';
        check(input[len - 1] == '\n' && (writer || count <= 2048), "invalid code fixture");
        lines = malloc(count * sizeof(Word));
        check(lines != NULL, "out of memory");
        Word start = 0, line = 0;
        for (Word i = 0; i < len; i++) {
            if (input[i] != '\n') continue;
            lines[line++] = fl_literal(input + start, i + 1 - start);
            start = i + 1;
        }
    }

    uint64_t checksum = 0;
    Word output = 0;
    calls = requested = 0;
    uint64_t start = now();
    if (get || decode) {
        for (Word i = 0; i < len; count++) {
            Word result = get ? fl_bytes_get(fl_copy(source), i) : fl_bytes_decode(fl_copy(source), i);
            check(fl_tag(result) == 0, "unexpected Error");
            // runtime.c: fl_field retains managed fields, including Ok's Rune.
            Word value = fl_field(result, 0);
            fl_drop(result);
            if (decode) {
                Word rune = value;
                value = fl_field(rune, 0);
                Word next = fl_field(rune, 1);
                fl_drop(rune);
                check(next > i && next <= len, "invalid next offset");
                i = next;
            } else {
                i++;
            }
            checksum = checksum * 31 + value;
        }
    } else if (hash) {
        checksum = (uint64_t)fl_string_hash(source);
        count = 1;
    } else {
        output = writer ? fl_writer_new() : fl_literal("", 0);
        for (Word i = 0; i < count; i++)
            output = writer ? fl_writer_write(output, lines[i]) : fl_concat(output, lines[i]);
        if (writer) output = fl_writer_finish(output);
    }
    uint64_t elapsed = now() - start;
    uint64_t allocations = calls, bytes = requested;
    if (get || decode) fl_drop(source);
    else if (hash) {
        // DESIGN §16 requires equal keys to hash alike. Check a separately
        // allocated copy and guard against a constant or prefix-only hash.
        check(checksum == (uint64_t)fl_string_hash(fl_literal(input, len)), "unstable hash");
        input[len - 1] = ' ';
        check(checksum != (uint64_t)fl_string_hash(fl_literal(input, len)), "hash missed suffix");
    } else {
        check(fl_length(output) == len && !memcmp(fl_bytes(output), input, len), "wrong output");
        fl_drop(output);
    }
    free(lines);
    free(input);
    printf("%" PRId64 ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 ",%" PRIu64 "\n",
           count, elapsed, allocations, bytes, checksum);
    return 0;
}
