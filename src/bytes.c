#include "rt.h"
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <io.h>
#else
#include <fcntl.h>
#include <unistd.h>
#endif
#if defined(__SSE2__)
#include <emmintrin.h>
#elif defined(__aarch64__) && defined(__ARM_NEON)
#include <arm_neon.h>
#endif

static Word invalid(Word owner) {
    fl_drop(owner);
    return fl_make(1, 1, 0, (Word[]){0}); // Error(Nil)
}

static Word ok_owned(Word value) {
    return fl_make(0, 1, 1, &value);
}

Word fl_bytes_read_stdin(Word count) {
    return fl_bytes_read_stdin_part(fl_literal("", 0), count, 0, 1);
}

enum { MORE, BLOCKED, FAILED };

// Classify a short read. The caller zeroed errno first, so a stale value
// cannot pass for EAGAIN. Clear the error indicator: left set, it would
// fail every later read_stdin* and io.read_line call. Keep end of input.
static int short_read(Word wait) {
    if (!ferror(stdin)) return FAILED;
    int error = errno;
    clearerr(stdin);
    if (error == EINTR) return wait ? MORE : BLOCKED;
    return !wait && (error == EAGAIN || error == EWOULDBLOCK) ? BLOCKED : FAILED;
}

#ifdef _WIN32
#ifdef __MINGW32__
// UCRT exports this from ucrtbase.dll. MinGW headers omit the declaration.
__declspec(dllimport) errno_t __cdecl _get_stream_buffer_pointers(FILE *, char ***, char ***, int **);
#endif

// Windows has no O_NONBLOCK for anonymous pipes. Count bytes stdio already
// buffered, then bytes waiting in the pipe, so a read of at most that many
// never blocks. Disk files never block. A console reports nothing ready.
static uint64_t ready(void) {
    char **base, **next;
    int *count;
    if (!_get_stream_buffer_pointers(stdin, &base, &next, &count) && count && *count > 0) return (uint64_t)*count;
    HANDLE in = (HANDLE)_get_osfhandle(_fileno(stdin));
    if (in == INVALID_HANDLE_VALUE) return 0;
    switch (GetFileType(in)) {
    case FILE_TYPE_DISK: return UINT64_MAX;
    case FILE_TYPE_PIPE: {
        DWORD available = 0;
        // A closed writer fails the peek. Report one byte so the read sees EOF.
        if (!PeekNamedPipe(in, NULL, 0, NULL, &available, NULL)) return GetLastError() == ERROR_BROKEN_PIPE;
        return available;
    }
    default: return 0;
    }
}
#endif

// A power of two, as in fl_writer_write. Polls that add a few bytes each
// then keep one allocation instead of copying the whole prefix every time.
static uint64_t room(uint64_t len, Word limit) {
    uint64_t cap = 4096;
    while (cap < len) cap *= 2;
    return cap < (uint64_t)limit ? cap : (uint64_t)limit;
}

Word fl_bytes_read_stdin_part(Word prefix, Word limit, Word line, Word wait) {
    if (limit < fl_length(prefix) || limit > 16 * 1024 * 1024) return invalid(prefix);
    if (limit == fl_length(prefix)) return ok_owned(prefix);
    // poll alone misses bytes already buffered by stdio. Drain those too,
    // restoring blocking mode before returning to the caller.
#ifdef _WIN32
    uint64_t available = wait ? UINT64_MAX : ready();
#else
    int flags = 0;
    if (!wait) {
        flags = fcntl(STDIN_FILENO, F_GETFL);
        if (flags < 0 || fcntl(STDIN_FILENO, F_SETFL, flags | O_NONBLOCK) < 0) return invalid(prefix);
    }
#endif
    // Take the first byte before touching prefix, so a poll that finds
    // nothing returns it unchanged without allocating.
    int status = MORE, c = EOF;
#ifdef _WIN32
    if (!available) status = BLOCKED;
    else if (available != UINT64_MAX) available--;
    if (status == MORE)
#endif
    do {
        errno = 0;
        c = getc(stdin);
    } while (c == EOF && (status = short_read(wait)) == MORE);
    FlBuffer buffer = {0};
    if (c != EOF) {
        // A blocking read either fills limit or fails, so reserve it at once.
        uint64_t want = wait && !line ? (uint64_t)limit : room(fl_length(prefix) + 1, limit);
        Word text = prefix;
        prefix = 0;
        if (!fl_buffer_reuse(&buffer, text, want)) status = FAILED;
        else buffer.data[buffer.len++] = (char)c;
    }
    while (status == MORE && buffer.len < (uint64_t)limit && !(line && c == '\n')) {
        if (buffer.len == buffer.cap && !fl_buffer_grow(&buffer, room(buffer.len + 1, limit))) {
            status = FAILED;
            break;
        }
        errno = 0;
#ifdef _WIN32
        if (!available && !(available = ready())) {
            status = BLOCKED;
            break;
        }
#endif
        if (line) {
#ifdef _WIN32
            if (available != UINT64_MAX) available--;
#endif
            c = getc(stdin);
            if (c != EOF) buffer.data[buffer.len++] = (char)c;
            else status = short_read(wait);
        } else {
            size_t want = buffer.cap - buffer.len;
#ifdef _WIN32
            if (want > available) want = (size_t)available;
            if (available != UINT64_MAX) available -= want;
#endif
            size_t n = fread(buffer.data + buffer.len, 1, want, stdin);
            buffer.len += n;
            if (n < want) status = short_read(wait);
        }
    }
#ifndef _WIN32
    if (!wait && fcntl(STDIN_FILENO, F_SETFL, flags) < 0) status = FAILED;
#endif
    if (status == FAILED) {
        free(buffer.storage);
        if (prefix) fl_drop(prefix);
        return fl_make(1, 1, 0, (Word[]){0}); // Error(Nil)
    }
    if (prefix) return ok_owned(prefix);
    // Keep the spare room for the next poll. A blocking read is complete.
    if (!wait) buffer.cap = buffer.len;
    return ok_owned(fl_buffer_finish(&buffer));
}

// Both types own the same immutable, length-delimited allocation (rt.h).
Word fl_bytes_from_string(Word text) { return text; }

Word fl_bytes_text(Word bytes) { return bytes; }

Word fl_bytes_valid_borrow(Word bytes) {
    return fl_valid_utf8((const unsigned char *)fl_bytes(bytes), fl_length(bytes));
}

Word fl_bytes_valid(Word bytes) {
    Word valid = fl_bytes_valid_borrow(bytes);
    fl_drop(bytes);
    return valid;
}

Word fl_bytes_length(Word bytes) {
    Word len = fl_length(bytes);
    fl_drop(bytes);
    return len;
}

Word fl_bytes_get_or_borrow(Word bytes, Word index, Word fallback) {
    if (index >= 0 && index < fl_length(bytes))
        return (unsigned char)fl_bytes(bytes)[index];
    return fallback;
}

Word fl_bytes_get_or(Word bytes, Word index, Word fallback) {
    Word value = fl_bytes_get_or_borrow(bytes, index, fallback);
    fl_drop(bytes);
    return value;
}

Word fl_bytes_skip_ascii_line_borrow(Word bytes, Word start) {
    const unsigned char *p = (const unsigned char *)fl_bytes(bytes);
    Word len = fl_length(bytes);
    // Comment mask (Bolfa, 2024, cited in compiler/src/lexer.fl). A high
    // bit already marks non-ASCII; set it for LF too. Never load past EOF.
#if defined(__SSE2__) || (defined(__aarch64__) && defined(__ARM_NEON))
    while (start >= 0 && len - start >= 16) {
#if defined(__SSE2__)
        __m128i x = _mm_loadu_si128((const __m128i *)(p + start));
        __m128i lf = _mm_cmpeq_epi8(x, _mm_set1_epi8('\n'));
        unsigned stop = _mm_movemask_epi8(_mm_or_si128(x, lf));
        if (stop) {
            start += __builtin_ctz(stop);
            break;
        }
#else
        uint8x16_t x = vld1q_u8(p + start);
        if (vmaxvq_u8(vorrq_u8(x, vceqq_u8(x, vdupq_n_u8('\n')))) >= 128) break;
#endif
        start += 16;
    }
#endif
    while (start >= 0 && start < len && p[start] < 128 && p[start] != '\n') start++;
    return start;
}

Word fl_bytes_skip_ascii_line(Word bytes, Word start) {
    Word end = fl_bytes_skip_ascii_line_borrow(bytes, start);
    fl_drop(bytes);
    return end;
}
