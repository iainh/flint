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

// The lookup driver calls a unary closure with the same ownership as map.
Word fl_invoke_map(Word closure, Word item) { return invoke(closure, item); }

Word fl_task_map_run(Word items, Word callback, Word limit, Word (*apply)(Word, Word),
                     Word fallible, Word input_managed, Word output_managed, Word error_managed);

// src/task_abi.zig: keep the pool's extra arguments out of emitted calls.
#define MAP(name, layout, fallible, input, output, error)                                     \
    Word fl_task_##name##_limit_##layout(Word items, Word callback, Word limit) {             \
        return fl_task_map_run(items, callback, limit, invoke, fallible, input, output, error); \
    }                                                                                        \
    Word fl_task_##name##_##layout(Word items, Word callback) {                               \
        return fl_task_##name##_limit_##layout(items, callback, INT64_MAX);                  \
    }

#define LAYOUT(layout, input, output)                 \
    MAP(map, layout, 0, input, output, 0)             \
    MAP(try_map, layout##s, 1, input, output, 0)      \
    MAP(try_map, layout##m, 1, input, output, 1)

LAYOUT(ss, 0, 0)
LAYOUT(sm, 0, 1)
LAYOUT(ms, 1, 0)
LAYOUT(mm, 1, 1)

Word fl_task_scope_run(Word body, Word (*apply)(Word, Word));
Word fl_task_start_run(Word owner, Word work, Word (*apply)(Word), Word managed);

static Word invoke_child(Word closure) {
    Word (*code)(Word) = (Word (*)(Word))fl_field_borrow(closure, 0);
    return code(closure);
}

Word fl_task_scope(Word body) { return fl_task_scope_run(body, invoke); }
Word fl_task_start_s(Word owner, Word work) { return fl_task_start_run(owner, work, invoke_child, 0); }
Word fl_task_start_m(Word owner, Word work) { return fl_task_start_run(owner, work, invoke_child, 1); }
