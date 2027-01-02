// Compile separately from runtime.c without LTO. See conversions.md.
#define _POSIX_C_SOURCE 200809L
#include "rt.h"
#undef NDEBUG
#include <assert.h>
#include <inttypes.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

static uint64_t now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * UINT64_C(1000000000) + ts.tv_nsec;
}

int main(void) {
    // Measure the public consuming calls, including allocation and release.
    const Word values[] = {7, -42, 10001, INT64_MIN, INT64_MAX, -1234567890123456};
    for (int i = 0; i < 6; i++) {
        char buf[21];
        int len = snprintf(buf, sizeof buf, "%" PRId64, values[i]);
        Word text = fl_literal(buf, len);
        assert(fl_str_eq(fl_to_string(values[i]), fl_copy(text)));
        uint64_t start = now();
        for (int j = 0; j < 500000; j++) fl_drop(fl_to_string(values[i]));
        printf("format%d,%" PRIu64 "\n", i, now() - start);
        fl_drop(text);
    }
    static unsigned char input[65536];
    const char *patterns[] = {"0123456789abcdef", "var name = 12345; // comment π\n", "東京", "aπ"};
    for (int i = 0; i < 4; i++) {
        size_t len = 0, width = strlen(patterns[i]);
        while (len + width <= sizeof input) {
            memcpy(input + len, patterns[i], width);
            len += width;
        }
        uint64_t start = now();
        for (int j = 0; j < 512; j++) assert(fl_valid_utf8(input, len));
        printf("utf8%d,%" PRIu64 "\n", i, now() - start);
    }
}
