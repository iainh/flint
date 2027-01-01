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

// A group owns the reports until join. Each callback temporarily binds its
// source index, including when a worker helps another job on the same stack.
typedef struct FlTaskReport FlTaskReport;
typedef struct { FlTaskReport *items; size_t count, capacity; } FlTaskReports;
typedef struct { FlTaskReports *reports; Word index; } FlTaskSink;
FlTaskSink fl_task_bind_reports(FlTaskSink sink);
// Native bindings keep one token per independent failure. Initialize it to
// zero, or set reported if the application already received this cause.
// Reuse it when finalize repeats a step error. All strings are copied.
typedef struct { _Bool reported; } FlTaskOccurrence;
void fl_task_report_teardown(FlTaskOccurrence *cause, const char *resource, const char *operation,
                             const char *domain, Word code);
// Borrow a task.TeardownReport value and record a copy of its fields.
void fl_task_report_value(Word report);
Word fl_task_take_reports(FlTaskReports *reports);
void fl_task_forward_reports(FlTaskReports *reports);

// A teardown-only failure has no RuntimeCause. Fieldless causes take no detail.
static inline Word fl_task_failure_with(Word cause, Word detail, FlTaskReports *reports) {
    Word list = fl_task_take_reports(reports);
    if (cause < 0) return fl_make2(0, 3, fl_make(1, 0, 0, NULL), list);
    Word primary = cause == FL_TASK_LAUNCH_FAILED || cause == FL_TASK_WAIT_CAPACITY_FULL
                       ? fl_make(cause, 0, 0, NULL)
                       : fl_make(cause, 1, cause == FL_TASK_SUPERVISOR_ESCALATED, &detail);
    return fl_make2(0, 3, fl_make1(0, 1, primary), list);
}
static inline Word fl_task_failure(Word cause, Word detail) {
    return fl_task_failure_with(cause, detail, &(FlTaskReports){0});
}

// TryRuntimeFailed(failure) and TryChildFailed(error, teardown).
static inline Word fl_task_try_runtime(Word failure) { return fl_make(1, 1, 1, &failure); }
static inline Word fl_task_try_child(Word error, Word error_managed, FlTaskReports *reports) {
    return fl_make2(0, 2 | (error_managed ? 1 : 0), error, fl_task_take_reports(reports));
}

static inline Word fl_task_error(Word failure) { return fl_make(1, 1, 1, &failure); }
// A local task failure is a normal return of Error(failure).
static inline Word fl_task_call_error(Word failure) { return fl_task_call_ok(fl_task_error(failure), 1); }

#endif
