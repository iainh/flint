#define _POSIX_C_SOURCE 200809L
#include "rt.h"
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#ifdef _WIN32
#define lock_stream _lock_file
#define unlock_stream _unlock_file
#else
#define lock_stream flockfile
#define unlock_stream funlockfile
#endif

// Lock per record, as getline(3) does, so a trap never holds stdin.
static int64_t next_line(char **line, size_t *size) {
    lock_stream(stdin);
    int64_t n = fl_getline(line, size, stdin);
    unlock_stream(stdin);
    return n;
}

// DESIGN §17: finish native stdin work before admitting any CPU work.
Word fl_task_read_ints(void) {
    Word *values = NULL;
    size_t len = 0, capacity = 0;
    char *line = NULL;
    size_t size = 0;
    int64_t n;
    while ((n = next_line(&line, &size)) >= 0) {
        // Keep explicit lengths so an embedded NUL cannot hide a suffix.
        for (int64_t i = 0; i < n;) {
            if (isspace((unsigned char)line[i])) {
                i++;
                continue;
            }
            int64_t start = i;
            while (i < n && !isspace((unsigned char)line[i])) i++;
            Word parsed = fl_parse(fl_literal(line + start, i - start));
            if (fl_tag(parsed)) {
                fl_drop(parsed);
                goto invalid;
            }
            if (len == capacity) {
                if (capacity > SIZE_MAX / sizeof *values / 2)
                    fl_trap("batch", 0, 0, "too many integers");
                capacity = capacity ? capacity * 2 : 16;
                values = realloc(values, capacity * sizeof *values);
                if (!values) fl_trap("batch", 0, 0, "out of memory");
            }
            values[len++] = fl_field(parsed, 0);
            fl_drop(parsed);
        }
    }
    if (ferror(stdin) || !feof(stdin)) goto invalid;
    free(line);
    // Only the tail is managed. Prepend backwards to preserve input order.
    Word list = fl_make(0, 0, 0, NULL);
    while (len) list = fl_make(1, 2, 2, (Word[]){values[--len], list});
    free(values);
    return fl_make(0, 1, 1, &list);

invalid:
    free(line);
    free(values);
    return fl_make(1, 1, 0, (Word[]){0});
}
