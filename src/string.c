#define _GNU_SOURCE
#include "rt.h"
#include <stdlib.h>
#include <string.h>

Word fl_string_byte_length(Word text) {
    Word len = fl_length(text);
    fl_drop(text);
    return len;
}

Word fl_string_slice(Word text, Word start, Word length) {
    Word len = fl_length(text);
    const char *bytes = fl_bytes(text);
    // RFC 3629 §4: only continuation bytes start with 10. The runtime's
    // trailing zero makes the end of the buffer a valid boundary too.
    if (start < 0 || start > len || length < 0 || length > len - start ||
        (bytes[start] & 0xc0) == 0x80 || (bytes[start + length] & 0xc0) == 0x80) {
        fl_drop(text);
        return fl_make(1, 1, 0, (Word[]){0});
    }
    Word part = fl_literal(bytes + start, length);
    fl_drop(text);
    return fl_make(0, 1, 1, &part);
}

static Word matches(Word text, Word part, int suffix) {
    Word len = fl_length(text), n = fl_length(part);
    Word match = n <= len && !memcmp(fl_bytes(text) + (suffix ? len - n : 0), fl_bytes(part), n);
    fl_drop(text);
    fl_drop(part);
    return match;
}

Word fl_string_starts_with(Word text, Word prefix) { return matches(text, prefix, 0); }
Word fl_string_ends_with(Word text, Word suffix) { return matches(text, suffix, 1); }

Word fl_string_find(Word text, Word needle) {
    const char *bytes = fl_bytes(text);
    const char *hit = memmem(bytes, fl_length(text), fl_bytes(needle), fl_length(needle));
    Word result = fl_make(hit ? 0 : 1, 1, 0, (Word[]){hit ? hit - bytes : 0});
    fl_drop(text);
    fl_drop(needle);
    return result;
}

Word fl_string_split(Word text, Word separator) {
    const char *bytes = fl_bytes(text), *sep = fl_bytes(separator);
    Word len = fl_length(text), n = fl_length(separator);
    // Match forward so overlapping separators favour the leftmost match.
    // As in src/batch.c, build the immutable list backwards without recursion.
    size_t count = 0, capacity = 0;
    Word *parts = NULL;
    Word start = 0;
    while (n && n <= len - start) {
        const char *hit = memmem(bytes + start, len - start, sep, n);
        if (!hit) break;
        if (count == capacity) {
            if (capacity > SIZE_MAX / 2 / sizeof(Word)) fl_trap("runtime", 0, 0, "too many fields");
            capacity = capacity ? capacity * 2 : 16;
            parts = realloc(parts, capacity * sizeof(Word));
            if (!parts) fl_trap("runtime", 0, 0, "out of memory");
        }
        parts[count++] = fl_literal(bytes + start, (hit - bytes) - start);
        start = hit - bytes + n;
    }
    fl_drop(separator);
    Word last = text;
    if (count) {
        last = fl_literal(bytes + start, len - start);
        fl_drop(text);
    }
    Word list = fl_make(1, 2, 3, (Word[]){last, fl_make(0, 0, 0, NULL)});
    while (count) list = fl_make(1, 2, 3, (Word[]){parts[--count], list});
    free(parts);
    return list;
}

Word fl_string_hash(Word text) {
    // RFC 9923 §2: FNV-1a over the same bytes that fl_str_eq compares.
    const unsigned char *bytes = (const unsigned char *)fl_bytes(text);
    Word len = fl_length(text);
    uint64_t hash = UINT64_C(14695981039346656037);
    for (Word i = 0; i < len; i++) hash = (hash ^ bytes[i]) * UINT64_C(1099511628211);
    fl_drop(text);
    return (Word)hash;
}
