#include "rt.h"
#include "pool.h"
#include "task_failure.h"
#include <stdatomic.h>
#include <stdlib.h>

// DESIGN §17, after Eio switches: the scope owns the join, while a handle
// grants one read. Only the owning body touches the linked list. The group
// lock publishes each record to a worker and its result back to the waiter.
//
// Each child moves Unstarted -> Entered -> Completed or Abnormal. The
// runtime owns the closure only while Unstarted and the value only while
// Completed and untaken. Join cleanup drops exactly those.
enum { UNSTARTED, ENTERED, COMPLETED, ABNORMAL };

typedef struct Scope Scope;
typedef struct Child Child;
struct Child {
    Child *next;
    Scope *scope;
    Word (*invoke)(Word);
    Word work, value;
    long index;
    unsigned char state;
    _Bool consumed, managed, owned;
};

struct Scope {
    FlGroup *group;
    Child *children;
    atomic_long cause; // first RuntimeCause tag observed, or -1
    long detail;       // written once by the thread that set cause
    long started;
    Word error;        // try_all: the first child Error(e), owned here
    _Bool error_managed;
};

// Not a RuntimeCause: a child's application Error reported by fail_fast.
enum { CHILD_ERROR = 100 };

// The child this thread is running, for fail_fast. Helping a join can run
// other children on the same stack, so each entry restores the previous one.
static _Thread_local Child *running;

Word fl_task_abandon(void) { return fl_make(FL_CALL_ABNORMAL, 0, 0, NULL); }

Word fl_task_is_cancelled(void) { return fl_group_current_cancelled(); }

// DESIGN §17: a suspension point observes cancellation on the abnormal path.
Word fl_task_yield(void) {
    if (fl_group_current_cancelled()) return fl_task_abandon();
    fl_group_yield();
    // The job run meanwhile may have cancelled this one, e.g. a race winner.
    if (fl_group_current_cancelled()) return fl_task_abandon();
    return fl_task_call_ok(0, 0);
}

// A job can be cancelled after the pool claims it. Only refusal leaves the
// arguments with the shim. An entered callee has consumed them even when
// it exits abnormally.
static FlInvokeStatus finish_call(Word call, Word closure, Word item, int item_managed, Word *out) {
    FlCallStatus status = fl_tag(call);
    if (status == FL_CALL_OK) {
        *out = fl_take_field(call, 0);
        return FL_OK;
    }
    fl_drop(call);
    if (status == FL_CALL_REFUSED) {
        fl_drop(closure);
        if (item_managed) fl_drop(item);
    }
    return FL_ABNORMAL;
}

FlInvokeStatus fl_task_enter1(Word (*apply)(Word), Word arg, Word *out) {
    Word call = fl_group_current_cancelled() ? fl_make(FL_CALL_REFUSED, 0, 0, NULL) : apply(arg);
    return finish_call(call, arg, 0, 0, out);
}

FlInvokeStatus fl_task_enter2(Word (*apply)(Word, Word), Word closure, Word item, int item_managed, Word *out) {
    Word call = fl_group_current_cancelled() ? fl_make(FL_CALL_REFUSED, 0, 0, NULL) : apply(closure, item);
    return finish_call(call, closure, item, item_managed, out);
}

static void fail(Scope *scope, long cause, long detail) {
    long none = -1;
    if (atomic_compare_exchange_strong(&scope->cause, &none, cause)) scope->detail = detail;
    fl_group_cancel(scope->group);
}

static void run_child(void *ctx) {
    Child *child = ctx;
    child->state = ENTERED;
    Word value;
    Child *saved = running;
    running = child;
    FlInvokeStatus status = fl_task_enter1(child->invoke, child->work, &value);
    running = saved;
    if (status == FL_OK) {
        child->value = value;
        child->owned = 1;
        child->state = COMPLETED;
    } else {
        child->state = ABNORMAL;
        fail(child->scope, FL_TASK_CHILD_RUNTIME_FAILED, child->index);
    }
}

FlInvokeStatus fl_task_scope_run(Word body, Word (*apply)(Word, Word), Word result_managed, Word *out_result) {
    Scope scope = {.group = fl_group_new()};
    atomic_init(&scope.cause, -1);
    if (!scope.group) {
        fl_drop(body);
        *out_result = fl_task_error(fl_task_failure(FL_TASK_LAUNCH_FAILED, 0));
        return FL_OK;
    }
    Word owner = fl_make(0, 1, 0, (Word[]){(Word)&scope});
    // Initialization comes from the entry status alone, never from the
    // result word or from the group's cancellation state.
    Word result = 0;
    int initialized = fl_task_enter2(apply, body, owner, 1, &result) == FL_OK;
    int status = fl_group_join_status(scope.group);
    while (scope.children) {
        Child *child = scope.children;
        scope.children = child->next;
        // No worker can still be reading a borrowed capture after the join.
        if (child->state == UNSTARTED) fl_drop(child->work);
        else if (child->state == COMPLETED && child->owned && child->managed) fl_drop(child->value);
        free(child);
    }
    // A body result displaced by a late failure is still initialized.
    int ok = status == FL_GROUP_OK && initialized;
    if (!ok && initialized && result_managed) fl_drop(result);
    long cause = atomic_load(&scope.cause);
    if (status == FL_GROUP_OUTER_CANCELLED) {
        if (cause == CHILD_ERROR && scope.error_managed) fl_drop(scope.error);
        return FL_ABNORMAL;
    }
    // try_all bodies return Result(_, e): report the first child Error as
    // the body's own Error, for settle in src/task.fl.
    if (!ok && cause == CHILD_ERROR) {
        Word error = fl_make(1, 1, scope.error_managed, &scope.error);
        *out_result = fl_make(0, 1, 1, &error);
        return FL_OK;
    }
    if (!ok) {
        *out_result = fl_task_error(fl_task_failure(cause < 0 ? FL_TASK_LAUNCH_FAILED : cause, scope.detail));
        return FL_OK;
    }
    *out_result = fl_make(0, 1, result_managed, &result);
    return FL_OK;
}

// src/task.fl fail_fast: the first Error any child of this scope reports
// wins. Keep a reference to its payload and stop admitting work.
Word fl_task_fail_fast(Word result, Word error_managed) {
    Child *child = running;
    if (child && fl_tag(result) == 1) {
        Scope *scope = child->scope;
        long none = -1;
        if (atomic_compare_exchange_strong(&scope->cause, &none, CHILD_ERROR)) {
            scope->error = fl_field(result, 0);
            scope->error_managed = error_managed;
            scope->detail = child->index;
        }
        fl_group_cancel(scope->group);
    }
    return result;
}

// Outer cancellation leaves abnormally instead of returning a local Result.
Word fl_task_scope_enter(Word body, Word (*apply)(Word, Word), Word result_managed) {
    Word result;
    if (fl_task_scope_run(body, apply, result_managed, &result) == FL_OK) return fl_task_call_ok(result, 1);
    return fl_task_abandon();
}

Word fl_task_start_run(Word owner, Word work, Word (*invoke)(Word), Word managed) {
    Scope *scope = (Scope *)fl_field(owner, 0);
    fl_drop(owner);
    Child *child = calloc(1, sizeof *child);
    if (child) {
        child->scope = scope;
        child->index = scope->started++;
        child->invoke = invoke;
        child->managed = managed;
        child->work = work;
        child->next = scope->children;
        scope->children = child;
        if (!fl_group_start(scope->group, run_child, child)) {
            fail(scope, FL_TASK_LAUNCH_FAILED, 0);
            child = NULL;
        }
    } else {
        fail(scope, FL_TASK_LAUNCH_FAILED, 0);
        fl_drop(work);
    }
    // A refused start carries no result slot. Even if the body discards
    // this right, cancellation forces the enclosing scope to report it.
    return fl_make(0, 1, 0, (Word[]){(Word)child});
}

// DESIGN §17: discard consumes the right, but leaves ownership of any
// eventual result with the scope. Only the body accesses consumed.
static Child *consume(Word handle) {
    Child *child = (Child *)fl_field(handle, 0);
    fl_drop(handle);
    if (!child || child->consumed) return NULL;
    child->consumed = 1;
    return child;
}

static Child *awaited(Word handle) {
    Child *child = (Child *)fl_field(handle, 0);
    fl_drop(handle);
    // A refused start already failed the scope. A second read cannot pass
    // task_rights.zig, but it must not resume the body either.
    if (!child) return NULL;
    if (child->consumed) {
        fail(child->scope, FL_TASK_CHILD_RUNTIME_FAILED, child->index);
        return NULL;
    }
    child->consumed = 1;
    fl_group_wait(child->scope->group, child);
    // A failed sibling or an outer cancellation also stops the body here.
    if (fl_group_cancelled(child->scope->group) || child->state != COMPLETED) {
        fail(child->scope, FL_TASK_CHILD_RUNTIME_FAILED, child->index);
        return NULL;
    }
    child->owned = 0;
    return child;
}

// Move an initialized result out exactly once. On failure leave *out_value
// untouched: the caller must take its abnormal path.
FlInvokeStatus fl_task_await_run(Word handle, Word *out_value) {
    Child *child = awaited(handle);
    if (!child) return FL_ABNORMAL;
    *out_value = child->value;
    return FL_OK;
}

// src/task.fl await_status: Ok(value) or Error(Nil). The Ok box takes the
// managed reference, if any (rt.h).
Word fl_task_await_status(Word handle) {
    Child *child = awaited(handle);
    if (!child) return fl_make(1, 1, 0, (Word[]){0});
    return fl_make(0, 1, child->managed, &child->value);
}

Word fl_task_discard_run(Word handle) {
    consume(handle);
    return 0; // Nil; the parent still drains the job.
}
