#include "rt.h"

// src/sema.zig lowers println_int to these two consuming calls.
Word fl_println_int(Word value) { return fl_println(fl_to_string(value)); }

// src/task_map.c gives invoke an owned copy of the closure and one item.
// Field zero is the uncounted code pointer. Both adapters forward the
// checked box unchanged. Only fl_task_enter1/2 may take its success field
// or release prepared arguments on refusal (src/task_failure.h).
static Word invoke(Word closure, Word item) {
    Word (*code)(Word, Word) = (Word (*)(Word, Word))fl_field_borrow(closure, 0);
    return code(closure, item);
}

Word fl_actor_launch(Word owner, Word run, Word initial, Word capacity, Word max_waiters, Word (*apply)(Word, Word));
Word fl_actor_launch_run(Word owner, Word run, Word initial, Word capacity, Word max_waiters) {
    return fl_actor_launch(owner, run, initial, capacity, max_waiters, invoke);
}

Word fl_native_launch(Word scope, Word run, Word init, Word capacity, Word wake, Word (*apply)(Word, Word));
Word fl_native_launch_run(Word scope, Word run, Word init, Word capacity, Word wake) {
    return fl_native_launch(scope, run, init, capacity, wake, invoke);
}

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

Word fl_task_scope_enter(Word body, Word (*apply)(Word, Word), Word result_managed);
Word fl_task_start_run(Word owner, Word work, Word (*apply)(Word), Word managed);

static Word invoke_child(Word closure) {
    Word (*code)(Word) = (Word (*)(Word))fl_field_borrow(closure, 0);
    return code(closure);
}

Word fl_task_fail_fast(Word result, Word error_managed);
Word fl_task_fail_fast_s(Word result) { return fl_task_fail_fast(result, 0); }
Word fl_task_fail_fast_m(Word result) { return fl_task_fail_fast(result, 1); }

Word fl_task_scope_s(Word body) { return fl_task_scope_enter(body, invoke, 0); }
Word fl_task_scope_m(Word body) { return fl_task_scope_enter(body, invoke, 1); }
Word fl_task_start_s(Word owner, Word work) { return fl_task_start_run(owner, work, invoke_child, 0); }
Word fl_task_start_m(Word owner, Word work) { return fl_task_start_run(owner, work, invoke_child, 1); }

// src/task_race.c and src/blocking_pool.c, by the callback's layout.
Word fl_task_race_run(Word first, Word second, Word (*apply)(Word), Word managed);
Word fl_task_race_ok_run(Word first, Word second, Word (*apply)(Word), Word error_managed);
Word fl_task_with_timeout_run(Word body, Word ms, Word (*apply)(Word), Word managed);
Word fl_task_blocking_run(Word work, Word (*apply)(Word), Word managed);

Word fl_task_race_s(Word first, Word second) { return fl_task_race_run(first, second, invoke_child, 0); }
Word fl_task_race_m(Word first, Word second) { return fl_task_race_run(first, second, invoke_child, 1); }
Word fl_task_race_ok_s(Word first, Word second) { return fl_task_race_ok_run(first, second, invoke_child, 0); }
Word fl_task_race_ok_m(Word first, Word second) { return fl_task_race_ok_run(first, second, invoke_child, 1); }
Word fl_task_with_timeout_s(Word body, Word ms) { return fl_task_with_timeout_run(body, ms, invoke_child, 0); }
Word fl_task_with_timeout_m(Word body, Word ms) { return fl_task_with_timeout_run(body, ms, invoke_child, 1); }
Word fl_task_blocking_s(Word work) { return fl_task_blocking_run(work, invoke_child, 0); }
Word fl_task_blocking_m(Word work) { return fl_task_blocking_run(work, invoke_child, 1); }
