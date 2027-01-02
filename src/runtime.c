#define _GNU_SOURCE
#include "rt.h"
#include <errno.h>
#include <inttypes.h>
#include <math.h>
#include <stddef.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <bcrypt.h>
#include <fcntl.h>
#include <io.h>
#include <shellapi.h>
// UCRT stdio locks. UCRT also provides pow, exp and log in its own DLL.
#define lock_stream _lock_file
#define unlock_stream _unlock_file
#define getc_locked _getc_nolock
#else
#include <sys/random.h>
#define lock_stream flockfile
#define unlock_stream funlockfile
#define getc_locked getc_unlocked
#endif
#ifdef __GLIBC__
#include <dlfcn.h>
#include <pthread.h>
#endif

typedef struct Header Header;
struct Header {
    union {
        _Atomic uint64_t refs;
        Header *next;
    };
    uint64_t mask;
    // model.zig gives each constructor a u32 tag. Sharing the final word
    // with the array flag saves one word per box without reducing the mask.
    uint32_t tag;
    _Bool managed_array;
    // FL_KIND_BOX or FL_KIND_EXTERNAL (rt.h). Both emitters zero-extend the
    // tag into this word, so every constant they emit is an ordinary box.
    uint8_t kind;
    unsigned char size_log2; // rounded allocation charge, in existing padding
};

typedef struct {
    Header header;
    Word len;
    Word data[];
} Array;

typedef struct {
    Header header;
    Word fields[];
} Box;

typedef struct {
    Header header;
    size_t len;
    char bytes[];
} String;

// Keep the read-only object layout in rt.h in step with both emitters.
_Static_assert(offsetof(Header, tag) == 16 && offsetof(Header, managed_array) == 20, "tag and array flag ABI");
_Static_assert(offsetof(Header, kind) == 21 && sizeof(Header) == 24, "object kind ABI");

// DESIGN §22: a runtime control block, such as a channel endpoint, looks
// like a one-field box to Flint code. Field zero is a scalar identity, so
// equality, hashing and inspection compare endpoints rather than pointers.
// The hook runs once, after the last reference, and never under a lock
// that the runtime holds for the drop: fl_drop is only called by the owner.
typedef struct {
    Header header;
    Word id;
    void (*release)(void *);
    void *data;
} External;
_Static_assert(offsetof(Box, fields) == 24, "constant box ABI");
_Static_assert(offsetof(String, len) == 24 && offsetof(String, bytes) == 32, "literal ABI");
_Static_assert(offsetof(Array, len) == 24, "array length ABI");

_Noreturn void fl_trap(const char *path, Word line, Word column, const char *reason) {
    fprintf(stderr, "%s:%" PRId64 ":%" PRId64 ": %s\n", path, line, column, reason);
    exit(70);
}

static void init_header(Header *h, uint64_t mask) {
    atomic_init(&h->refs, 1);
    h->mask = mask;
    h->managed_array = 0;
    h->kind = FL_KIND_BOX;
}

static unsigned char size_log2(size_t size) {
    return (unsigned char)(64 - __builtin_clzll(size - 1));
}

static void *allocate(size_t size, uint64_t mask) {
    Header *h = malloc(size);
    if (!h) fl_trap("runtime", 0, 0, "out of memory");
    init_header(h, mask);
    h->size_log2 = size_log2(size);
    return h;
}

// Walk the same owned edges as fl_drop, without mutating shared inputs.
// Charge aliases per edge. Stop at the budget even for highly shared DAGs.
size_t fl_task_capture_bytes(Word owner, size_t limit) {
    Word local[32], *stack = local;
    size_t used = 1, capacity = 32, total = 0;
    stack[0] = owner;
    while (used) {
        Header *h = (Header *)stack[--used];
        if (atomic_load_explicit(&h->refs, memory_order_relaxed) == UINT64_MAX) continue;
        if (h->size_log2 >= 64) goto refused;
        size_t charge = UINT64_C(1) << h->size_log2;
        if (charge > limit - total) goto refused;
        total += charge;
        uint64_t mask = h->mask;
        Word n = h->managed_array ? ((Array *)h)->len : 0;
        while (n || mask) {
            if (used == capacity) {
                Word *next = malloc(2 * capacity * sizeof(Word));
                if (!next) goto refused;
                memcpy(next, stack, used * sizeof(Word));
                if (stack != local) free(stack);
                stack = next;
                capacity *= 2;
            }
            if (n) stack[used++] = ((Array *)h)->data[--n];
            else {
                stack[used++] = ((Box *)h)->fields[__builtin_ctzll(mask)];
                mask &= mask - 1;
            }
        }
    }
    if (stack != local) free(stack);
    return total;
refused:
    if (stack != local) free(stack);
    return SIZE_MAX;
}

Word fl_copy(Word owner) {
    Header *h = (Header *)owner;
    uint64_t n = atomic_load_explicit(&h->refs, memory_order_relaxed);
    // Like immortal objects in PEP 683, constants never need a write. Keep
    // the sentinel unreachable by ordinary increments, including CAS retries.
    if (n == UINT64_MAX) return owner;
    do {
        if (!n || n >= UINT64_MAX - 1) fl_trap("runtime", 0, 0, "invalid reference count");
    } while (!atomic_compare_exchange_weak_explicit(&h->refs, &n, n + 1,
                                                    memory_order_relaxed, memory_order_relaxed));
    return owner;
}

// DESIGN §22, after Lean 4.19 runtime/object.cpp. Only the last owner can
// overwrite refs. Acquire the earlier releases before writing that same word.
static void release(Header *h, Header **pending) {
    // Check here rather than only in fl_drop: a heap object may own a
    // constant child. The marker never changes during the object's lifetime.
    uint64_t refs = atomic_load_explicit(&h->refs, memory_order_acquire);
    if (refs == UINT64_MAX) return;
    // With one owner and its borrows ended, nobody can take another copy.
    // Otherwise a concurrent drop can make our decrement the last one.
    if (refs != 1 && atomic_fetch_sub_explicit(&h->refs, 1, memory_order_acq_rel) != 1) return;
    if (!h->mask && !h->managed_array && h->kind == FL_KIND_BOX) {
        free(h);
        return;
    }
    h->next = *pending;
    *pending = h;
}

void fl_drop(Word owner) {
    Header *pending = NULL;
    release((Header *)owner, &pending);
    while (pending) {
        Header *h = pending;
        pending = pending->next;
        // DESIGN §22: release slots, not distinct addresses. Each alias owns a reference.
        if (h->kind == FL_KIND_EXTERNAL) {
            External *e = (External *)h;
            e->release(e->data);
        } else if (h->managed_array) {
            Array *a = (Array *)h;
            for (Word i = 0; i < a->len; i++) release((Header *)a->data[i], &pending);
        } else {
            Box *box = (Box *)h;
            uint64_t mask = h->mask;
            while (mask) {
                unsigned i = __builtin_ctzll(mask);
                mask &= mask - 1;
                release((Header *)box->fields[i], &pending);
            }
        }
        free(h);
    }
}

Word fl_make(Word tag, Word count, uint64_t mask, const Word *fields) {
    if ((uint64_t)tag > UINT32_MAX || count < 0 || count > 64 || (count < 64 && (mask >> count)))
        fl_trap("runtime", 0, 0, "invalid box layout");
    size_t size = (size_t)count * sizeof(Word);
    Box *box = allocate(sizeof(Box) + size, mask);
    box->header.tag = (uint32_t)tag;
    if (size) memcpy(box->fields, fields, size);
    return (Word)box;
}

// Specialize the checked constructor once in the runtime instead of
// assembling a temporary field array at every generated call site.
Word fl_make1(Word tag, uint64_t mask, Word a) {
    return fl_make(tag, 1, mask, &a);
}
Word fl_make2(Word tag, uint64_t mask, Word a, Word b) {
    return fl_make(tag, 2, mask, (Word[]){a, b});
}
Word fl_make3(Word tag, uint64_t mask, Word a, Word b, Word c) {
    return fl_make(tag, 3, mask, (Word[]){a, b, c});
}
Word fl_make4(Word tag, uint64_t mask, Word a, Word b, Word c, Word d) {
    return fl_make(tag, 4, mask, (Word[]){a, b, c, d});
}

Word fl_external_new(Word id, void (*release)(void *), void *data) {
    External *e = allocate(sizeof(External), 0);
    e->header.tag = 0;
    e->header.kind = FL_KIND_EXTERNAL;
    e->id = id;
    e->release = release;
    e->data = data;
    return (Word)e;
}

void *fl_external_data(Word object) { return ((External *)object)->data; }

Word fl_tag(Word box) { return ((Box *)box)->header.tag; }
Word fl_field_borrow(Word box, Word index) { return ((Box *)box)->fields[index]; }
Word fl_field_owned(Word box, Word index) { return (((Box *)box)->header.mask >> index) & 1; }

Word fl_field(Word box, Word index) {
    // A pattern binding can outlive the matched box. Keep the box borrowed
    // while giving the caller its own reference to a managed field.
    Box *b = (Box *)box;
    Word value = fl_field_borrow(box, index);
    return (b->header.mask >> index) & 1 ? fl_copy(value) : value;
}

Word fl_take_field(Word box, Word index) {
    Box *b = (Box *)box;
    Word value = b->fields[index];
    uint64_t bit = UINT64_C(1) << index;
    if (b->header.mask & bit) {
        // As in release, only the final owner may change the header. Leave
        // other slots intact, even when they alias the transferred child.
        if (atomic_load_explicit(&b->header.refs, memory_order_acquire) == 1) {
            b->header.mask &= ~bit;
            if (!b->header.mask) {
                free(b);
                return value;
            }
        } else fl_copy(value);
    }
    fl_drop(box);
    return value;
}

// Several fields at once. Ullrich and de Moura, arXiv:1908.05647 §5: test
// the parent once, move its references when it is exclusive and retain the
// children while the box still holds them when it isn't. Count slots, since
// two of them can own the same child.
void fl_take_fields(Word box, uint64_t slots) {
    Box *b = (Box *)box;
    slots &= b->header.mask;
    if (atomic_load_explicit(&b->header.refs, memory_order_acquire) == 1) {
        b->header.mask &= ~slots;
        if (!b->header.mask) {
            free(b);
            return;
        }
    } else for (; slots; slots &= slots - 1) fl_copy(b->fields[__builtin_ctzll(slots)]);
    fl_drop(box);
}

// Perceus (doi:10.1145/3453483.3454032): transfer both links of each
// exclusive Cons without touching its head. A shared suffix may have
// refcount-one children. Keep its root alive and copy the entire suffix.
Word fl_list_restore(Word prefix, Word suffix) {
    Box *cell = (Box *)prefix;
    while (cell->header.tag && atomic_load_explicit(&cell->header.refs, memory_order_acquire) == 1) {
        Word next = cell->fields[1];
        cell->fields[1] = suffix;
        suffix = (Word)cell;
        cell = (Box *)next;
    }
    Word shared = (Word)cell;
    while (cell->header.tag) {
        suffix = fl_make2(1, cell->header.mask, fl_field((Word)cell, 0), suffix);
        cell = (Box *)cell->fields[1];
    }
    fl_drop(shared);
    return suffix;
}

// list.fl's private EndAt owns the head and borrows the last cell.
// Each step replaces an immortal Nil, so even during a callback the
// partial chain is a valid list that ordinary fl_drop can reclaim.
Word fl_list_push(Word out, Word items, Word mask) {
    static const Box nil = {.header = {.refs = UINT64_MAX}};
    for (; mask; mask >>= 1) {
        if (!(mask & 1)) {
            items = fl_take_field(items, 1);
            continue;
        }
        Box *input = (Box *)items;
        Word cell = items;
        if (atomic_load_explicit(&input->header.refs, memory_order_acquire) == 1) {
            items = input->fields[1];
            input->fields[1] = (Word)&nil;
        } else {
            cell = fl_make2(1, input->header.mask, fl_field(items, 0), (Word)&nil);
            items = fl_take_field(items, 1);
        }
        Box *dest = (Box *)out;
        if (!dest->header.tag) {
            fl_drop(out);
            out = fl_make2(1, 1, cell, cell);
        } else {
            Box *last = (Box *)dest->fields[1];
            last->fields[1] = cell;
            dest->fields[1] = cell;
        }
    }
    fl_drop(items);
    return out;
}

// CHAMP (doi:10.1145/2814270.2814312). A nibble gives 16 slots and
// keeps even a full branch within the 64-bit ownership mask. Fields:
// data map, child map, explicit-value map, then dense hashes, keys,
// explicit values and children. Scalar 1 is implicit (all Set payloads).
// Reverse the nibble to retain the old low-bit-first depth-first order.
Word fl_champ_slot(Word hash, Word shift) {
    static const unsigned reverse[] = {0,8,4,12,2,10,6,14,1,9,5,13,3,11,7,15};
    return 1 << reverse[((uint64_t)hash >> shift) & 15];
}

static unsigned rank_before(unsigned map, unsigned slot) {
    return __builtin_popcount(map & (slot - 1));
}

Word fl_champ_at(Word node, Word slot) {
    static Box empty = { .header = { .refs = UINT64_MAX } };
    Box *box = (Box *)node;
    unsigned data = box->fields[0], nodes = box->fields[1], values = box->fields[2];
    unsigned count = __builtin_popcount(data), base = 3 + 2 * count;
    Word result = (Word)&empty;
    if (nodes & slot) {
        result = fl_field(node, base + __builtin_popcount(values) + rank_before(nodes, slot));
    } else if (data & slot) {
        unsigned h = 3 + rank_before(data, slot), k = h + count;
        unsigned v = base + rank_before(values, slot);
        uint64_t mask = 8 | ((box->header.mask >> k & 1) << 1);
        if (values & slot) mask |= (box->header.mask >> v & 1) << 2;
        result = fl_make4(2, mask, box->fields[h], fl_field(node, k),
                          values & slot ? fl_field(node, v) : 1, result);
    }
    fl_drop(node);
    return result;
}

// Move the fields of a unique node instead of copying and dropping them, as
// in Perceus §2.3, drop specialization (doi:10.1145/3453483.3454032).
// The caller drops the source after the splice. Leave only unmoved slots
// in its release mask, even if two slots refer to the same object.
static Word splice_field(Box *box, unsigned index, _Bool unique) {
    if (!unique) return fl_field((Word)box, index);
    box->header.mask &= ~(UINT64_C(1) << index);
    return box->fields[index];
}

Word fl_champ_put(Word node, Word slot, Word child) {
    Box *old = (Box *)node;
    unsigned data = old->fields[0], nodes = old->fields[1], values = old->fields[2];
    unsigned occupied = data | nodes, others = occupied & ~slot;
    // A chain retains its full hash and can move up. A branch must stay at
    // its original shift. The first put into an empty split is provisional.
    if (occupied && !others && fl_tag(child) != 1) {
        fl_drop(node);
        return child;
    }
    if (!fl_tag(child)) {
        fl_drop(child);
        if (!(occupied & slot)) return node;
        if (__builtin_popcount(others) == 1) {
            Word only = fl_champ_at(fl_copy(node), others);
            if (fl_tag(only) == 2) {
                fl_drop(node);
                return only;
            }
            fl_drop(only);
        }
        child = 0;
    }
    unsigned inline_bit = child && fl_tag(child) == 2 && !fl_tag(fl_field_borrow(child, 3)) ? slot : 0;
    unsigned explicit_bit = inline_bit && fl_field_borrow(child, 2) != 1 ? slot : 0;
    unsigned child_bit = child && !inline_bit ? slot : 0;
    // Splice one slot into each dense column. A shared branch can still
    // receive a unique inline entry, and vice versa.
    _Bool move_old = atomic_load_explicit(&old->header.refs, memory_order_acquire) == 1;
    Box *entry = (Box *)child;
    _Bool move_entry = inline_bit && atomic_load_explicit(&entry->header.refs, memory_order_acquire) == 1;
    unsigned maps[] = {data, data, values, nodes};
    unsigned add[] = {inline_bit, inline_bit, explicit_bit, child_bit};
    Word fields[3 + 3 * 16] = {(data & others) | inline_bit, (nodes & others) | child_bit,
                               (values & others) | explicit_bit};
    uint64_t mask = 0;
    unsigned src = 3, dst = 3;
    for (unsigned col = 0; col < 4; col++) {
        unsigned at = rank_before(maps[col], slot), count = __builtin_popcount(maps[col]);
        for (unsigned i = 0; i <= count; i++) {
            if (i == at && add[col]) {
                if (col == 3) {
                    mask |= UINT64_C(1) << dst;
                    fields[dst++] = child;
                } else {
                    mask |= (entry->header.mask >> col & 1) << dst;
                    fields[dst++] = splice_field(entry, col, move_entry);
                }
            }
            if (i == count || (i == at && (maps[col] & slot))) continue;
            mask |= (old->header.mask >> (src + i) & 1) << dst;
            fields[dst++] = splice_field(old, src + i, move_old);
        }
        src += count;
    }
    if (inline_bit) fl_drop(child);
    fl_drop(node);
    return fl_make(1, dst, mask, fields);
}

static Array *allocate_array(Word len, _Bool managed) {
    if (len < 0) len = 0;
    if ((uint64_t)len > (SIZE_MAX - sizeof(Array)) / sizeof(Word))
        fl_trap("runtime", 0, 0, "array too large");
    Array *a = allocate(sizeof(Array) + (size_t)len * sizeof(Word), 0);
    a->header.managed_array = managed;
    a->len = len;
    return a;
}

Word fl_array_new(Word len, Word initial) {
    Array *a = allocate_array(len, 0);
    for (Word i = 0; i < a->len; i++) a->data[i] = initial;
    return (Word)a;
}

Word fl_array_new_managed(Word len, Word initial) {
    Array *a = allocate_array(len, 1);
    if (!a->len) fl_drop(initial);
    else {
        a->data[0] = initial;
        for (Word i = 1; i < a->len; i++) a->data[i] = fl_copy(initial);
    }
    return (Word)a;
}

const Word *fl_array_data(Word array, Word *len) {
    Array *a = (Array *)array;
    *len = a->len;
    return a->data;
}

Word fl_array_length_borrow(Word array) { return ((Array *)array)->len; }

Word fl_array_length(Word array) {
    Word len = fl_array_length_borrow(array);
    fl_drop(array);
    return len;
}

static Word index_error(Word array) {
    fl_drop(array);
    return fl_make(1, 1, 0, (Word[]){0}); // Error(Nil)
}

Word fl_array_get(Word array, Word index) {
    Array *a = (Array *)array;
    if (index < 0 || index >= a->len) return index_error(array);
    _Bool managed = a->header.managed_array;
    Word value = a->data[index];
    if (managed) fl_copy(value);
    fl_drop(array);
    return fl_make(0, 1, managed, &value);
}

// Unboxed Result for immediate scalar matches. The unsigned comparison
// rejects negative indices without reserving any sentinel payload.
Word fl_array_get_tag_borrow(Word array, Word index) {
    return (uint64_t)index >= (uint64_t)((Array *)array)->len;
}

Word fl_array_get_scalar_borrow(Word array, Word index) {
    return fl_array_get_tag_borrow(array, index) ? 0 : ((Array *)array)->data[index];
}

Word fl_array_get_tag(Word array, Word index) {
    Word tag = fl_array_get_tag_borrow(array, index);
    fl_drop(array);
    return tag;
}

Word fl_array_get_scalar(Word array, Word index) {
    Word value = fl_array_get_scalar_borrow(array, index);
    fl_drop(array);
    return value;
}

// On a miss consume only the value. The caller still owns the input array.
static Word try_array_set(Word array, Word index, Word value) {
    Array *a = (Array *)array;
    _Bool managed = a->header.managed_array;
    if (index < 0 || index >= a->len) {
        if (managed) fl_drop(value);
        return 0;
    }
    // DESIGN §§23–24: the owner covers the entire buffer, and its borrows
    // have ended. Only replace the slot; its child may still be shared.
    if (atomic_load_explicit(&a->header.refs, memory_order_acquire) == 1) {
        if (managed) fl_drop(a->data[index]);
    } else {
        Array *copy = allocate_array(a->len, managed);
        memcpy(copy->data, a->data, (size_t)a->len * sizeof(Word));
        if (managed) {
            for (Word i = 0; i < a->len; i++)
                if (i != index) fl_copy(copy->data[i]);
        }
        fl_drop(array);
        a = copy;
    }
    a->data[index] = value;
    return (Word)a;
}

Word fl_array_set(Word array, Word index, Word value) {
    Word updated = try_array_set(array, index, value);
    if (!updated) return index_error(array);
    return fl_make(0, 1, 1, &updated);
}

Word fl_array_set_or_keep(Word array, Word index, Word value) {
    Word updated = try_array_set(array, index, value);
    return updated ? updated : array;
}

static String *new_string(size_t len) {
    if (len >= SIZE_MAX - sizeof(String)) fl_trap("runtime", 0, 0, "string too large");
    String *s = allocate(sizeof(String) + len + 1, 0);
    s->len = len;
    s->bytes[len] = 0;
    return s;
}

const char *fl_bytes(Word string) { return ((String *)string)->bytes; }
Word fl_length(Word string) { return (Word)((String *)string)->len; }

// Reserve the header and trailing zero up front. Only publish the object
// after read has finished and the final length is known.
int fl_buffer_grow(FlBuffer *buffer, uint64_t capacity) {
    if (capacity >= SIZE_MAX - sizeof(String)) return 0;
    String *s = realloc(buffer->storage, sizeof(String) + capacity + 1);
    if (!s) return 0;
    s->header.size_log2 = size_log2(sizeof(String) + capacity + 1);
    buffer->storage = s;
    buffer->data = s->bytes;
    buffer->cap = capacity;
    return 1;
}

// As in fl_writer_write, an exclusive string can grow in place. realloc
// keeps an allocation that already has the requested size, so callers that
// request capacity as a function of length move each byte O(1) times.
int fl_buffer_reuse(FlBuffer *buffer, Word text, uint64_t capacity) {
    String *s = (String *)text;
    uint64_t len = s->len;
    if (capacity < len) capacity = len;
    if (atomic_load_explicit(&s->header.refs, memory_order_acquire) == 1) {
        buffer->storage = s;
        buffer->len = len;
        return fl_buffer_grow(buffer, capacity);
    }
    int grown = fl_buffer_grow(buffer, capacity);
    if (grown) {
        memcpy(buffer->data, s->bytes, len);
        buffer->len = len;
    }
    fl_drop(text);
    return grown;
}

Word fl_buffer_finish(FlBuffer *buffer) {
    if (!buffer->storage) return (Word)new_string(0);
    // Skip a full reservation. Even a same-size realloc may move the
    // buffer, and it never gives us any space back.
    String *s = buffer->storage;
    if (buffer->len < buffer->cap) {
        String *trimmed = realloc(s, sizeof(String) + buffer->len + 1);
        if (trimmed) {
            s = trimmed;
            s->header.size_log2 = size_log2(sizeof(String) + buffer->len + 1);
        }
    }
    init_header(&s->header, 0);
    s->len = buffer->len;
    s->bytes[s->len] = 0;
    return (Word)s;
}

// The initial accumulator of every bit literal is immutable. Use the same
// immortal headers as generated literals, including for the backing bytes:
// to_string can return them independently of the empty view.
Word fl_bit_array_empty(void) {
    static String bytes = { .header.refs = UINT64_MAX, .bytes = "" };
    static Box empty = { .header = { .refs = UINT64_MAX, .mask = 1 }, .fields = { (Word)&bytes, 0, 0 } };
    return (Word)&empty;
}

// Source literals are already UTF-8. Keep explicit lengths throughout: U+0000
// is valid text and must neither terminate output nor hide a decimal suffix.
Word fl_literal(const char *bytes, Word len) {
    String *s = new_string((size_t)len);
    if (len) memcpy(s->bytes, bytes, (size_t)len);
    return (Word)s;
}

// DESIGN §§22–24: keep a writer in String layout, including its terminator.
// Append-only growth makes capacity a function of length: round up to a
// power of two, at least 64 bytes. An empty writer has no spare capacity.
static size_t writer_capacity(size_t len) {
    if (!len) return 0;
    if (len <= 64) return 64;
    return UINT64_C(1) << (64 - __builtin_clzll(len - 1));
}

Word fl_writer_new(void) { return (Word)new_string(0); }

static Word writer_append(Word buffer, const char *bytes, size_t len) {
    String *w = (String *)buffer;
    if (!len) return buffer;
    if (len > INT64_MAX - w->len) fl_trap("writer", 0, 0, "output too large");
    size_t end = w->len + len;
    if (atomic_load_explicit(&w->header.refs, memory_order_acquire) != 1) {
        String *next = allocate(sizeof(String) + writer_capacity(end) + 1, 0);
        next->len = w->len;
        memcpy(next->bytes, w->bytes, w->len);
        fl_drop(buffer);
        w = next;
    } else if (end > writer_capacity(w->len)) {
        w = realloc(w, sizeof(String) + writer_capacity(end) + 1);
        if (!w) fl_trap("writer", 0, 0, "out of memory");
        w->header.size_log2 = size_log2(sizeof(String) + writer_capacity(end) + 1);
    }
    memcpy(w->bytes + w->len, bytes, len);
    w->bytes[end] = 0;
    w->len = end;
    return (Word)w;
}

Word fl_writer_write(Word buffer, Word text) {
    buffer = writer_append(buffer, fl_bytes(text), fl_length(text));
    fl_drop(text);
    return buffer;
}

// Both compilers call this to write the result of fl_string_cut.
Word fl_writer_cut(Word buffer, Word text, Word start, Word length) {
    return writer_append(buffer, fl_bytes(text) + start, length);
}

Word fl_writer_finish(Word buffer) {
    // Shared writers still need their spare capacity for later appends.
    String *w = (String *)buffer;
    if (atomic_load_explicit(&w->header.refs, memory_order_acquire) == 1 && w->len < writer_capacity(w->len)) {
        String *trimmed = realloc(w, sizeof(String) + w->len + 1);
        if (trimmed) {
            trimmed->header.size_log2 = size_log2(sizeof(String) + trimmed->len + 1);
            return (Word)trimmed;
        }
    }
    return buffer;
}

Word fl_concat(Word a, Word b) {
    String *x = (String *)a, *y = (String *)b;
    if (x->len > SIZE_MAX - y->len) fl_trap("runtime", 0, 0, "string too large");
    String *s = new_string(x->len + y->len);
    memcpy(s->bytes, x->bytes, x->len);
    memcpy(s->bytes + x->len, y->bytes, y->len);
    fl_drop(a);
    fl_drop(b);
    return (Word)s;
}

// P1228R1 §I.B: size the result once and copy each operand directly into
// its final position. The caller lends the array but transfers one owner
// per entry, including repeated references to the same immutable string.
Word fl_concat_many(Word count, const Word *parts) {
    size_t len = 0;
    for (Word i = 0; i < count; ++i) {
        String *part = (String *)parts[i];
        if (part->len > SIZE_MAX - len) fl_trap("runtime", 0, 0, "string too large");
        len += part->len;
    }
    String *s = new_string(len);
    size_t pos = 0;
    for (Word i = 0; i < count; ++i) {
        String *part = (String *)parts[i];
        memcpy(s->bytes + pos, part->bytes, part->len);
        pos += part->len;
        fl_drop(parts[i]);
    }
    return (Word)s;
}

// Prefix patterns do not require a flint/string import. As with equality,
// the matcher can borrow a subject that later arms still need.
Word fl_prefix_borrow(Word text, Word prefix) {
    String *x = (String *)text, *y = (String *)prefix;
    return y->len <= x->len && !memcmp(x->bytes, y->bytes, y->len);
}

Word fl_string_starts_with(Word text, Word prefix) {
    Word match = fl_prefix_borrow(text, prefix);
    fl_drop(text);
    fl_drop(prefix);
    return match;
}

// Only called after a successful test, so n ends on a UTF-8 boundary.
Word fl_suffix(Word text, Word n) {
    Word tail = fl_literal(fl_bytes(text) + n, fl_length(text) - n);
    fl_drop(text);
    return tail;
}

// flint/string computes ranges that are in bounds and valid UTF-8.
Word fl_string_cut_borrow(Word text, Word start, Word length) {
    return fl_literal(fl_bytes(text) + start, length);
}

Word fl_string_cut(Word text, Word start, Word length) {
    Word part = fl_string_cut_borrow(text, start, length);
    fl_drop(text);
    return part;
}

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

Word fl_string_find_from_borrow(Word text, Word needle, Word start) {
    const char *bytes = fl_bytes(text);
    const char *hit = memmem(bytes + start, fl_length(text) - start, fl_bytes(needle), fl_length(needle));
    return hit ? hit - bytes : -1;
}

Word fl_string_find_from(Word text, Word needle, Word start) {
    Word at = fl_string_find_from_borrow(text, needle, start);
    fl_drop(text);
    fl_drop(needle);
    return at;
}

// UTF-8 preserves scalar order. Compare explicit lengths so embedded NULs do
// not terminate the comparison.
Word fl_string_less_than(Word a, Word b) {
    Word n = fl_length(a), m = fl_length(b);
    int cmp = memcmp(fl_bytes(a), fl_bytes(b), n < m ? n : m);
    fl_drop(a);
    fl_drop(b);
    return cmp < 0 || (!cmp && n < m);
}

Word fl_string_byte_length(Word text) {
    Word len = fl_length(text);
    fl_drop(text);
    return len;
}

Word fl_str_eq_borrow(Word a, Word b) {
    String *x = (String *)a, *y = (String *)b;
    return x->len == y->len && !memcmp(x->bytes, y->bytes, x->len);
}

Word fl_str_eq(Word a, Word b) {
    Word equal = fl_str_eq_borrow(a, b);
    fl_drop(a);
    fl_drop(b);
    return equal;
}

static Word error_result(const char *message) {
    Word text = fl_literal(message, (Word)strlen(message));
    return fl_make(1, 1, 1, &text);
}

// RFC 3629 §4 restricts the second byte for four lead bytes, excluding
// overlong encodings, UTF-16 surrogates and values above U+10FFFF.
int fl_valid_utf8(const unsigned char *p, uint64_t len) {
    // Keiser and Lemire, arXiv:2010.03090 §4 (branchy-ascii). Check two
    // words as in Rust core::str, but only on the prefix as in Zig unicode:
    // probing again at every isolated ASCII byte penalizes mixed scripts.
    size_t i = 0;
    while (len - i >= 16) {
        uint64_t words[2];
        memcpy(words, p + i, sizeof words);
        if ((words[0] | words[1]) & UINT64_C(0x8080808080808080)) break;
        i += 16;
    }
    while (i < len) {
        unsigned lead = p[i++];
        if (lead < 0x80) continue;
        if (lead < 0xc2 || lead > 0xf4) return 0;
        size_t tail = lead < 0xe0 ? 1 : lead < 0xf0 ? 2 : 3;
        if (len - i < tail) return 0;
        if ((lead == 0xe0 && p[i] < 0xa0) || (lead == 0xed && p[i] > 0x9f) ||
            (lead == 0xf0 && p[i] < 0x90) || (lead == 0xf4 && p[i] > 0x8f)) return 0;
        for (size_t j = 0; j < tail; j++) {
            if ((p[i++] & 0xc0) != 0x80) return 0;
        }
    }
    return 1;
}

// Like Perceus (Reinking et al., doi:10.1145/3453483.3454032), reuse only
// when exclusive. The stream owns one permanent reference. Its lock serializes
// readers; acquire pairs with the last client's release, including task drops.
// A retained line never blocks input or gets overwritten. Bound retained space
// independently of the largest line and keep arbitrary lengths on the heap.
static Word line_text(const char *line, size_t len) {
    enum { capacity = 1024 };
    // Zero until first use so the buffer occupies no space in the executable.
    static String slot = { .bytes = { [capacity - 1] = 0 } };
    if (len && line[len - 1] == '\n') {
        len--;
        if (len && line[len - 1] == '\r') len--;
    }
    if (!fl_valid_utf8((const unsigned char *)line, len)) return fl_literal("invalid UTF-8", 13) | 1;
    if (len >= capacity || atomic_load_explicit(&slot.header.refs, memory_order_acquire) > 1)
        return fl_literal(line, len);
    memcpy(slot.bytes, line, len);
    slot.len = len;
    slot.bytes[len] = 0;
    slot.header.size_log2 = size_log2(sizeof(String) + capacity);
    atomic_store_explicit(&slot.header.refs, 2, memory_order_relaxed);
    return (Word)&slot;
}

// POSIX getline(3) for every C library. The caller locks the stream, owns
// *line and frees it even on failure. Embedded NUL bytes stay in the record.
static int64_t read_record(char **line, size_t *capacity, FILE *in) {
    size_t len = 0;
    int c;
    while ((c = getc_locked(in)) != EOF) {
        if (len + 1 >= *capacity) {
            size_t next = *capacity ? 2 * *capacity : 128;
            char *grown = next > *capacity ? realloc(*line, next) : NULL;
            if (!grown) {
                errno = ENOMEM;
                return -1;
            }
            *line = grown;
            *capacity = next;
        }
        (*line)[len++] = (char)c;
        if (c == '\n') break;
    }
    if (!len) return -1;
    (*line)[len] = 0;
    return (int64_t)len;
}

// Worker/wrapper (doi:10.1017/S0956796803004751): both variants carry one
// aligned string, so an immediate match can receive the tag in its low bit.
Word fl_read_line_raw(void) {
    lock_stream(stdin);
#ifdef __GLIBC__
    // Scan a complete buffered record in place, as in Ellmann & Neumann,
    // One Pass to Parse Them All (PVLDB 19). Use the same cursor as glibc's
    // getc_unlocked, never a private read-ahead queue: bytes.read_stdin and
    // C callers must see exactly the bytes following this newline.
    const char *start = stdin->_IO_read_ptr;
    if (start && start < stdin->_IO_read_end && !ferror(stdin)) {
        char *nl = memchr(start, '\n', stdin->_IO_read_end - start);
        if (nl) {
            Word result = line_text(start, nl + 1 - start);
            stdin->_IO_read_ptr = nl + 1;
            unlock_stream(stdin);
            return result;
        }
    }
#endif
    // Let stdio refill, join split records and handle unterminated final lines.
    char *line = NULL;
    size_t capacity = 0;
    int64_t len = read_record(&line, &capacity, stdin);
    Word result;
    if (len < 0 || ferror(stdin)) {
        const char *message = feof(stdin) ? "end of input" : "read failed";
        result = fl_literal(message, strlen(message)) | 1;
        // Report a failure once. A sticky error indicator would fail every
        // later read, including the fast path above and bytes.read_stdin.
        if (ferror(stdin)) clearerr(stdin);
    } else result = line_text(line, len);
    unlock_stream(stdin);
    free(line);
    return result;
}

Word fl_read_line(void) {
    Word raw = fl_read_line_raw();
    Word text = raw & ~(Word)1;
    return fl_make(raw & 1, 1, 1, &text);
}

// format_base is private to flint/int; the wrapper checks dynamic bases.
Word fl_int_format_base(Word value, Word base) {
    if (base == 10) return fl_to_string(value);
    char buf[65]; // minus sign and up to 64 binary digits
    char *p = buf + sizeof buf;
    uint64_t n = value < 0 ? -(uint64_t)value : (uint64_t)value;
    do {
        *--p = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"[n % base];
        n /= base;
    } while (n);
    if (value < 0) *--p = '-';
    return fl_literal(p, buf + sizeof buf - p);
}

Word fl_int_bitwise_and(Word x, Word y) { return x & y; }
Word fl_int_bitwise_or(Word x, Word y) { return x | y; }
Word fl_int_bitwise_exclusive_or(Word x, Word y) { return x ^ y; }
Word fl_int_bitwise_not(Word x) { return ~x; }

// A negative count reverses direction. Bound it before negating (INT64_MIN)
// and before shifting (C requires a count strictly below the word width).
// Both Linux targets use arithmetic right shift on signed words.
Word fl_int_bitwise_shift_left(Word x, Word count) {
    if (count >= 64) return 0;
    if (count <= -64) return x < 0 ? -1 : 0;
    if (count < 0) return x >> -count;
    return (Word)((uint64_t)x << count);
}

Word fl_int_bitwise_shift_right(Word x, Word count) {
    return count == INT64_MIN ? 0 : fl_int_bitwise_shift_left(x, -count);
}

// Keep the compiler's one-word calling convention even on ABIs with separate
// floating point registers. memcpy is a bit cast, not a numeric conversion.
static double as_float(Word bits) {
    double x;
    memcpy(&x, &bits, sizeof x);
    return x;
}

static Word float_bits(double x) {
    Word bits;
    memcpy(&bits, &x, sizeof bits);
    return bits;
}

Word fl_float_add(Word a, Word b) { return float_bits(as_float(a) + as_float(b)); }
Word fl_float_sub(Word a, Word b) { return float_bits(as_float(a) - as_float(b)); }
Word fl_float_mul(Word a, Word b) { return float_bits(as_float(a) * as_float(b)); }
Word fl_float_div(Word a, Word b) { return as_float(b) == 0 ? 0 : float_bits(as_float(a) / as_float(b)); }
Word fl_float_lt(Word a, Word b) { return as_float(a) < as_float(b); }
Word fl_float_le(Word a, Word b) { return as_float(a) <= as_float(b); }
Word fl_float_gt(Word a, Word b) { return as_float(a) > as_float(b); }
Word fl_float_ge(Word a, Word b) { return as_float(a) >= as_float(b); }
Word fl_float_eq(Word a, Word b) { return as_float(a) == as_float(b); }
Word fl_float_ne(Word a, Word b) { return as_float(a) != as_float(b); }
Word fl_float_neg(Word a) { return float_bits(-as_float(a)); }
Word fl_float_ceiling(Word a) {
    double x = as_float(a);
    if (!(x > -0x1p52 && x < 0x1p52) || x == 0) return a;
    double whole = (Word)x;
    return float_bits(whole < x ? whole + 1 : whole);
}

Word fl_int_to_float(Word value) { return float_bits((double)value); }
Word fl_float_from_int(Word value) { return fl_int_to_float(value); }
Word fl_float_random(void) {
    // Every multiple of 2^-53 in [0, 1) is exactly representable.
    return float_bits(fl_int_random(INT64_C(1) << 53) * 0x1p-53);
}

Word fl_float_truncate(Word value) {
    double x = as_float(value);
    // INT64_MAX itself rounds up to 2^63 when converted to double.
    if (!(x >= -0x1p63 && x < 0x1p63)) fl_trap("float.truncate", 0, 0, "integer overflow");
    return (Word)x;
}

// The host runtime is also embedded in C libraries whose consumers link
// only libc. Resolve glibc's separate math DSO once, only if used. Static
// musl builds already have these functions in libc and need no loader.
#ifdef __GLIBC__
static pthread_once_t math_once = PTHREAD_ONCE_INIT;
static double (*math_pow)(double, double);
static double (*math_exp)(double);
static double (*math_log)(double);

static void load_math(void) {
    void *lib = dlopen("libm.so.6", RTLD_LOCAL | RTLD_NOW);
    if (!lib || !(math_pow = dlsym(lib, "pow")) || !(math_exp = dlsym(lib, "exp")) ||
        !(math_log = dlsym(lib, "log"))) fl_trap("float", 0, 0, "math library unavailable");
}
#define MATH(name) (pthread_once(&math_once, load_math), math_##name)
#else
#define MATH(name) name
#endif
Word fl_float_do_power(Word a, Word b) { return float_bits(MATH(pow)(as_float(a), as_float(b))); }
Word fl_float_do_log(Word a) { return float_bits(MATH(log)(as_float(a))); }
Word fl_float_exponential(Word a) { return float_bits(MATH(exp)(as_float(a))); }
#undef MATH

Word fl_float_parse(Word text) {
    // Unlike source literals, require digits on both sides of the point and
    // forbid underscores. strtod checks the optional exponent; compare its
    // end pointer to the byte length to reject junk, including embedded NULs.
    const char *s = fl_bytes(text);
    const char *p = s + (*s == '-' || *s == '+');
    size_t digits = strspn(p, "0123456789");
    if (digits && p[digits] == '.' && p[digits + 1] >= '0' && p[digits + 1] <= '9') {
        char *end;
        double x = strtod(s, &end);
        if (end == s + fl_length(text) && isfinite(x)) {
            fl_drop(text);
            return fl_make1(0, 0, float_bits(x));
        }
    }
    fl_drop(text);
    return fl_make1(1, 0, 0);
}

// Find a round-tripping significand first, then apply the decimal point
// and exponent conventions independently of printf's %g. Unlike inspection,
// float.to_string always identifies finite integral values with a .0 suffix.
static int format_float(char out[40], double x, int inspect) {
    if (x == 0) return sprintf(out, "%s", inspect ? "0" : "0.0");
    if (isnan(x)) return sprintf(out, "NaN");
    int len = 0;
    if (x < 0) { out[len++] = '-'; x = -x; }
    if (isinf(x)) return len + sprintf(out + len, "Infinity");
    char buf[40];
    for (int n = 0; n <= 16; n++) {
        snprintf(buf, sizeof buf, "%.*e", n, x);
        if (strtod(buf, NULL) == x) break;
    }
    char *e = strchr(buf, 'e');
    int exp = atoi(e + 1);
    *e = 0;
    if (exp < -6 || exp >= 21)
        return len + sprintf(out + len, "%.18s%se%d", buf, e == buf + 1 ? ".0" : "", exp);
    if (buf[1] == '.') memmove(buf + 1, buf + 2, strlen(buf + 2) + 1);
    int digits = (int)strlen(buf);
    for (int i = exp < 0 ? exp : 0; i <= exp || i < digits; i++) {
        if (i == exp + 1) out[len++] = '.';
        out[len++] = i < 0 || i >= digits ? '0' : buf[i];
    }
    if (digits <= exp + 1 && (!inspect || x >= 0x1p53)) {
        out[len++] = '.';
        out[len++] = '0';
    }
    return len;
}

Word fl_float_to_string(Word value) {
    char buf[40];
    int len = format_float(buf, as_float(value), 0);
    return fl_literal(buf, len);
}

Word fl_float_literal_bits(Word text) {
    const char *src = fl_bytes(text);
    size_t len = fl_length(text), n = 0;
    char *buf = malloc(len + 1);
    if (!buf) fl_trap("runtime", 0, 0, "out of memory");
    for (size_t i = 0; i < len; i++) {
        if (src[i] == '_') {
            if (!i || i + 1 == len || src[i + 1] < '0' || src[i + 1] > '9' ||
                !strchr("0123456789.e-", src[i - 1])) goto invalid;
        } else if (strchr("0123456789.-+eE", src[i])) buf[n++] = src[i];
        else goto invalid;
    }
    buf[n] = 0;
    char *end;
    double x = strtod(buf, &end);
    if (!n || end != buf + n || !isfinite(x)) goto invalid;
    free(buf);
    fl_drop(text);
    return fl_make1(0, 0, float_bits(x));
invalid:
    free(buf);
    fl_drop(text);
    return fl_make1(1, 0, 0);
}

Word fl_int_random(Word limit) {
    if (!limit) return 0;
    uint64_t width = limit < 0 ? -(uint64_t)limit : (uint64_t)limit;
    // Reject the incomplete bucket so every remainder has equal probability.
    uint64_t sample;
    do {
#ifdef _WIN32
        // The system-preferred CNG provider needs no algorithm handle.
        if (!BCRYPT_SUCCESS(BCryptGenRandom(NULL, (PUCHAR)&sample, sizeof sample, BCRYPT_USE_SYSTEM_PREFERRED_RNG)))
            fl_trap("int.random", 0, 0, "random source unavailable");
#else
        ssize_t n;
        do n = getrandom(&sample, sizeof sample, 0); while (n < 0 && errno == EINTR);
        if (n != sizeof sample) fl_trap("int.random", 0, 0, "random source unavailable");
#endif
    } while (sample < -width % width);
    return (limit < 0 ? limit : 0) + (Word)(sample % width);
}

Word fl_to_string(Word number) {
    // Emit pairs backwards, as in Zig std.fmt.digits2 and Rust core::fmt::num.
    // See the scalar table approach discussed in arXiv:2604.26019. Only the
    // leading group can omit a zero. Unsigned negation covers INT64_MIN.
    static const char pairs[] =
        "0001020304050607080910111213141516171819"
        "2021222324252627282930313233343536373839"
        "4041424344454647484950515253545556575859"
        "6061626364656667686970717273747576777879"
        "8081828384858687888990919293949596979899";
    char buf[20], *p = buf + sizeof buf;
    uint64_t n = number < 0 ? -(uint64_t)number : (uint64_t)number;
    while (n >= 100) {
        p -= 2;
        memcpy(p, pairs + 2 * (n % 100), 2);
        n /= 100;
    }
    if (n < 10) *--p = '0' + n;
    else {
        p -= 2;
        memcpy(p, pairs + 2 * n, 2);
    }
    if (number < 0) *--p = '-';
    return fl_literal(p, buf + sizeof buf - p);
}

static Word output(FILE *stream, Word string, int newline) {
    String *s = (String *)string;
    if (fwrite(s->bytes, 1, s->len, stream) != s->len ||
        (newline && fputc('\n', stream) == EOF) || fflush(stream) == EOF)
        fl_trap("runtime", 0, 0, "write failed");
    fl_drop(string);
    return 0;
}

Word fl_print(Word string) { return output(stdout, string, 0); }
Word fl_println(Word string) { return output(stdout, string, 1); }
Word fl_print_error(Word string) { return output(stderr, string, 0); }
Word fl_println_error(Word string) { return output(stderr, string, 1); }

// Values are untagged words. Echo and equality carry a concrete layout from
// specialization: L followed by an element, T fields ; or D Name(fields)... ;.
// A labelled field prefixes its layout with :label:.
// Rn; names the nth enclosing D, so recursive types need no runtime registry.
typedef struct EchoType EchoType;
struct EchoType { const char *layout; const EchoType *parent; };

static const char *skip_layout(const char *p) {
    switch (*p++) {
    case ':': return skip_layout(strchr(p, ':') + 1);
    case 'M': return skip_layout(skip_layout(p));
    case 'L': case 'U': return skip_layout(p);
    case 'T':
        while (*p != ';') p = skip_layout(p);
        return p + 1;
    case 'D':
        while (*p != ';') {
            p = strchr(p, '(') + 1;
            while (*p != ')') p = skip_layout(p);
            p++;
        }
        return p + 1;
    case 'R': case 'F': return strchr(p, ';') + 1;
    default: return p;
    }
}

// Resolve recursion against the finite type layout, never the depth of a value.
static void resolve_refs(const char *root, const char *p, const EchoType *parent, const char **refs) {
    if (*p == ':') p = strchr(p + 1, ':') + 1;
    while (*p == 'L' || *p == 'U') p++;
    if (*p == 'M') {
        resolve_refs(root, p + 1, parent, refs);
        resolve_refs(root, skip_layout(p + 1), parent, refs);
    } else if (*p == 'R') {
        for (int i = atoi(p + 1); i > 0; i--) parent = parent->parent;
        refs[p - root] = parent->layout;
    } else if (*p == 'D' || *p == 'T') {
        EchoType here = {p, parent};
        int sum = *p++ == 'D';
        while (*p != ';') {
            if (sum) p = strchr(p, '(') + 1;
            while (*p != (sum ? ')' : ';')) {
                resolve_refs(root, p, sum ? &here : parent, refs);
                p = skip_layout(p);
            }
            if (sum) p++;
        }
    }
}

static uint64_t string_hash(Word text) {
    // RFC 9923 §2: FNV-1a over the same bytes that fl_str_eq compares.
    const unsigned char *bytes = (const unsigned char *)fl_bytes(text);
    Word len = fl_length(text);
    uint64_t hash = UINT64_C(14695981039346656037);
    for (Word i = 0; i < len; i++) hash = (hash ^ bytes[i]) * UINT64_C(1099511628211);
    return hash;
}

Word fl_string_hash(Word text) {
    Word hash = (Word)string_hash(text);
    fl_drop(text);
    return hash;
}

int fl_bits_prefix(FlBits bits, FlBits prefix) {
    if (bits.len < prefix.len) return 0;
    Word i = 0;
    if (!(bits.start % 8) && !(prefix.start % 8)) {
        if (memcmp(bits.data + bits.start / 8, prefix.data + prefix.start / 8, prefix.len / 8)) return 0;
        i = prefix.len - prefix.len % 8;
    }
    while (i < prefix.len) {
        unsigned n = prefix.len - i < 8 ? (unsigned)(prefix.len - i) : 8;
        if (fl_chunk(bits, i, n) != fl_chunk(prefix, i, n)) return 0;
        i += n;
    }
    return 1;
}

static uint64_t bits_hash(FlBits bits) {
    uint64_t hash = bits.len;
    for (Word i = 0; i < bits.len;) {
        unsigned n = bits.len - i < 8 ? (unsigned)(bits.len - i) : 8;
        hash = (hash ^ fl_chunk(bits, i, n)) * UINT64_C(1099511628211);
        i += n;
    }
    return hash;
}

Word fl_bit_array_inspect(Word value) {
    FlBits bits = fl_bits(value);
    FlBuffer out = {0};
    if (!fl_buffer_grow(&out, 5 * (bits.len / 8) + 24)) fl_trap("runtime", 0, 0, "out of memory");
    out.len = 2;
    memcpy(out.data, "<<", 2);
    for (Word i = 0; i < bits.len;) {
        unsigned n = bits.len - i < 8 ? (unsigned)(bits.len - i) : 8;
        out.len += sprintf(out.data + out.len, "%s%u", i ? ", " : "", fl_chunk(bits, i, n));
        if (n < 8) out.len += sprintf(out.data + out.len, ":size(%u)", n);
        i += n;
    }
    memcpy(out.data + out.len, ">>", 2);
    out.len += 2;
    fl_drop(value);
    return fl_buffer_finish(&out);
}

typedef struct { Word x, y; const char *layout; int trie; } Pair;
typedef struct { Pair local[32], *items; size_t used, capacity; } Pairs;

static void push_pair(Pairs *s, Word x, Word y, const char *layout, int trie) {
    if (s->used == s->capacity) {
        s->capacity *= 2;
        Pair *next = malloc(s->capacity * sizeof(Pair));
        if (!next) fl_trap("runtime", 0, 0, "out of memory");
        memcpy(next, s->items, s->used * sizeof(Pair));
        if (s->items != s->local) free(s->items);
        s->items = next;
    }
    s->items[s->used++] = (Pair){x, y, layout, trie};
}

// Walk borrowed fields in the same order for equality and hashing. Only
// collision buckets need a separate key comparison to match unordered entries.
static Word structural(Word a, Word b, Word schema, const char *layout, int hashing) {
    const char *root = fl_bytes(schema);
    const char **refs = NULL;
    Pairs stack;
    stack.items = stack.local;
    stack.capacity = 32;
    stack.used = 0;
    push_pair(&stack, a, b, layout, 0);
    Word equal = 1;
    uint64_t hash = 0;
    while (stack.used && equal) {
        Pair pair = stack.items[--stack.used];
        Word x = pair.x, y = pair.y;
        const char *p = pair.layout;
        if (*p == ':') p = strchr(p + 1, ':') + 1;
        if (*p == 'R') {
            if (!refs) {
                refs = malloc(fl_length(schema) * sizeof(*refs));
                if (!refs) fl_trap("runtime", 0, 0, "out of memory");
                resolve_refs(root, root, NULL, refs);
            }
            p = refs[p - root];
        }
        if (*p == 'M' || *p == 'U') {
            // DictRoot(Trie), SetRoot(DictRoot(Trie)). Branches are canonical
            // by hash fragment; only full-hash collisions can permute.
            if (!pair.trie) {
                for (int i = *p == 'U' ? 2 : 1; i; i--) {
                    x = fl_field_borrow(x, 0);
                    if (!hashing) y = fl_field_borrow(y, 0);
                }
            }
            Word tag = fl_tag(x);
            if (!hashing && tag != fl_tag(y)) { equal = 0; break; }
            if (hashing) hash = (hash ^ tag) * UINT64_C(1099511628211);
            if (tag == 0) continue;
            const char *key = p + 1, *value = *p == 'M' ? skip_layout(key) : NULL;
            if (tag == 1) {
                const Word *left = ((Box *)x)->fields, *right = hashing ? NULL : ((Box *)y)->fields;
                unsigned data = __builtin_popcount(left[0]), nodes = __builtin_popcount(left[1]);
                unsigned values = __builtin_popcount(left[2]);
                // Maps and cached hashes are scalar. Compare keys even if
                // their hashes match. No temporary Entry boxes are needed.
                for (unsigned i = 0; i < 3 + data; i++) {
                    if (hashing) hash = (hash ^ left[i]) * UINT64_C(1099511628211);
                    else if (left[i] != right[i]) { equal = 0; break; }
                }
                if (!equal) break;
                unsigned base = 3 + 2 * data;
                for (unsigned i = base + values + nodes; i-- > base + values;)
                    push_pair(&stack, left[i], hashing ? 0 : right[i], p, 1);
                if (value) for (unsigned i = base + values; i-- > base;)
                    push_pair(&stack, left[i], hashing ? 0 : right[i], value, 0);
                if (!hashing) for (unsigned i = base; i-- > 3 + data;)
                    push_pair(&stack, left[i], right[i], key, 0);
                continue;
            }
            Word h = fl_field_borrow(x, 0);
            if (!hashing && h != fl_field_borrow(y, 0)) { equal = 0; break; }
            if (!fl_tag(fl_field_borrow(x, 3)) && (hashing || !fl_tag(fl_field_borrow(y, 3)))) {
                if (hashing) hash = (hash ^ h) * UINT64_C(1099511628211);
                else push_pair(&stack, fl_field_borrow(x, 1), fl_field_borrow(y, 1), key, 0);
                if (value) push_pair(&stack, fl_field_borrow(x, 2), hashing ? 0 : fl_field_borrow(y, 2), value, 0);
                continue;
            }
            // Hash a collision bucket by its shared hash and cardinality.
            // Comparing still checks every binding, regardless of list order.
            Word remaining = y;
            for (; fl_tag(x); x = fl_field_borrow(x, 3)) {
                if (hashing) { hash = (hash ^ h) * UINT64_C(1099511628211); continue; }
                Word match = y;
                while (fl_tag(match) && !structural(fl_field_borrow(x, 1), fl_field_borrow(match, 1), schema, key, 0))
                    match = fl_field_borrow(match, 3);
                if (!fl_tag(match) || !fl_tag(remaining)) { equal = 0; break; }
                remaining = fl_field_borrow(remaining, 3);
                if (value) push_pair(&stack, fl_field_borrow(x, 2), fl_field_borrow(match, 2), value, 0);
            }
            if (!hashing && fl_tag(remaining)) equal = 0;
            continue;
        }
        if (hashing) {
            uint64_t part = (uint64_t)x;
            switch (*p) {
            case 'G': if (as_float(x) == 0) part = 0; break;
            case 'S': case 'Y': part = string_hash(x); break;
            case 'Q': part = bits_hash(fl_bits(x)); break;
            case 'L': case 'D': part = fl_tag(x); break;
            case 'T': part = 0; break;
            }
            hash = (hash ^ part) * UINT64_C(1099511628211);
            if (*p != 'L' && *p != 'D' && *p != 'T') continue;
        }
        switch (*p++) {
        case 'G': equal = fl_float_eq(x, y); break;
        case 'S': case 'Y': equal = fl_str_eq_borrow(x, y); break;
        case 'Q': {
            FlBits left = fl_bits(x), right = fl_bits(y);
            equal = left.len == right.len && fl_bits_prefix(left, right);
            break;
        }
        case 'L': case 'D': case 'T': {
            char kind = p[-1];
            if (!hashing && kind != 'T' && fl_tag(x) != fl_tag(y)) { equal = 0; break; }
            if (kind == 'L' && !fl_tag(x)) break;
            if (kind == 'D') {
                for (Word tag = fl_tag(x); tag > 0; tag--) {
                    p = strchr(p, '(') + 1;
                    while (*p != ')') p = skip_layout(p);
                    p++;
                }
                p = strchr(p, '(') + 1;
            }
            size_t start = stack.used;
            for (Word i = 0; kind == 'L' ? i < 2 : *p != (kind == 'D' ? ')' : ';'); i++) {
                push_pair(&stack, fl_field_borrow(x, i), hashing ? 0 : fl_field_borrow(y, i), p, 0);
                if (kind != 'L') p = skip_layout(p);
                else if (!i) p--;
            }
            // Visit the head before the tail, keeping flat lists constant-space.
            for (size_t i = 0; i < (stack.used - start) / 2; i++) {
                Pair tmp = stack.items[start + i];
                stack.items[start + i] = stack.items[stack.used - 1 - i];
                stack.items[stack.used - 1 - i] = tmp;
            }
            break;
        }
        default: equal = x == y; break;
        }
    }
    if (stack.items != stack.local) free(stack.items);
    free(refs);
    return hashing ? (Word)hash : equal;
}

Word fl_equal(Word a, Word b, Word schema) {
    Word equal = structural(a, b, schema, fl_bytes(schema), 0);
    fl_drop(a);
    fl_drop(b);
    fl_drop(schema);
    return equal;
}

static Word hash_borrow(Word item, Word schema) {
    // Avoid the traversal stack for the compiler's string and integer maps.
    switch (*fl_bytes(schema)) {
    case 'S': case 'Y': return (Word)string_hash(item);
    case 'G': return as_float(item) == 0 ? 0 : item;
    case 'I': case 'B': case 'N': return item;
    default: return structural(item, 0, schema, fl_bytes(schema), 1);
    }
}

Word fl_hash(Word item, Word schema) {
    Word hash = hash_borrow(item, schema);
    switch (*fl_bytes(schema)) {
    case 'G': case 'I': case 'B': case 'N': break;
    default: fl_drop(item);
    }
    fl_drop(schema);
    return hash;
}

static int key_equal(Word key, Word item, Word schema) {
    switch (*fl_bytes(schema)) {
    case 'S': case 'Y': return fl_str_eq_borrow(key, item);
    case 'G': return fl_float_eq(key, item);
    case 'I': case 'B': case 'N': return key == item;
    default: return structural(key, item, schema, fl_bytes(schema), 0);
    }
}

// CHAMP lookup (Steindorfer & Vinju, doi:10.1145/2814270.2814312) with
// borrowed references (Ullrich & de Moura, doi:10.1145/3412932.3412935).
// Borrow the whole path, including collision links. Only the payload of
// Ok can outlive the dictionary. Inline slots use the layout in fl_champ_at.
Word fl_dict_get_borrow(Word dict, Word item, Word schema) {
    Word hash = hash_borrow(item, schema);
    Box *node = (Box *)fl_field_borrow(dict, 0);
    unsigned index = 2;
    for (unsigned shift = 0; node->header.tag == 1 && shift < 64; shift += 4) {
        unsigned slot = fl_champ_slot(hash, shift);
        const Word *fields = node->fields;
        unsigned data = fields[0], nodes = fields[1], values = fields[2];
        unsigned count = __builtin_popcount(data), base = 3 + 2 * count;
        if (nodes & slot) {
            node = (Box *)fields[base + __builtin_popcount(values) + rank_before(nodes, slot)];
            continue;
        }
        if (!(data & slot)) goto miss;
        unsigned h = 3 + rank_before(data, slot);
        if (fields[h] != hash || !key_equal(fields[h + count], item, schema)) goto miss;
        if (!(values & slot)) return fl_make1(0, 0, 1);
        index = base + rank_before(values, slot);
        goto found;
    }
    while (node->header.tag == 2 && node->fields[0] == hash) {
        if (key_equal(node->fields[1], item, schema)) goto found;
        node = (Box *)node->fields[3];
    }
miss:
    return fl_make1(1, 0, 0);
found: {
        Word value = node->fields[index];
        unsigned managed = (node->header.mask >> index) & 1;
        return fl_make1(0, managed, managed ? fl_copy(value) : value);
    }
}


// Inspection formats into a private buffer rather than a stdio stream, so it
// needs neither open_memstream nor a lock while it walks the value.
static void put(FlBuffer *out, const char *bytes, size_t n) {
    if (out->cap - out->len < n) {
        uint64_t cap = out->cap ? out->cap : 64;
        while (cap - out->len < n) {
            if (cap > UINT64_MAX / 2) fl_trap("runtime", 0, 0, "out of memory");
            cap *= 2;
        }
        if (!fl_buffer_grow(out, cap)) fl_trap("runtime", 0, 0, "out of memory");
    }
    memcpy(out->data + out->len, bytes, n);
    out->len += n;
}

static void put_text(FlBuffer *out, const char *text) { put(out, text, strlen(text)); }
static void put_char(FlBuffer *out, int c) {
    char byte = (char)c;
    put(out, &byte, 1);
}

static void put_format(FlBuffer *out, const char *format, ...) {
    char text[64];
    va_list args;
    va_start(args, format);
    int n = vsnprintf(text, sizeof text, format, args);
    va_end(args);
    if (n < 0 || (size_t)n >= sizeof text) fl_trap("runtime", 0, 0, "inspection failed");
    put(out, text, (size_t)n);
}

static void echo_string(FlBuffer *out, Word value) {
    const unsigned char *s = (const unsigned char *)fl_bytes(value);
    Word len = fl_length(value);
    put_char(out, '"');
    for (Word i = 0; i < len; i++) {
        unsigned c = s[i];
        switch (c) {
        case '\n': put_text(out, "\\n"); break;
        case '\r': put_text(out, "\\r"); break;
        case '\t': put_text(out, "\\t"); break;
        case '\f': put_text(out, "\\f"); break;
        case '"': case '\\': put_char(out, '\\'); put_char(out, c); break;
        default:
            if (c == 0xc2 && i + 1 < len && s[i + 1] < 0xa0) c = s[++i];
            else if (c >= 32 && c != 127) { put_char(out, c); break; }
            put_format(out, "\\u{%04X}", c);
        }
    }
    put_char(out, '"');
}

static void inspect(FlBuffer *out, Word value, const char *p, const EchoType *parent, unsigned depth) {
    if (depth >= 256) { put_text(out, "..."); return; }
    switch (*p++) {
    case 'I': put_format(out, "%" PRId64, value); return;
    case 'G': {
        char buf[40];
        int n = format_float(buf, as_float(value), 1);
        put(out, buf, n);
        return;
    }
    case 'B': put_text(out, value ? "True" : "False"); return;
    case 'N': put_text(out, "Nil"); return;
    case 'S': echo_string(out, value); return;
    case 'Q': {
        Word text = fl_bit_array_inspect(fl_copy(value));
        put(out, fl_bytes(text), fl_length(text));
        fl_drop(text);
        return;
    }
    case 'F': {
        int n = atoi(p);
        put_text(out, "//fn(");
        for (int i = 0; i < n; i++) {
            if (i) put_text(out, ", ");
            if (i < 26) put_char(out, 'a' + i);
            else put_format(out, "arg%d", i);
        }
        put_text(out, ") { ... }");
        return;
    }
    case 'L': {
        // Like Gleam's inspector, display nonempty printable ASCII lists as charlists.
        int chars = *p == 'I' && fl_tag(value);
        for (Word xs = value; chars && fl_tag(xs); xs = fl_field_borrow(xs, 1)) {
            Word n = fl_field_borrow(xs, 0);
            chars = n >= 32 && n <= 126;
        }
        put_text(out, chars ? "charlist.from_string(\"" : "[");
        for (Word xs = value; fl_tag(xs); xs = fl_field_borrow(xs, 1)) {
            Word item = fl_field_borrow(xs, 0);
            if (chars) put_char(out, (int)item);
            else {
                if (xs != value) put_text(out, ", ");
                inspect(out, item, p, parent, depth + 1);
            }
        }
        put_text(out, chars ? "\")" : "]");
        return;
    }
    case 'R': {
        for (int i = atoi(p); i > 0; i--) parent = parent->parent;
        inspect(out, value, parent->layout, parent->parent, depth);
        return;
    }
    case 'D': case 'T': {
        EchoType here = {p - 1, parent};
        char end = ';';
        if (p[-1] == 'D') {
            parent = &here;
            end = ')';
            for (Word tag = fl_tag(value); tag > 0; tag--) {
                p = strchr(p, '(') + 1;
                while (*p != ')') p = skip_layout(p);
                p++;
            }
            const char *name = p;
            p = strchr(p, '(');
            put(out, name, (size_t)(p - name));
            if (*++p == ')') return;
        } else put_char(out, '#');
        put_char(out, '(');
        for (Word i = 0; *p != end; i++, p = skip_layout(p)) {
            if (i) put_text(out, ", ");
            if (*p == ':') {
                const char *label = ++p;
                p = strchr(label, ':') + 1;
                put(out, label, (size_t)(p - label));
                put_char(out, ' ');
            }
            inspect(out, fl_field_borrow(value, i), p, parent, depth + 1);
        }
        put_char(out, ')');
        return;
    }
    default: put_text(out, "<opaque>"); return;
    }
}

// Use the same printer as echo. Other threads can still log while a value
// is being formatted.
Word fl_inspect(Word value, Word schema) {
    FlBuffer out = {0};
    inspect(&out, value, fl_bytes(schema), NULL, 0);
    Word result = fl_buffer_finish(&out);
    if (!strchr("IGBN", *fl_bytes(schema))) fl_drop(value);
    fl_drop(schema);
    return result;
}

static _Noreturn void fail(Word text, Word message, Word location, const char *prefix) {
    lock_stream(stderr);
    fprintf(stderr, "%s: %s", fl_bytes(location), prefix);
    fwrite(fl_bytes(text), 1, (size_t)fl_length(text), stderr);
    if (fl_length(message)) {
        fputs(": ", stderr);
        fwrite(fl_bytes(message), 1, (size_t)fl_length(message), stderr);
    }
    fputc('\n', stderr);
    unlock_stream(stderr);
    fl_drop(text);
    fl_drop(message);
    fl_drop(location);
    exit(70);
}

_Noreturn Word fl_panic(Word kind, Word message, Word location) {
    fail(kind, message, location, "");
}

_Noreturn Word fl_assert_fail(Word test, Word message, Word location) {
    fail(test, message, location, "assertion failed: ");
}

Word fl_echo(Word value, Word message, Word location, Word schema) {
    // Keep the label and value together even when workers echo concurrently.
    // Format before locking so a deep value never holds up other writers.
    FlBuffer text = {0};
    put(&text, fl_bytes(location), (size_t)fl_length(location));
    if (fl_length(message)) {
        put_char(&text, ' ');
        put(&text, fl_bytes(message), (size_t)fl_length(message));
    }
    put_char(&text, '\n');
    inspect(&text, value, fl_bytes(schema), NULL, 0);
    put_char(&text, '\n');
    lock_stream(stderr);
    int failed = fwrite(text.data, 1, text.len, stderr) != text.len || fflush(stderr) == EOF;
    unlock_stream(stderr);
    free(text.storage);
    if (failed) fl_trap("runtime", 0, 0, "write failed");
    fl_drop(message);
    fl_drop(location);
    fl_drop(schema);
    return value;
}

// C17 §5.1.2.2.1: argv strings live until program termination. Keep the
// vector read-only after startup and leave argv[0] out of both APIs.
static int arg_count;
static char **arguments;

Word fl_args_all(void) {
    Word list = fl_make(0, 0, 0, NULL);
    for (int i = arg_count - 1; i > 0; --i) {
        const char *s = arguments[i];
        size_t n = strlen(s);
        if (!fl_valid_utf8((const unsigned char *)s, n)) {
            fl_drop(list);
            return error_result("argument is not valid UTF-8");
        }
        list = fl_make(1, 2, 3, (Word[]){fl_literal(s, (Word)n), list});
    }
    return fl_make(0, 1, 1, &list);
}

Word fl_args_matches(Word value) {
    String *s = (String *)value;
    Word matches = arg_count == 2 && strlen(arguments[1]) == s->len &&
                   memcmp(arguments[1], s->bytes, s->len) == 0;
    fl_drop(value);
    return matches;
}

// Workers can set the status too. Read it only after the entry scope joins.
static _Atomic unsigned char exit_status;

Word fl_process_set_exit_status(Word code) {
    exit_status = (unsigned char)code;
    return 0;
}

Word fl_exit_status(void) { return exit_status; }

#ifndef FLINT_NO_MAIN
#ifdef _WIN32
// The CRT's argv uses the ANSI code page. Decode the UTF-16 command line
// instead. An unpaired surrogate becomes a byte that fails UTF-8
// validation, so args.all reports it just as Linux reports invalid bytes.
static char **utf8_arguments(int *count) {
    int n;
    wchar_t **wide = CommandLineToArgvW(GetCommandLineW(), &n);
    char **out = wide ? calloc((size_t)n + 1, sizeof *out) : NULL;
    if (!out) fl_trap("runtime", 0, 0, "arguments unavailable");
    for (int i = 0; i < n; i++) {
        int len = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide[i], -1, NULL, 0, NULL, NULL);
        out[i] = malloc(len > 0 ? (size_t)len : 2);
        if (!out[i]) fl_trap("runtime", 0, 0, "out of memory");
        if (len <= 0) memcpy(out[i], "\xff", 2);
        else WideCharToMultiByte(CP_UTF8, 0, wide[i], -1, out[i], len, NULL, NULL);
    }
    LocalFree(wide);
    *count = n;
    return out;
}
#endif

int main(int argc, char **argv) {
#ifdef _WIN32
    argv = utf8_arguments(&argc);
    // Text mode would translate \n to \r\n and stop reading at 0x1A.
    // Keep every byte identical to Linux on all three standard streams.
    _setmode(_fileno(stdin), _O_BINARY);
    _setmode(_fileno(stdout), _O_BINARY);
    _setmode(_fileno(stderr), _O_BINARY);
#endif
    arg_count = argc;
    arguments = argv;
    fl_entry();
    return (int)fl_exit_status();
}
#endif
