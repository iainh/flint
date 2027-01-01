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

#ifdef _WIN32
// The Microsoft C runtime has no memmem. Scan with memchr for each first
// byte; an empty needle matches at the start, as in glibc and musl.
static void *memmem(const void *haystack, size_t len, const void *needle, size_t n) {
    const char *s = haystack, *end = s + len;
    if (!n) return (void *)s;
    while (n <= (size_t)(end - s) && (s = memchr(s, *(const char *)needle, (size_t)(end - s) - n + 1))) {
        if (!memcmp(s, needle, n)) return (void *)s;
        s++;
    }
    return NULL;
}
#endif

static uint32_t scalar(const unsigned char *bytes, Word *offset) {
    // String is already valid UTF-8. Decode as in fl_bytes_decode, without
    // validating or allocating a Result per scalar.
    uint32_t cp = bytes[(*offset)++];
    if (cp >= 0x80) {
        int width = cp < 0xe0 ? 2 : cp < 0xf0 ? 3 : 4;
        cp &= 0x7f >> width;
        for (int i = 1; i < width; i++) cp = (cp << 6) | (bytes[(*offset)++] & 0x3f);
    }
    return cp;
}

static unsigned grapheme_properties(const unsigned char *bytes, Word *offset) {
    uint32_t cp = scalar(bytes, offset);
    if (cp >= 0x20 && cp < 0x7f) return GC_OTHER;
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

static Word clusters(const unsigned char *s, Word len) {
    Word n = 0;
    for (Word i = 0; i < len; i = next_grapheme(s, len, i)) n++;
    return n;
}

Word fl_string_length(Word text) {
    Word n = clusters((const unsigned char *)fl_bytes(text), fl_length(text));
    fl_drop(text);
    return n;
}

Word fl_string_slice(Word text, Word start, Word count) {
    const unsigned char *s = (const unsigned char *)fl_bytes(text);
    Word len = fl_length(text), at = 0;
    // Only negative offsets need a preliminary pass. Never add start and
    // count: both may be valid Ints even if their sum would overflow.
    if (start < 0) start += clusters(s, len);
    if (start < 0 || count <= 0) len = 0;
    while (at < len && start-- > 0) at = next_grapheme(s, len, at);
    Word end = at;
    while (end < len && count-- > 0) end = next_grapheme(s, len, end);
    Word part = fl_literal((const char *)s + at, end - at);
    fl_drop(text);
    return part;
}

Word fl_string_less_than(Word a, Word b) {
    // UTF-8 preserves scalar order. Compare explicit lengths so embedded
    // NULs do not terminate the comparison.
    Word n = fl_length(a), m = fl_length(b);
    int cmp = memcmp(fl_bytes(a), fl_bytes(b), n < m ? n : m);
    fl_drop(a);
    fl_drop(b);
    return cmp < 0 || (!cmp && n < m);
}

static int whitespace(uint32_t cp) {
    return (cp >= 9 && cp <= 13) || cp == 32 || cp == 0x85 || cp == 0xa0 ||
           cp == 0x1680 || (cp >= 0x2000 && cp <= 0x200a) || cp == 0x2028 ||
           cp == 0x2029 || cp == 0x202f || cp == 0x205f || cp == 0x3000;
}

Word fl_string_trim_start(Word text) {
    const unsigned char *s = (const unsigned char *)fl_bytes(text);
    Word start = 0, i = 0;
    while (i < fl_length(text) && whitespace(scalar(s, &i))) start = i;
    return start ? fl_suffix(text, start) : text;
}

Word fl_string_trim_end(Word text) {
    const unsigned char *s = (const unsigned char *)fl_bytes(text);
    Word len = fl_length(text), end = len;
    while (end > 0) {
        Word start = end - 1;
        uint32_t cp = s[start];
        if (cp >= 0x80) {
            // A non-ASCII final byte is a continuation. No four-byte
            // scalar belongs to Unicode White_Space.
            unsigned prev = s[--start];
            cp &= 0x3f;
            if (prev >= 0xc0) cp |= (prev & 0x1f) << 6;
            else {
                unsigned lead = s[--start];
                if (lead < 0xc0) break;
                cp |= ((lead & 0xf) << 12) | ((prev & 0x3f) << 6);
            }
        }
        if (!whitespace(cp)) break;
        end = start;
    }
    if (end == len) return text;
    Word result = fl_literal((const char *)s, end);
    fl_drop(text);
    return result;
}

typedef struct { uint32_t cp; char bytes[7]; } CaseMap;
typedef struct { uint32_t first, last; } CaseRange;
#include "case_data.h"
#define COUNT(a) (sizeof(a) / sizeof((a)[0]))

static int in_ranges(uint32_t cp, const CaseRange *ranges, size_t hi) {
    size_t lo = 0;
    while (lo < hi) {
        size_t mid = (lo + hi) / 2;
        if (cp < ranges[mid].first) hi = mid;
        else if (cp > ranges[mid].last) lo = mid + 1;
        else return 1;
    }
    return 0;
}

// Unicode's locale-independent Final_Sigma rule skips case-ignorable
// scalars on both sides. Only a capital sigma needs forward lookahead.
static int following_cased(const unsigned char *s, Word i, Word len) {
    while (i < len) {
        uint32_t cp = scalar(s, &i);
        if (!in_ranges(cp, case_ignorable, COUNT(case_ignorable)))
            return in_ranges(cp, cased, COUNT(cased));
    }
    return 0;
}

static Word change_case(Word text, int upper) {
    const CaseMap *map = upper ? upper_map : lower_map;
    const unsigned char *s = (const unsigned char *)fl_bytes(text);
    Word len = fl_length(text);
    FlBuffer out = {0};
    int before = 0;
    for (Word i = 0; i < len;) {
        Word start = i;
        uint32_t cp = scalar(s, &i);
        const char *bytes = (const char *)s + start;
        size_t size = i - start;
        size_t lo = 0, hi = upper ? COUNT(upper_map) : COUNT(lower_map);
        while (lo < hi) {
            size_t mid = (lo + hi) / 2;
            if (cp < map[mid].cp) hi = mid;
            else if (cp > map[mid].cp) lo = mid + 1;
            else {
                bytes = map[mid].bytes;
                if (!upper && cp == 0x3a3 && before && !following_cased(s, i, len)) bytes = "ς";
                size = strlen(bytes);
                break;
            }
        }
        if (!upper && !in_ranges(cp, case_ignorable, COUNT(case_ignorable)))
            before = in_ranges(cp, cased, COUNT(cased));
        if (out.len + size > out.cap && !fl_buffer_grow(&out, out.cap ? out.cap * 2 : len + 8))
            fl_trap("runtime", 0, 0, "out of memory");
        memcpy(out.data + out.len, bytes, size);
        out.len += size;
    }
    fl_drop(text);
    return fl_buffer_finish(&out);
}

Word fl_string_lowercase(Word text) { return change_case(text, 0); }
Word fl_string_uppercase(Word text) { return change_case(text, 1); }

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

Word fl_string_byte_slice(Word text, Word start, Word length) {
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
    while (start < len && n <= len - start) {
        const char *hit = n ? memmem(bytes + start, len - start, sep, n)
                            : bytes + next_grapheme((const unsigned char *)bytes, len, start);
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
    Word list = fl_make(0, 0, 0, NULL);
    if (n) {
        Word last = count ? fl_literal(bytes + start, len - start) : fl_copy(text);
        list = fl_make(1, 2, 3, (Word[]){last, list});
    }
    fl_drop(text);
    while (count) list = fl_make(1, 2, 3, (Word[]){parts[--count], list});
    free(parts);
    return list;
}
