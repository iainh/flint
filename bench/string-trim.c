// Build both versions as described in string-trim.md.
#define _POSIX_C_SOURCE 200809L
#include "rt.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static size_t calls, bytes;
void *__real_malloc(size_t);
void *__wrap_malloc(size_t n) {
    calls++;
    bytes += n;
    return __real_malloc(n);
}

static uint64_t now(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) abort();
    return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

static void run(const char *name, const char *unit, int repeats, const char *tail, Word kept) {
    char data[65536];
    size_t n = strlen(unit), len = n * repeats + strlen(tail);
    assert(len <= sizeof data);
    for (int i = 0; i < repeats; i++) memcpy(data + i * n, unit, n);
    memcpy(data + repeats * n, tail, strlen(tail));
    Word input = fl_literal(data, len);
    assert(fl_str_eq(fl_string_trim_end(fl_copy(input)), fl_literal(data, kept)));
    int iterations = len > 1024 ? 512 : 250000;
    calls = bytes = 0;
    uint64_t start = now();
    for (int i = 0; i < iterations; i++) fl_drop(fl_string_trim_end(fl_copy(input)));
    uint64_t elapsed = now() - start;
    printf("%s %.3f %zu %zu\n", name, (double)elapsed / iterations, calls / iterations, bytes / iterations);
    fl_drop(input);
}

int main(void) {
    run("empty", "", 0, "", 0);
    run("clean", "const answer = 42;", 1, "", 18);
    run("line", "const answer = 42;", 1, "\r\n", 18);
    run("mixed", "café🍁", 4096, "\u3000\n", 36864);
    run("spaces", " ", 32768, "", 0);
    run("wide", "\u3000", 16384, "", 0);
}
