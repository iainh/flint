#include "rt.h"
#include "pool.h"
#include "task_failure.h"
#include "actor.h"
#include "pal_thread.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

// Only failing cleanups take the lock. A join owns the vector exclusively
// once the last callback has finished, even if it returned abnormally.
struct FlTaskReport {
    Word index, resource, operation, domain, code;
    size_t order;
};
static pal_mutex report_lock = PAL_MUTEX_INIT;
static _Thread_local FlTaskSink sink;

FlTaskSink fl_task_bind_reports(FlTaskSink next) {
    FlTaskSink saved = sink;
    sink = next;
    return saved;
}

static void append_report(FlTaskReport report) {
    FlTaskReports *r = sink.reports;
    if (!r) fl_trap("runtime", 0, 0, "teardown outside a task boundary");
    if (r->count == r->capacity) {
        if (r->capacity > SIZE_MAX / 2 / sizeof report) fl_trap("runtime", 0, 0, "too many teardown reports");
        r->capacity = r->capacity ? r->capacity * 2 : 4;
        r->items = realloc(r->items, r->capacity * sizeof report);
        if (!r->items) fl_trap("runtime", 0, 0, "out of memory recording teardown");
    }
    report.index = sink.index;
    report.order = r->count;
    r->items[r->count++] = report;
}

void fl_task_report_teardown(FlTaskOccurrence *cause, const char *resource, const char *operation,
                             const char *domain, Word code) {
    pal_mutex_lock(&report_lock);
    if (!cause->reported) {
        cause->reported = 1;
        append_report((FlTaskReport){.resource = fl_literal(resource, strlen(resource)),
                                     .operation = fl_literal(operation, strlen(operation)),
                                     .domain = fl_literal(domain, strlen(domain)), .code = code});
    }
    pal_mutex_unlock(&report_lock);
}

// TeardownReport(child_index, resource, operation, domain, code) returned
// by a native binding. The current sink supplies the child index.
void fl_task_report_value(Word report) {
    pal_mutex_lock(&report_lock);
    append_report((FlTaskReport){.resource = fl_field(report, 1), .operation = fl_field(report, 2),
                                 .domain = fl_field(report, 3), .code = fl_field_borrow(report, 4)});
    pal_mutex_unlock(&report_lock);
}

static int compare_reports(const void *a, const void *b) {
    const FlTaskReport *x = a, *y = b;
    if (x->index != y->index) return x->index < y->index ? -1 : 1;
    return (x->order > y->order) - (x->order < y->order);
}

// An outer cancellation has no return slot for a local failure. Move each
// occurrence to the enclosing child, keeping the inner group's order.
void fl_task_forward_reports(FlTaskReports *r) {
    if (!r->count) return;
    qsort(r->items, r->count, sizeof *r->items, compare_reports);
    pal_mutex_lock(&report_lock);
    for (size_t i = 0; i < r->count; i++) append_report(r->items[i]);
    pal_mutex_unlock(&report_lock);
    free(r->items);
    *r = (FlTaskReports){0};
}

Word fl_task_take_reports(FlTaskReports *r) {
    Word list = fl_make(0, 0, 0, NULL);
    if (!r->count) return list;
    qsort(r->items, r->count, sizeof *r->items, compare_reports);
    while (r->count) {
        FlTaskReport *item = &r->items[--r->count];
        Word fields[] = {item->index, item->resource, item->operation, item->domain, item->code};
        list = fl_make2(1, 3, fl_make(0, 5, 14, fields), list);
    }
    free(r->items);
    *r = (FlTaskReports){0};
    return list;
}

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
    FlActorOwner owner; // first: actors attach through the scope box
    FlGroup *group;
    FlTaskReports reports;
    Child *children;
    FlActorLink *actors;
    atomic_long cause; // first RuntimeCause tag observed, or -1
    Word detail;       // child index or managed supervisor label, including on Win64
    long started;
    Word error;        // try_all: the first child Error(e), owned here
    _Bool error_managed;
};

static void attach_scope(FlActorOwner *owner, FlActorLink *link) {
    Scope *scope = (Scope *)owner;
    link->sink = (FlTaskSink){&scope->reports, scope->started++};
    link->next = scope->actors;
    scope->actors = link;
}

void fl_task_attach_actor(Word owner, FlActorLink *link) {
    FlActorOwner *o = (FlActorOwner *)fl_field_borrow(owner, 0);
    o->attach(o, link);
    fl_drop(owner);
}

// Only the body thread touches started. A supervisor reserves its index
// before its first child so that every generation reports under it.
int fl_task_reserve_sink(Word owner, FlTaskSink *sink) {
    FlActorOwner *o = (FlActorOwner *)fl_field_borrow(owner, 0);
    if (o->attach != attach_scope) return 0;
    Scope *scope = (Scope *)o;
    *sink = (FlTaskSink){&scope->reports, scope->started++};
    return 1;
}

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

static int fail(Scope *scope, long cause, Word detail) {
    long none = -1;
    int first = atomic_compare_exchange_strong(&scope->cause, &none, cause);
    if (first) scope->detail = detail;
    fl_group_cancel(scope->group);
    return first;
}

static void run_child(void *ctx) {
    Child *child = ctx;
    child->state = ENTERED;
    Word value;
    Child *saved = running;
    running = child;
    FlTaskSink previous = fl_task_bind_reports((FlTaskSink){&child->scope->reports, child->index});
    FlInvokeStatus status = fl_task_enter1(child->invoke, child->work, &value);
    fl_task_bind_reports(previous);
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
    Scope scope = {.owner = {attach_scope}, .group = fl_group_new()};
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
    FlTaskSink previous = fl_task_bind_reports((FlTaskSink){&scope.reports, -1});
    int initialized = fl_task_enter2(apply, body, owner, 1, &result) == FL_OK;
    fl_task_bind_reports(previous);
    for (FlActorLink *a = scope.actors; a; a = a->next) a->close(a);
    while (scope.actors) {
        FlActorLink *a = scope.actors;
        scope.actors = a->next;
        if (a->join) a->join(a);
        else fl_group_join(a->group);
        // The escalation label is a managed String. Only the first cause keeps it.
        if (a->escalated) {
            if (!fail(&scope, FL_TASK_SUPERVISOR_ESCALATED, a->escalated)) fl_drop(a->escalated);
        } else if (a->failed) fail(&scope, FL_TASK_CHILD_RUNTIME_FAILED, a->sink.index);
        fl_drop(a->mailbox);
    }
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
    int ok = status == FL_GROUP_OK && initialized && !scope.reports.count;
    if (!ok && initialized && result_managed) fl_drop(result);
    long cause = atomic_load(&scope.cause);
    if (status == FL_GROUP_OUTER_CANCELLED) {
        if (cause == CHILD_ERROR && scope.error_managed) fl_drop(scope.error);
        if (cause == FL_TASK_SUPERVISOR_ESCALATED) fl_drop(scope.detail);
        fl_task_forward_reports(&scope.reports);
        return FL_ABNORMAL;
    }
    // try_all's private body returns Result(_, TryTaskFailure(e)). Only
    // after joining can we attach reports from the cancelled siblings.
    if (!ok && cause == CHILD_ERROR) {
        Word error = fl_task_error(fl_task_try_child(scope.error, scope.error_managed, &scope.reports));
        *out_result = fl_make(0, 1, 1, &error);
        return FL_OK;
    }
    if (!ok) {
        if (cause < 0 && !initialized) cause = FL_TASK_LAUNCH_FAILED;
        *out_result = fl_task_error(fl_task_failure_with(cause, scope.detail, &scope.reports));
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
        return fl_task_error(fl_task_try_child(fl_take_field(result, 0), error_managed, &(FlTaskReports){0}));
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
