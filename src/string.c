#define _GNU_SOURCE
#include "rt.h"
#include <stdlib.h>
#include <string.h>

// Unicode 17 UAX #29, extended grapheme clusters. The low nibble is
// Grapheme_Cluster_Break (pictographs are otherwise Other); the upper
// bits record the independent Indic_Conjunct_Break property.
enum {
    GC_OTHER, GC_CR, GC_LF, GC_CONTROL, GC_EXTEND, GC_ZWJ, GC_RI,
    GC_PREPEND, GC_SPACINGMARK, GC_L, GC_V, GC_T, GC_LV, GC_LVT, GC_PICTOGRAPHIC,
    INCB_CONSONANT = 16, INCB_EXTEND = 32, INCB_LINKER = 64,
};
#include "grapheme_data.h"

static unsigned grapheme_properties(const unsigned char *bytes, Word *offset) {
    // String is already valid UTF-8. Decode as in fl_bytes_decode, without
    // validating or allocating a Result per scalar.
    uint32_t cp = bytes[(*offset)++];
    if (cp >= 0x20 && cp < 0x7f) return GC_OTHER;
    if (cp >= 0x80) {
        int width = cp < 0xe0 ? 2 : cp < 0xf0 ? 3 : 4;
        cp &= 0x7f >> width;
        for (int i = 1; i < width; i++) cp = (cp << 6) | (bytes[(*offset)++] & 0x3f);
    }
    // Hangul syllables repeat in blocks of one LV followed by 27 LVT.
    if (cp >= 0xac00 && cp <= 0xd7a3) return (cp - 0xac00) % 28 ? GC_LVT : GC_LV;
    size_t lo = 0, hi = sizeof grapheme_ranges / sizeof grapheme_ranges[0];
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (cp < grapheme_ranges[mid].first) hi = mid;
        else if (cp > grapheme_ranges[mid].last) lo = mid + 1;
        else return grapheme_ranges[mid].properties;
    }
    return GC_OTHER;
}

static Word next_grapheme(const unsigned char *bytes, Word len, Word start) {
    Word end = start;
    unsigned current = grapheme_properties(bytes, &end);
    int indic = 0, pictograph = 0, paired = 0;
    while (end < len) {
        Word next = end;
        unsigned following = grapheme_properties(bytes, &next);
        unsigned a = current & 15, b = following & 15;
        if (a == GC_CR && b == GC_LF) return next; // GB3
        if ((a >= GC_CR && a <= GC_CONTROL) || (b >= GC_CR && b <= GC_CONTROL)) break;

        // GB9c: remember a consonant, then at least one linker, across
        // any intervening InCB extends. GB11 skips only GCB extends.
        if (current & INCB_CONSONANT) indic = INCB_CONSONANT;
        else if (current & INCB_LINKER) {
            if (indic) indic = INCB_LINKER;
        } else if (!(current & INCB_EXTEND)) indic = 0;

        int join = (a == GC_L && (b == GC_L || b == GC_V || b == GC_LV || b == GC_LVT)) ||
                    ((a == GC_LV || a == GC_V) && (b == GC_V || b == GC_T)) ||
                    ((a == GC_LVT || a == GC_T) && b == GC_T) ||
                    b == GC_EXTEND || b == GC_ZWJ || b == GC_SPACINGMARK || a == GC_PREPEND ||
                    (indic == INCB_LINKER && (following & INCB_CONSONANT)) ||
                    (pictograph && a == GC_ZWJ && b == GC_PICTOGRAPHIC) ||
                    (!paired && a == GC_RI && b == GC_RI);
        if (!join) break;
        if (a != GC_EXTEND) pictograph = a == GC_PICTOGRAPHIC;
        paired = a == GC_RI && b == GC_RI;
        current = following;
        end = next;
    }
    return end;
}

Word fl_string_drop_start(Word text, Word count) {
    if (count <= 0) return text;
    const unsigned char *bytes = (const unsigned char *)fl_bytes(text);
    Word len = fl_length(text), offset = 0;
    while (offset < len && count-- > 0) offset = next_grapheme(bytes, len, offset);
    return fl_suffix(text, offset);
}

Word fl_string_drop_end(Word text, Word count) {
    if (count <= 0) return text;
    const unsigned char *bytes = (const unsigned char *)fl_bytes(text);
    Word len = fl_length(text), end = 0;
    // Keep end exactly count clusters behind the scan, without an offset array.
    for (Word i = 0; i < len; i = next_grapheme(bytes, len, i)) {
        if (count) count--;
        else end = next_grapheme(bytes, len, end);
    }
    Word result = fl_literal((const char *)bytes, end);
    fl_drop(text);
    return result;
}

Word fl_string_reverse(Word text) {
    const unsigned char *bytes = (const unsigned char *)fl_bytes(text);
    Word len = fl_length(text);
    FlBuffer result = {0};
    if (!fl_buffer_grow(&result, len)) fl_trap("runtime", 0, 0, "out of memory");
    for (Word start = 0; start < len;) {
        Word end = next_grapheme(bytes, len, start);
        memcpy(result.data + (len - end), bytes + start, end - start);
        start = end;
    }
    result.len = len;
    fl_drop(text);
    return fl_buffer_finish(&result);
}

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

Word fl_string_ends_with(Word text, Word part) {
    Word len = fl_length(text), n = fl_length(part);
    Word match = n <= len && !memcmp(fl_bytes(text) + (len - n), fl_bytes(part), n);
    fl_drop(text);
    fl_drop(part);
    return match;
}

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
