#ifndef FLINT_WIN_TEXT_H
#define FLINT_WIN_TEXT_H
// Internal UTF-8 and UTF-16 conversions for fs_win.c and process_win.c.
// Flint strings are UTF-8; every Win32 call here uses the wide API so
// paths and arguments never pass through the ANSI code page.
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <stdlib.h>
#include "rt.h"

// Returns a NUL-terminated copy, or NULL for invalid UTF-8 or no memory.
static inline wchar_t *win_wide(const char *text, size_t len) {
    if (len > INT32_MAX) return NULL;
    int n = len ? MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, (int)len, NULL, 0) : 0;
    if (len && n <= 0) return NULL;
    wchar_t *out = malloc(((size_t)n + 1) * sizeof *out);
    if (!out) return NULL;
    if (n) MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, (int)len, out, n);
    out[n] = 0;
    return out;
}

// Returns an owned Flint string, or 0 when the text is not valid UTF-16.
static inline Word win_narrow(const wchar_t *text, size_t len) {
    if (len > INT32_MAX) return 0;
    if (!len) return fl_literal("", 0);
    int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text, (int)len, NULL, 0, NULL, NULL);
    if (n <= 0) return 0;
    char *buf = malloc((size_t)n);
    if (!buf) return 0;
    WideCharToMultiByte(CP_UTF8, 0, text, (int)len, buf, n, NULL, NULL);
    Word out = fl_literal(buf, n);
    free(buf);
    return out;
}
#endif
