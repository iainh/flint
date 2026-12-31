#include "rt.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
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

Word fl_bytes_read_stdin_part(Word prefix, Word limit, Word line, Word wait) {
    FlBuffer buffer = {0};
    if (limit < fl_length(prefix) || limit > 16 * 1024 * 1024) return invalid(prefix);
    if (limit == fl_length(prefix)) return ok_owned(prefix);
    if (!fl_buffer_grow(&buffer, limit))
        return invalid(prefix);
    buffer.len = fl_length(prefix);
    memcpy(buffer.data, fl_bytes(prefix), buffer.len);
    fl_drop(prefix);

    // poll alone misses bytes already buffered by stdio. Drain those too,
    // restoring blocking mode before returning to the caller.
    int flags = 0;
    if (!wait) {
        flags = fcntl(STDIN_FILENO, F_GETFL);
        if (flags < 0 || fcntl(STDIN_FILENO, F_SETFL, flags | O_NONBLOCK) < 0) goto failed;
    }
    if (line) {
        while (buffer.len < buffer.cap) {
            int c = getc(stdin);
            if (c == EOF) break;
            buffer.data[buffer.len++] = (char)c;
            if (c == '\n') break;
        }
    } else {
        buffer.len += fread(buffer.data + buffer.len, 1, buffer.cap - buffer.len, stdin);
    }
    int blocked = ferror(stdin) && (errno == EAGAIN || errno == EWOULDBLOCK);
    if (!wait && fcntl(STDIN_FILENO, F_SETFL, flags) < 0) goto failed;
    if (!wait && blocked) clearerr(stdin);
    if (ferror(stdin) || feof(stdin)) goto failed;
    return ok_owned(fl_buffer_finish(&buffer));
failed:
    free(buffer.storage);
    return fl_make(1, 1, 0, (Word[]){0}); // Error(Nil)
}

// Both types own the same immutable, length-delimited allocation (rt.h).
Word fl_bytes_from_string(Word text) { return text; }

Word fl_bytes_to_string(Word bytes) {
    if (!fl_valid_utf8((const unsigned char *)fl_bytes(bytes), fl_length(bytes)))
        return invalid(bytes);
    return ok_owned(bytes);
}

Word fl_bytes_length(Word bytes) {
    Word len = fl_length(bytes);
    fl_drop(bytes);
    return len;
}

Word fl_bytes_get(Word bytes, Word index) {
    // get_or consumes the buffer on either path. No octet can equal -1.
    Word value = fl_bytes_get_or(bytes, index, -1);
    if (value == -1) return fl_make(1, 1, 0, (Word[]){0}); // Error(Nil)
    return fl_make(0, 1, 0, &value);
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

Word fl_bytes_skip_ascii_word_borrow(Word bytes, Word start) {
    const unsigned char *p = (const unsigned char *)fl_bytes(bytes);
    Word len = fl_length(bytes);
    while (start >= 0 && start < len) {
        unsigned c = p[start];
        if ((c | 32) - 'a' >= 26 && c - '0' >= 10 && c != '_') break;
        start++;
    }
    return start;
}

Word fl_bytes_skip_ascii_word(Word bytes, Word start) {
    Word end = fl_bytes_skip_ascii_word_borrow(bytes, start);
    fl_drop(bytes);
    return end;
}

Word fl_bytes_skip_ascii_line(Word bytes, Word start) {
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
    fl_drop(bytes);
    return start;
}

Word fl_bytes_skip_spaces(Word bytes, Word start) {
    const char *p = fl_bytes(bytes);
    Word len = fl_length(bytes);
    while (start >= 0 && start < len && p[start] == ' ') start++;
    fl_drop(bytes);
    return start;
}

static const char *slice_data(Word bytes, Word start, Word length) {
    Word len = fl_length(bytes);
    if (start < 0 || start > len || length < 0 || length > len - start)
        return NULL;
    return fl_bytes(bytes) + start;
}

Word fl_bytes_slice(Word bytes, Word start, Word length) {
    const char *data = slice_data(bytes, start, length);
    if (!data) return invalid(bytes);
    Word slice = fl_literal(data, length);
    fl_drop(bytes);
    return ok_owned(slice);
}

Word fl_bytes_slice_utf8_or_empty(Word bytes, Word start, Word length) {
    // Like slice followed by to_string, apply RFC 3629 §4 only to the
    // selected bytes. Validate before copying so neither Result is needed.
    const char *data = slice_data(bytes, start, length);
    Word text = data && fl_valid_utf8((const unsigned char *)data, length)
        ? fl_literal(data, length) : fl_literal("", 0);
    fl_drop(bytes);
    return text;
}

Word fl_bytes_decode(Word bytes, Word offset) {
    Word len = fl_length(bytes);
    if (offset < 0 || offset >= len) return invalid(bytes);
    const unsigned char *p = (const unsigned char *)fl_bytes(bytes) + offset;
    // RFC 3629 §§3–4: validate just the candidate sequence before extracting
    // its payload bits. The runtime rejects illegal leads and non-scalars.
    Word width = p[0] < 0x80 ? 1 : p[0] < 0xe0 ? 2 : p[0] < 0xf0 ? 3 : 4;
    if (width > len - offset || !fl_valid_utf8(p, width)) return invalid(bytes);
    Word scalar = width == 1 ? p[0] : p[0] & (0x7f >> width);
    for (Word i = 1; i < width; i++) scalar = (scalar << 6) | (p[i] & 0x3f);
    fl_drop(bytes);
    return ok_owned(fl_make(0, 2, 0, (Word[]){scalar, offset + width}));
}

Word fl_bytes_from_list(Word items) {
    unsigned char *data = NULL;
    size_t len = 0, capacity = 0;
    while (fl_tag(items)) {
        Word value = fl_field(items, 0);
        if (value < 0 || value > 255) {
            free(data);
            return invalid(items);
        }
        if (len == capacity) {
            capacity = capacity ? capacity * 2 : 64;
            data = realloc(data, capacity);
            if (!data) fl_trap("runtime", 0, 0, "out of memory");
        }
        data[len++] = (unsigned char)value;
        Word tail = fl_field(items, 1);
        fl_drop(items);
        items = tail;
    }
    fl_drop(items);
    Word bytes = fl_literal((const char *)data, len);
    free(data);
    return ok_owned(bytes);
}
