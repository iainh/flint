#ifndef FLINT_TASK_FAILURE_H
#define FLINT_TASK_FAILURE_H
// Include rt.h first; it has no include guard.
#include <stddef.h>

// src/task.fl declares these constructors in this order. Option is
// Some = 0, None = 1, and List is [] = 0, [x, ..] = 1 (src/option.fl).
enum {
    FL_TASK_INVALID_CONCURRENCY,
    FL_TASK_INVALID_TIMEOUT,
    FL_TASK_LAUNCH_FAILED,
    FL_TASK_WAIT_CAPACITY_FULL,
    FL_TASK_SUPERVISOR_ESCALATED,
    FL_TASK_CHILD_RUNTIME_FAILED,
};

// DESIGN §§17, 21: runtime-facing callbacks report whether they produced
// a value. FL_ABNORMAL leaves the output untouched and the inputs released.
typedef enum { FL_OK = 0, FL_ABNORMAL = 1 } FlInvokeStatus;

// Checked calls return a managed box. Only OK has a field; only REFUSED
// leaves ownership of the prepared arguments with the caller.
typedef enum { FL_CALL_OK = 0, FL_CALL_REFUSED = 1, FL_CALL_ABNORMAL = 2 } FlCallStatus;
static inline Word fl_task_call_ok(Word value, Word managed) { return fl_make1(FL_CALL_OK, managed, value); }
Word fl_task_abandon(void);

// Entry takes ownership even when cancellation prevents invocation. The
// closure is always managed; a map item can also be a raw scalar.
FlInvokeStatus fl_task_enter1(Word (*apply)(Word), Word arg, Word *out);
FlInvokeStatus fl_task_enter2(Word (*apply)(Word, Word), Word closure, Word item, int item_managed, Word *out);

// TaskFailure(Some(cause), []). Fieldless causes take no detail word.
static inline Word fl_task_failure(Word cause, Word detail) {
    Word primary = cause == FL_TASK_LAUNCH_FAILED || cause == FL_TASK_WAIT_CAPACITY_FULL
                       ? fl_make(cause, 0, 0, NULL)
                       : fl_make(cause, 1, cause == FL_TASK_SUPERVISOR_ESCALATED, &detail);
    Word some = fl_make(0, 1, 1, &primary);
    return fl_make(0, 2, 3, (Word[]){some, fl_make(0, 0, 0, NULL)});
}

// TryRuntimeFailed(failure) and TryChildFailed(error, []).
static inline Word fl_task_try_runtime(Word failure) { return fl_make(1, 1, 1, &failure); }
static inline Word fl_task_try_child(Word error, Word error_managed) {
    return fl_make(0, 2, 2 | (error_managed ? 1 : 0), (Word[]){error, fl_make(0, 0, 0, NULL)});
}

static inline Word fl_task_error(Word failure) { return fl_make(1, 1, 1, &failure); }
// A local task failure is a normal return of Error(failure).
static inline Word fl_task_call_error(Word failure) { return fl_task_call_ok(fl_task_error(failure), 1); }

#endif
