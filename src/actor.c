#define _GNU_SOURCE
#include "rt.h"
#include "actor.h"
#include "task_wait.h"
#include <stdatomic.h>
#include <stdlib.h>

// Stack links never leave the mailbox lock. Notifications target the
// mailbox itself, kept alive by each sender and by the scope.
typedef struct Sender Sender;
struct Sender { Sender *next, *prev; };

// One reserved pool job owns the state and dispatcher. Only the ring and
// scheduling flags are shared with senders. The ticket covers the gap
// between unlocking and publishing, including at the end of a full turn.
typedef struct {
    FlActorLink link;
    pal_mutex lock;
    pal_cond space;
    Sender *first, *last;
    Word waiting, limit;
    Word (*invoke)(Word, Word);
    Word run, state; // dispatcher and Option(state)
    Word *items;     // each entry is Some(message), including scalar messages
    size_t capacity, head, count;
    _Bool ticket, closed, preparing;
} Actor;

void (*fl_actor_pause)(int requeue);
static _Atomic Word serial;

static void release(void *ctx) {
    Actor *a = ctx;
    pal_cond_destroy(&a->space);
    pal_mutex_destroy(&a->lock);
    free(a);
}

// Enter and return locked. The first closer exclusively owns all unread
// items. If an active turn finishes during disposal it yields the ticket
// to the closer, who publishes one last turn for cleanup.
static void close_locked(Actor *a) {
    a->closed = a->preparing = 1;
    Word *items = a->items;
    size_t head = a->head, count = a->count;
    a->items = NULL;
    a->count = 0;
    pal_mutex_unlock(&a->lock);
    pal_cond_broadcast(&a->space);
    fl_group_cancel(a->link.group);
    for (size_t i = 0; i < count; i++) fl_drop(items[(head + i) % a->capacity]);
    free(items);
    pal_mutex_lock(&a->lock);
    a->preparing = 0;
}

static void shutdown_actor(FlActorLink *link) {
    Actor *a = (Actor *)link;
    pal_mutex_lock(&a->lock);
    if (a->closed) {
        pal_mutex_unlock(&a->lock);
        return;
    }
    close_locked(a);
    int schedule = !a->ticket;
    a->ticket = 1;
    pal_mutex_unlock(&a->lock);
    if (schedule) fl_group_publish(link->group);
}

static void turn(void *ctx) {
    Actor *a = ctx;
    FlTaskSink saved = fl_task_bind_reports(a->link.sink);
    pal_mutex_lock(&a->lock);
    for (int i = 0; i < 32 && !a->closed && a->count; i++) {
        Word item = a->items[a->head];
        a->head = (a->head + 1) % a->capacity;
        a->count--;
        int wake = a->first != NULL;
        pal_mutex_unlock(&a->lock);
        if (wake) pal_cond_broadcast(&a->space);

        Word mask = fl_field_owned(a->state, 0) | (fl_field_owned(item, 0) << 1);
        Word event = fl_make2(0, mask, fl_take_field(a->state, 0), fl_take_field(item, 0));
        Word result;
        int ok = fl_task_enter2(a->invoke, fl_copy(a->run), event, 1, &result) == FL_OK;
        int stop = !ok;
        if (ok) {
            Word next = fl_take_field(result, 0);
            stop = fl_tag(next) != 0;
            // An unsupervised scope has no typed exit slot. Preserve the
            // final state for cleanup and report the failed child at join.
            if (fl_tag(next) == 2) a->link.failed = 1;
            Word managed = fl_field_owned(next, 0);
            a->state = fl_make1(0, managed, fl_take_field(next, 0));
        } else {
            a->state = fl_make(1, 0, 0, NULL);
            if (!fl_group_current_cancelled()) a->link.failed = 1;
        }
        pal_mutex_lock(&a->lock);
        if (stop && !a->closed) close_locked(a);
    }
    int again = a->count != 0;
    int finish = a->closed && !a->preparing;
    a->ticket = again;
    pal_mutex_unlock(&a->lock);
    if (finish) {
        // Only the runner can reach this point. Retiring defers cancellation
        // while the checked, non-suspending Finish handler consumes state.
        fl_group_retire();
        Word result;
        if (fl_task_enter2(a->invoke, a->run, fl_make1(1, 1, a->state), 1, &result) == FL_OK) {
            fl_drop(result);
        } else {
            FlTaskOccurrence failure = {0};
            fl_task_report_teardown(&failure, "actor", "on_stop", "flint", FL_ABNORMAL);
        }
    } else if (again) {
        if (fl_actor_pause) fl_actor_pause(1);
        fl_group_publish(a->link.group);
    }
    fl_task_bind_reports(saved);
}

Word fl_actor_launch(Word owner, Word run, Word initial, Word capacity, Word max_waiters,
                     Word (*invoke)(Word, Word)) {
    int invalid = capacity <= 0 || max_waiters < 0;
    Actor *a = invalid ? NULL : calloc(1, sizeof *a);
    if (a && !pal_mutex_init(&a->lock)) {
        a->capacity = (size_t)capacity;
        a->limit = max_waiters;
        a->items = calloc(a->capacity, sizeof(Word));
        int initialized = a->items && !cond_init_monotonic(&a->space);
        if (initialized) a->link.group = fl_group_new();
        if (a->link.group && fl_group_reserve(a->link.group, turn, a)) {
            a->run = run;
            a->state = initial;
            a->invoke = invoke;
            a->link.close = shutdown_actor;
            a->link.mailbox = fl_external_new(atomic_fetch_add(&serial, 1) + 1, release, a);
            fl_task_attach_actor(owner, &a->link);
            return fl_make1(0, 1, fl_copy(a->link.mailbox));
        }
        if (a->link.group) fl_group_join(a->link.group);
        if (initialized) pal_cond_destroy(&a->space);
        free(a->items);
        pal_mutex_destroy(&a->lock);
    }
    free(a);
    fl_drop(owner);
    fl_drop(run);
    fl_drop(initial);
    return fl_task_error(invalid ? fl_make2(4, 0, capacity, max_waiters) : fl_make(2, 0, 0, NULL));
}

enum Mode { OFFER, SEND, TIMED };
enum { SEND_STOPPED, SEND_FULL, SEND_CAPACITY, SEND_SELF };
enum { TIMED_FULL, TIMED_STOPPED, TIMED_TIMEOUT, TIMED_INVALID, TIMED_SELF, TIMED_CAPACITY };

static Word enqueue(Word box, Word item, enum Mode mode, Word ms) {
    Actor *a = fl_external_data(box);
    int64_t outer = mode == OFFER ? 0 : fl_group_current_deadline();
    int64_t deadline = mode == TIMED ? fl_task_timer_deadline(ms) : INT64_MAX;
    int error = 0, parked = 0, schedule = 0, wake = 0;
    Sender sender = {0};
    pal_mutex_lock(&a->lock);
    for (;;) {
        if (mode != OFFER && cancelled(outer)) break;
        if (mode == TIMED && ms < 0) error = TIMED_INVALID;
        else if (a->closed) error = mode == SEND ? SEND_STOPPED : TIMED_STOPPED;
        else if (mode == TIMED && ms > 0 && fl_loop_now() >= deadline) error = TIMED_TIMEOUT;
        else if (a->count < a->capacity && (!a->first || a->first == &sender)) {
            a->items[(a->head + a->count++) % a->capacity] = item;
            error = -1; // Only a committed send transfers ownership.
            schedule = !a->ticket;
            a->ticket = 1;
        } else if (mode == OFFER || (mode == TIMED && !ms)) error = TIMED_FULL;
        else if (fl_group_inside(a->link.group)) error = mode == SEND ? SEND_SELF : TIMED_SELF;
        else if (!parked && a->waiting == a->limit) error = mode == SEND ? SEND_FULL : TIMED_FULL;
        else {
            if (!parked) {
                parked = fl_group_park_begin();
                if (!parked) {
                    error = mode == SEND ? SEND_CAPACITY : TIMED_CAPACITY;
                    break;
                }
                sender.prev = a->last;
                if (a->last) a->last->next = &sender;
                else a->first = &sender;
                a->last = &sender;
                a->waiting++;
            }
            int64_t until = next_wake(deadline, outer, parked);
            if (until == INT64_MAX) pal_cond_wait(&a->space, &a->lock);
            else cond_wait_until(&a->space, &a->lock, until);
            continue;
        }
        break;
    }
    if (parked) {
        if (sender.prev) sender.prev->next = sender.next;
        else a->first = sender.next;
        if (sender.next) sender.next->prev = sender.prev;
        else a->last = sender.prev;
        a->waiting--;
        wake = !sender.prev && a->first && a->count < a->capacity;
    }
    pal_mutex_unlock(&a->lock);
    if (wake) pal_cond_broadcast(&a->space);
    if (schedule) {
        if (fl_actor_pause) fl_actor_pause(0);
        fl_group_publish(a->link.group);
    }
    if (parked == 2) fl_group_park_end();
    fl_drop(box);
    if (mode != OFFER && cancelled(outer)) {
        if (error >= 0) fl_drop(item);
        return fl_task_abandon();
    }
    Word result;
    if (error < 0) result = fl_make1(0, 0, 0);
    else {
        Word managed = fl_field_owned(item, 0);
        Word value = fl_take_field(item, 0);
        result = fl_task_error(mode == TIMED && error == TIMED_INVALID
            ? fl_make2(error, managed, value, ms) : fl_make1(error, managed, value));
    }
    return mode == OFFER ? result : fl_task_call_ok(result, 1);
}

Word fl_actor_offer(Word box, Word item) { return enqueue(box, item, OFFER, 0); }
Word fl_actor_send(Word box, Word item) { return enqueue(box, item, SEND, 0); }
Word fl_actor_send_within(Word box, Word ms, Word item) { return enqueue(box, item, TIMED, ms); }
