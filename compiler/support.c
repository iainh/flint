#include "rt.h"

// src/sema.zig lowers println_int to these two consuming calls.
Word fl_println_int(Word value) { return fl_println(fl_to_string(value)); }

// src/llvm_backend.zig: check signed arithmetic before using the result.
// Clang's checked arithmetic builtins define the overflow case, unlike C +,-,*.
Word fl_add(Word a, Word b, const char *path, Word line, Word col) {
    Word value;
    if (__builtin_add_overflow(a, b, &value)) fl_trap(path, line, col, "integer overflow");
    return value;
}

Word fl_sub(Word a, Word b, const char *path, Word line, Word col) {
    Word value;
    if (__builtin_sub_overflow(a, b, &value)) fl_trap(path, line, col, "integer overflow");
    return value;
}

Word fl_mul(Word a, Word b, const char *path, Word line, Word col) {
    Word value;
    if (__builtin_mul_overflow(a, b, &value)) fl_trap(path, line, col, "integer overflow");
    return value;
}

Word fl_div(Word a, Word b, const char *path, Word line, Word col) {
    if (!b) fl_trap(path, line, col, "division by zero");
    if (a == INT64_MIN && b == -1) fl_trap(path, line, col, "integer overflow");
    return a / b;
}

Word fl_rem(Word a, Word b, const char *path, Word line, Word col) {
    if (!b) fl_trap(path, line, col, "remainder by zero");
    // C11 §6.5.5: even % is undefined when the quotient cannot fit.
    if (b == -1) return 0;
    return a % b;
}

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
