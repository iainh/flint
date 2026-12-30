#include "rt.h"

// src/sema.zig lowers println_int to these two consuming calls.
Word fl_println_int(Word value) { return fl_println(fl_to_string(value)); }

// src/task_map.c gives invoke an owned copy of the closure and one item.
// Field zero is the uncounted code pointer. Its callee consumes both words
// and can read the captured environment from the remaining fields.
static Word invoke(Word closure, Word item) {
    Word (*code)(Word, Word) = (Word (*)(Word, Word))fl_field_borrow(closure, 0);
    return code(closure, item);
}

Word fl_task_map_run(Word items, Word callback, Word limit, Word (*apply)(Word, Word),
                     Word fallible, Word input_managed, Word output_managed, Word error_managed);

// src/task_abi.zig and src/native.zig: map has no child error payload and
// no user limit. Keep the pool's extra arguments out of emitted Flint calls.
#define MAP(layout, in_mask, out_mask)                                                        \
    Word fl_task_map_limit_##layout(Word items, Word callback, Word limit) {                   \
        return fl_task_map_run(items, callback, limit, invoke, 0, in_mask, out_mask, 0);      \
    }                                                                                        \
    Word fl_task_map_##layout(Word items, Word callback) {                                    \
        return fl_task_map_limit_##layout(items, callback, INT64_MAX);                        \
    }

MAP(ss, 0, 0)
MAP(sm, 0, 1)
MAP(ms, 1, 0)
MAP(mm, 1, 1)
