#define _GNU_SOURCE
#include "rt.h"
#include "native_owner.h"
#include "task_wait.h"
#include <stdatomic.h>
#include <stdlib.h>

// proposals/concurrency-api.md, native-owner protocol. Three roles touch
// the control block: the owner-thread trampoline runs setup and publishes
// its outcome, the launcher owns the join until the first dispatch entry
// publishes Live, and the enclosing scope is then the only coordinator.
// No role joins its own thread. join_claimed picks the single joiner.
//
// Requests form a FIFO ring. From head, the first `done` slots hold unread
// completions; slot `done` is next to dispatch. A completion keeps its
// slot (its credit) until take_completed reads it. One condition variable
// serves readiness, work, interrupt drain and retirement; every waiter
// rechecks its own predicate.
enum { STARTING, LIVE, STOPPING, CLOSED };

typedef struct {
    Word item; // Some(request) while queued, DispatchOutcome when done
    Word generation;
    atomic_int cancelled;
} Slot;

typedef struct {
    FlActorLink link;
    pal_mutex lock;
    pal_cond changed;
    pal_thread thread;
    Word (*invoke)(Word, Word);
    Word run, init;
    Slot *slots;
    size_t capacity, head, used, done;
    Word id, generation;
    FlSocket wake;
    void (*interrupt)(void *);
    void *context;
    int in_flight, state;
    _Bool registered, active, entered, published, exited, join_claimed, retired, stopped;
    FlInvokeStatus status;
    Word exit;
} Owner;

void (*fl_native_pause)(int published);
static _Atomic Word serial;

static Slot *slot(Owner *o, size_t offset) { return &o->slots[(o->head + offset) % o->capacity]; }

// The last handle is gone: drop the completions nobody took.
static void release(void *ctx) {
    Owner *o = ctx;
    for (size_t i = 0; i < o->done; i++) fl_drop(slot(o, i)->item);
    free(o->slots);
    pal_cond_destroy(&o->changed);
    pal_mutex_destroy(&o->lock);
    free(o);
}

static Owner *from_loop(Word loop) {
    Owner *o = (Owner *)fl_field_borrow(loop, 0);
    fl_drop(loop);
    return o;
}

static Owner *from_handle(Word handle) { return fl_external_data(handle); }

// Enter and return locked. Later dispatch observes the flags natively.
static void cancel_pending(Owner *o) {
    for (size_t i = o->done; i < o->used; i++) atomic_store(&slot(o, i)->cancelled, 1);
}

// The owner may already be parked in fl_native_next or inside C work.
// Only the first Live -> Stopping transition captures the interrupt, so
// it runs at most once, outside the lock, with no Flint code or permit.
static void shutdown_owner(FlActorLink *link) {
    Owner *o = (Owner *)link;
    void (*interrupt)(void *) = NULL;
    void *context = NULL;
    pal_mutex_lock(&o->lock);
    if (o->state == STARTING) o->state = STOPPING, o->stopped = 1;
    else if (o->state == LIVE) {
        o->state = STOPPING;
        o->stopped = 1;
        cancel_pending(o);
        if (o->registered) {
            interrupt = o->interrupt;
            context = o->context;
            o->in_flight++;
        }
        pal_cond_broadcast(&o->changed);
    }
    pal_mutex_unlock(&o->lock);
    if (!interrupt) return;
    interrupt(context);
    pal_mutex_lock(&o->lock);
    if (!--o->in_flight) pal_cond_broadcast(&o->changed);
    pal_mutex_unlock(&o->lock);
}

// After the join, escaped handles may still call every accessor. Publish
// Closed and detach the queued requests under the lock, then drop them
// outside. Completions stay readable: a supervisor or scope may join
// before the caller takes the last reply. release() frees the rest.
static void retire(Owner *o) {
    pal_mutex_lock(&o->lock);
    o->state = CLOSED;
    // No accessor reaches a slot past used once admission is closed, and
    // taking a completion only moves head within the completed prefix.
    size_t first = o->head + o->done, queued = o->used - o->done;
    o->used = o->done;
    o->wake = FL_NO_SOCKET;
    pal_mutex_unlock(&o->lock);
    for (size_t i = 0; i < queued; i++) {
        Slot *s = &o->slots[(first + i) % o->capacity];
        if (s->item) fl_drop(s->item);
        s->item = 0;
    }
    pal_mutex_lock(&o->lock);
    // The disposal loop above was the last reader of the queued suffix.
    // An escaped handle need not pin an empty, potentially large ring.
    Slot *empty = o->done ? NULL : o->slots;
    if (empty) o->slots = NULL;
    o->retired = 1;
    pal_cond_broadcast(&o->changed);
    pal_mutex_unlock(&o->lock);
    free(empty);
}

// NativeTeardownFailed(first_report, more_reports, cause): record every
// report the binding returned, once, at the current sink's child index.
static void record_reports(Word exit) {
    fl_task_report_value(fl_field_borrow(exit, 0));
    for (Word list = fl_field_borrow(exit, 1); fl_tag(list) == 1; list = fl_field_borrow(list, 1))
        fl_task_report_value(fl_field_borrow(list, 0));
}

// The scope calls this after closing every actor and owner. A concurrent
// coordinator waits for retirement instead of joining a second time.
static void join_owner(FlActorLink *link) {
    Owner *o = (Owner *)link;
    pal_mutex_lock(&o->lock);
    if (o->join_claimed) {
        while (!o->retired) pal_cond_wait(&o->changed, &o->lock);
        pal_mutex_unlock(&o->lock);
        return;
    }
    o->join_claimed = 1;
    pal_mutex_unlock(&o->lock);
    // Mandatory joins are never refused: lend the permit only if we can.
    int parked = fl_group_park_begin();
    pal_thread_join(o->thread);
    if (parked == 2) fl_group_park_end();
    Word exit = o->exit;
    o->exit = 0;
    FlTaskSink saved = fl_task_bind_reports(link->sink);
    // Live setup has no typed exit slot in an unsupervised scope. An
    // abnormal return or a late NativeSetupFailed fails this child index.
    if (o->status != FL_OK || fl_tag(exit) == 1) link->failed = 1;
    else if (fl_tag(exit) == 2) record_reports(exit);
    fl_task_bind_reports(saved);
    retire(o);
    if (exit) fl_drop(exit);
}

// A failed handler can bypass both native_complete and native_leave.
// No completion can arrive once dispatch has unwound. Close admission
// and drain any external interrupt before publishing that exit.
static void leave_locked(Owner *o) {
    if (o->state == LIVE) {
        o->state = STOPPING;
        cancel_pending(o);
    }
    o->active = 0;
    o->registered = 0;
    while (o->in_flight) pal_cond_wait(&o->changed, &o->lock);
}

// Setup's reports go straight to the scope's sink, on both normal and
// abnormal returns. The trampoline never joins or frees the owner.
static PAL_THREAD_FN(trampoline) {
    Owner *o = arg;
    FlTaskSink saved = fl_task_bind_reports(o->link.sink);
    Word managed = fl_field_owned(o->init, 0);
    Word start = fl_make2(0, managed | 2, fl_take_field(o->init, 0), fl_make1(0, 0, (Word)o));
    Word exit = 0;
    FlInvokeStatus status = fl_task_enter2(o->invoke, o->run, start, 1, &exit);
    fl_task_bind_reports(saved);
    pal_mutex_lock(&o->lock);
    leave_locked(o);
    o->status = status;
    o->exit = status == FL_OK ? exit : 0;
    o->exited = 1;
    // A supervisor's ChildScope restarts an owner that left on its own
    // after it went live. Before then the launcher reports the failure.
    int notify = o->published && !o->stopped && o->link.finished;
    pal_cond_broadcast(&o->changed);
    pal_mutex_unlock(&o->lock);
    if (notify) {
        // NativeExit: NativeExitedOk = 0, NativeSetupFailed = 1, NativeTeardownFailed = 2.
        o->link.exit = status != FL_OK ? FL_EXIT_ABNORMAL : fl_tag(exit) == 0 ? FL_EXIT_NORMAL : FL_EXIT_ERROR;
        // The coordinator's join waits for this return, so the ChildScope
        // is still alive here.
        o->link.finished(&o->link);
    }
    return PAL_THREAD_RETURN;
}

// StartError constructors in src/actor.fl.
enum { INIT_FAILED, SETUP_DID_NOT_DISPATCH, ADMISSION_FAILED, WAIT_CAPACITY_FULL, INVALID_CONFIG };

static Word refuse(Word scope, Word run, Word init, Word error) {
    fl_drop(scope);
    fl_drop(run);
    fl_drop(init);
    if (cancelled(fl_group_current_deadline())) {
        fl_drop(error);
        return fl_task_abandon();
    }
    return fl_task_call_ok(fl_task_error(error), 1);
}

Word fl_native_launch(Word scope, Word run, Word init, Word capacity, Word wake, Word (*invoke)(Word, Word)) {
    if (capacity <= 0) return refuse(scope, run, init, fl_make2(INVALID_CONFIG, 0, capacity, 0));
    // Reserve progress for the readiness wait before any side effect.
    int parked = fl_group_park_begin();
    if (!parked) return refuse(scope, run, init, fl_make(WAIT_CAPACITY_FULL, 0, 0, NULL));
    Owner *o = calloc(1, sizeof *o);
    Slot *slots = o ? calloc((size_t)capacity, sizeof *slots) : NULL;
    int locked_initialized = slots && !pal_mutex_init(&o->lock);
    if (!locked_initialized || cond_init_monotonic(&o->changed)) {
        if (locked_initialized) pal_mutex_destroy(&o->lock);
        free(slots);
        free(o);
        if (parked == 2) fl_group_park_end();
        return refuse(scope, run, init, fl_make(ADMISSION_FAILED, 0, 0, NULL));
    }
    int64_t outer = fl_group_current_deadline();
    o->slots = slots;
    o->capacity = (size_t)capacity;
    o->wake = (FlSocket)wake;
    o->invoke = invoke;
    o->run = run;
    o->init = init;
    o->id = atomic_fetch_add(&serial, 1) + 1;
    o->state = STARTING;
    o->link.close = shutdown_owner;
    o->link.join = join_owner;
    o->link.mailbox = fl_external_new(o->id, release, o);
    fl_task_attach_actor(scope, &o->link);
    if (pal_thread_start(&o->thread, trampoline, o)) {
        // Nothing entered: the launcher still owns the callback and input.
        o->join_claimed = 1;
        fl_drop(o->run);
        fl_drop(o->init);
        retire(o);
        if (parked == 2) fl_group_park_end();
        if (cancelled(outer)) return fl_task_abandon();
        return fl_task_call_ok(fl_task_error(fl_make(ADMISSION_FAILED, 0, 0, NULL)), 1);
    }
    // Poll inherited cancellation while setup runs. Stopping before the
    // first dispatch makes that entry return without publishing Live.
    int ambient = 0;
    pal_mutex_lock(&o->lock);
    while (!o->published && !o->exited) {
        if (!ambient && cancelled(outer)) {
            ambient = 1;
            if (o->state == STARTING) o->state = STOPPING;
            continue;
        }
        int64_t until = ambient ? INT64_MAX : next_wake(INT64_MAX, outer, parked);
        if (until == INT64_MAX) pal_cond_wait(&o->changed, &o->lock);
        else cond_wait_until(&o->changed, &o->lock, until);
    }
    int published = o->published;
    if (!published) o->join_claimed = 1;
    pal_mutex_unlock(&o->lock);
    if (fl_native_pause) fl_native_pause(published);
    if (parked == 2) fl_group_park_end();
    if (published) {
        // The scope now owns the join, so cancellation only skips the result.
        if (ambient || cancelled(outer)) return fl_task_abandon();
        return fl_task_call_ok(fl_make1(0, 1, fl_copy(o->link.mailbox)), 1);
    }
    pal_thread_join(o->thread);
    FlInvokeStatus status = o->status;
    Word exit = o->exit;
    o->exit = 0;
    retire(o);
    Word error;
    if (status != FL_OK) error = fl_make(ADMISSION_FAILED, 0, 0, NULL);
    else if (fl_tag(exit) == 1) error = fl_make1(INIT_FAILED, fl_field_owned(exit, 0), fl_field(exit, 0));
    else if (fl_tag(exit) == 2) {
        FlTaskSink saved = fl_task_bind_reports(o->link.sink);
        record_reports(exit);
        fl_task_bind_reports(saved);
        Word cause = fl_field_borrow(exit, 2);
        error = fl_tag(cause) == 0 ? fl_make1(INIT_FAILED, fl_field_owned(cause, 0), fl_field(cause, 0))
                                   : fl_make(SETUP_DID_NOT_DISPATCH, 0, 0, NULL);
    } else error = fl_make(SETUP_DID_NOT_DISPATCH, 0, 0, NULL);
    if (exit) fl_drop(exit);
    // A staged startup error never reaches fallback code under outer cancellation.
    if (ambient || cancelled(outer)) {
        fl_drop(error);
        return fl_task_abandon();
    }
    return fl_task_call_ok(fl_task_error(error), 1);
}

Word fl_native_enter(Word loop, Word interrupt, Word context) {
    Owner *o = from_loop(loop);
    pal_mutex_lock(&o->lock);
    // A repeated entry, or one after shutdown began, changes nothing.
    int first = !o->entered && o->state == STARTING;
    if (first) {
        o->entered = 1;
        if (interrupt) {
            o->interrupt = (void (*)(void *))interrupt;
            o->context = (void *)context;
            o->registered = 1;
        }
        o->state = LIVE;
        o->published = 1;
        pal_cond_broadcast(&o->changed);
    }
    pal_mutex_unlock(&o->lock);
    return first;
}

// NativeJob(cancel_flag, request). A request cancelled while queued
// completes as DispatchInterrupted (tag 1) without running the handler.
Word fl_native_next(Word loop) {
    Owner *o = from_loop(loop);
    pal_mutex_lock(&o->lock);
    while (o->state == LIVE) {
        if (o->done == o->used) {
            pal_cond_wait(&o->changed, &o->lock);
            continue;
        }
        Slot *s = slot(o, o->done);
        Word item = s->item;
        int skip = atomic_load(&s->cancelled);
        // The handler receives the request; a skipped slot gets its outcome.
        s->item = skip ? fl_make(1, 0, 0, NULL) : 0;
        if (skip) o->done++;
        else o->active = 1;
        FlSocket wake = o->wake;
        pal_mutex_unlock(&o->lock);
        if (!skip) {
            Word managed = fl_field_owned(item, 0) << 1;
            Word job = fl_make2(0, managed, (Word)&s->cancelled, fl_take_field(item, 0));
            return fl_make1(0, 1, job);
        }
        fl_drop(item);
        if (wake != FL_NO_SOCKET) fl_wake(wake);
        pal_mutex_lock(&o->lock);
    }
    pal_mutex_unlock(&o->lock);
    return fl_make(1, 0, 0, NULL);
}

// DispatchCompletedAndStop (tag 3) and DispatchFailedAndStop (tag 4) are
// the last reply: admission closes in the same step, so no request is
// accepted after it, and fl_native_next then ends dispatch. Requests still
// queued stay unanswered and drop at retirement. No interrupt runs.
Word fl_native_complete(Word loop, Word outcome) {
    Owner *o = from_loop(loop);
    int stop = fl_tag(outcome) >= 3;
    pal_mutex_lock(&o->lock);
    slot(o, o->done)->item = outcome;
    o->done++;
    o->active = 0;
    if (stop && o->state == LIVE) {
        o->state = STOPPING;
        cancel_pending(o);
    }
    FlSocket wake = o->wake;
    pal_mutex_unlock(&o->lock);
    // The provider outlives the scope, so the borrowed descriptor is open.
    if (wake != FL_NO_SOCKET) fl_wake(wake);
    return 0;
}

// An owner leaving dispatch on its own, after a stop outcome or without
// dispatching, closes admission but acquires no interrupt reference, so
// this wait only covers external shutdown.
Word fl_native_leave(Word loop) {
    Owner *o = from_loop(loop);
    pal_mutex_lock(&o->lock);
    leave_locked(o);
    pal_mutex_unlock(&o->lock);
    return 0;
}

// NativeSubmitError: NativeQueueFull = 0, NativeOwnerStopped = 1.
Word fl_native_submit(Word handle, Word item) {
    Owner *o = from_handle(handle);
    int error = -1;
    Word generation = 0;
    pal_mutex_lock(&o->lock);
    // RequestId generations are positive Ints; wraparound stops the owner.
    if (o->state != LIVE || o->generation == INT64_MAX) error = 1;
    else if (o->used == o->capacity) error = 0;
    else {
        Slot *s = slot(o, o->used++);
        s->item = item;
        s->generation = generation = ++o->generation;
        atomic_store(&s->cancelled, 0);
        pal_cond_broadcast(&o->changed);
    }
    Word id = o->id;
    pal_mutex_unlock(&o->lock);
    fl_drop(handle);
    if (error < 0) return fl_make1(0, 1, fl_make2(0, 0, id, generation));
    Word managed = fl_field_owned(item, 0);
    return fl_task_error(fl_make1(error, managed, fl_take_field(item, 0)));
}

// TryReceiveError: TryReceiveEmpty = 0, TryReceiveClosed = 1.
Word fl_native_take(Word handle) {
    Owner *o = from_handle(handle);
    Word outcome = 0, generation = 0;
    Slot *empty = NULL;
    int error = 0;
    pal_mutex_lock(&o->lock);
    if (o->done) {
        Slot *s = slot(o, 0);
        outcome = s->item;
        generation = s->generation;
        s->item = 0;
        o->head = (o->head + 1) % o->capacity;
        o->used--;
        o->done--;
        if (!o->done && o->retired) {
            empty = o->slots;
            o->slots = NULL;
        }
    } else if (o->state != LIVE && !o->active) error = 1;
    Word id = o->id;
    pal_mutex_unlock(&o->lock);
    free(empty);
    fl_drop(handle);
    if (outcome) return fl_make1(0, 1, fl_make2(0, 3, fl_make2(0, 0, id, generation), outcome));
    return fl_task_error(fl_make(error, 0, 0, NULL));
}

// A stale generation or another owner's RequestId is a no-op.
Word fl_native_cancel(Word handle, Word request) {
    Owner *o = from_handle(handle);
    Word owner = fl_field_borrow(request, 0), generation = fl_field_borrow(request, 1);
    pal_mutex_lock(&o->lock);
    if (o->state != CLOSED && owner == o->id)
        for (size_t i = o->done; i < o->used; i++)
            if (slot(o, i)->generation == generation) atomic_store(&slot(o, i)->cancelled, 1);
    pal_mutex_unlock(&o->lock);
    fl_drop(handle);
    fl_drop(request);
    return 0;
}

Word fl_native_cancelled(Word cancel) {
    atomic_int *flag = (atomic_int *)fl_field_borrow(cancel, 0);
    Word cancelled = atomic_load(flag) != 0;
    fl_drop(cancel);
    return cancelled;
}
