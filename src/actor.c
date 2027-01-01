#define _GNU_SOURCE
#include "rt.h"
#include "actor.h"
#include "channel.h"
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
    Word *items;     // Some(message) or Request(payload, reply endpoint)
    size_t capacity, head, count;
    _Bool ticket, closed, preparing;
    _Bool retired; // a supervisor moved its name to another generation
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

        Word reply = fl_tag(item) ? fl_field(item, 1) : 0;
        Word mask = fl_field_owned(a->state, 0) | (fl_field_owned(item, 0) << 1);
        Word event = fl_make2(reply ? 2 : 0, mask, fl_take_field(a->state, 0), fl_take_field(item, 0));
        Word result;
        int ok = fl_task_enter2(a->invoke, fl_copy(a->run), event, 1, &result) == FL_OK;
        int stop = !ok;
        Word answer = 0, owned = 0;
        int answered = 0;
        if (ok) {
            Word next = fl_take_field(result, 0);
            Word tag = fl_tag(next);
            stop = tag != 0 && tag != 3;
            answered = tag == 3 || tag == 4;
            if (answered) {
                owned = fl_field_owned(next, 1);
                answer = fl_field(next, 1);
            }
            // An unsupervised scope has no typed exit slot. Preserve the
            // final state for cleanup and report the failed child at join.
            if (fl_tag(next) == 2) a->link.failed = 1;
            // Stop, End and Last are normal exits; StopError and Failed are errors.
            if (stop) a->link.exit = tag == 2 ? FL_EXIT_ERROR : FL_EXIT_NORMAL;
            Word managed = fl_field_owned(next, 0);
            a->state = fl_make1(0, managed, fl_take_field(next, 0));
        } else {
            a->state = fl_make(1, 0, 0, NULL);
            if (!fl_group_current_cancelled()) a->link.failed = 1, a->link.exit = FL_EXIT_ABNORMAL;
        }
        // Close before exposing a final answer. Dropping an unanswered
        // endpoint abandons the request, including on checked failure.
        if (stop) {
            pal_mutex_lock(&a->lock);
            if (!a->closed) close_locked(a);
            pal_mutex_unlock(&a->lock);
        }
        if (answered) fl_drop(owned ? fl_chan_respond_value_m(reply, answer) : fl_chan_respond_value_s(reply, answer));
        else if (reply) fl_drop(reply);
        pal_mutex_lock(&a->lock);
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
        if (a->link.finished) a->link.finished(&a->link);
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

// A supervisor name. Negative external ids mark it, so a Mailbox can
// hold either kind. Only the supervisor that bound it changes the target.
enum { NAME_STARTING, NAME_LIVE, NAME_RESTARTING, NAME_CLOSED };
typedef struct {
    pal_mutex lock;
    Word target; // a direct mailbox, or 0
    const void *owner;
    uint64_t generation;
    unsigned char state;
    _Bool server;
} Name;

static int named(Word box) { return fl_field_borrow(box, 0) < 0; }

FlActorLink *fl_actor_link(Word box) { return named(box) ? NULL : fl_external_data(box); }

static void release_name(void *ctx) {
    Name *n = ctx;
    if (n->target) fl_drop(n->target);
    pal_mutex_destroy(&n->lock);
    free(n);
}

Word fl_actor_name(void) {
    Name *n = calloc(1, sizeof *n);
    if (!n || pal_mutex_init(&n->lock)) fl_trap("runtime", 0, 0, "out of memory creating a name");
    return fl_external_new(-(atomic_fetch_add(&serial, 1) + 1), release_name, n);
}

// DESIGN §24: generation g + 1 becomes visible only after it initialized.
// Rebinding by the same owner replaces its own retired generation.
int fl_actor_name_bind(Word name, Word target, int server, const void *owner) {
    if (named(target)) return FL_NAME_INDIRECT;
    Name *n = fl_external_data(name);
    Word old = 0;
    int result = FL_NAME_BOUND;
    pal_mutex_lock(&n->lock);
    if (n->state == NAME_CLOSED) result = FL_NAME_STOPPED;
    else if (n->state != NAME_STARTING && n->owner != owner) result = FL_NAME_DUPLICATE;
    else if (n->generation == UINT64_MAX) result = FL_NAME_EXHAUSTED;
    else {
        old = n->target;
        n->target = fl_copy(target);
        n->owner = owner;
        n->server = server;
        n->generation++;
        n->state = NAME_LIVE;
    }
    pal_mutex_unlock(&n->lock);
    if (old) fl_drop(old);
    return result;
}

// The flag and the name's state change together under the mailbox lock,
// so every commit either precedes retirement or sees it.
void fl_actor_name_retire(Word name, int final) {
    Name *n = fl_external_data(name);
    Word old = 0;
    pal_mutex_lock(&n->lock);
    if (n->state != NAME_CLOSED) {
        Actor *a = n->target ? fl_external_data(n->target) : NULL;
        if (a) pal_mutex_lock(&a->lock), a->retired = 1;
        n->state = final ? NAME_CLOSED : n->state == NAME_STARTING ? NAME_STARTING : NAME_RESTARTING;
        if (a) pal_mutex_unlock(&a->lock);
        if (final) old = n->target, n->target = 0;
    }
    pal_mutex_unlock(&n->lock);
    if (old) fl_drop(old);
}

enum Mode { OFFER, SEND, TIMED, CALL, TRY_CALL };
enum { SEND_STOPPED, SEND_FULL, SEND_CAPACITY, SEND_SELF, SEND_RESTARTING };
enum { TIMED_FULL, TIMED_STOPPED, TIMED_TIMEOUT, TIMED_INVALID, TIMED_SELF, TIMED_CAPACITY, TIMED_RESTARTING };
enum { TRY_RESTARTING = 2 };

enum { CALL_TIMEOUT, CALL_INVALID, CALL_STOPPED, CALL_FULL, CALL_SELF, CALL_CAPACITY, CALL_RESTARTING };

static int restarting(enum Mode mode) {
    return mode == SEND ? SEND_RESTARTING : mode == OFFER ? TRY_RESTARTING : TIMED_RESTARTING;
}

static Word enqueue(Word box, Word item, enum Mode mode, Word ms, int64_t deadline, Word wait) {
    int64_t outer = mode == OFFER ? 0 : fl_group_current_deadline();
    int error = 0, parked = 0, schedule = 0, wake = 0, closed = 0;
    Sender sender = {0};
    // Resolve a name to its current generation. Self-deadlock and admission
    // checks then apply to that actor exactly as to a direct mailbox.
    Word name = 0;
    if (named(box)) {
        name = box;
        Name *n = fl_external_data(name);
        pal_mutex_lock(&n->lock);
        int state = n->state;
        // A request through a receiver's name has no handler to answer it.
        box = state == NAME_LIVE && (!fl_tag(item) || n->server) ? fl_copy(n->target) : 0;
        pal_mutex_unlock(&n->lock);
        if (!box) {
            error = state == NAME_RESTARTING ? restarting(mode) : mode == SEND ? SEND_STOPPED : TIMED_STOPPED;
            goto resolved;
        }
    }
    Actor *a = fl_external_data(box);
    pal_mutex_lock(&a->lock);
    for (;;) {
        if (mode != OFFER && cancelled(outer)) break;
        if ((mode == TIMED || wait) && ms < 0) error = TIMED_INVALID;
        else if (a->closed || a->retired) error = mode == SEND ? SEND_STOPPED : TIMED_STOPPED, closed = 1;
        else if (wait && fl_group_inside(a->link.group)) error = TIMED_SELF;
        else if ((mode == TIMED || wait) && ms > 0 && fl_loop_now() >= deadline) error = TIMED_TIMEOUT;
        else if (a->count < a->capacity && (!a->first || a->first == &sender)) {
            // A worker must be able to wait for the reply before a
            // committed request can have side effects. Keep one permit
            // across both waits, even if mailbox admission was immediate.
            if (wait && ms && !parked && !(parked = fl_group_park_begin())) {
                error = TIMED_CAPACITY;
                break;
            }
            a->items[(a->head + a->count++) % a->capacity] = item;
            error = -1; // Only a committed send transfers ownership.
            schedule = !a->ticket;
            a->ticket = 1;
        } else if (mode == OFFER || mode == TRY_CALL || (mode != SEND && !ms)) error = TIMED_FULL;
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
    if (a->first == &sender || sender.prev) {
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
    fl_drop(box);
resolved:
    if (name) {
        // A retired or exited generation is restarting unless the
        // supervisor has closed its name for good.
        if (closed) {
            Name *n = fl_external_data(name);
            pal_mutex_lock(&n->lock);
            if (n->state != NAME_CLOSED) error = restarting(mode);
            pal_mutex_unlock(&n->lock);
        }
        fl_drop(name);
    }
    if (wait && error < 0) {
        Word status = fl_chan_await_until(wait, deadline, parked);
        if (fl_tag(status) != FL_CALL_OK) return status;
        Word result = fl_field_borrow(status, 0);
        if (!fl_tag(result)) return status;
        // A private claim can only time out or lose its producer.
        int timed_out = fl_tag(fl_field_borrow(result, 0)) == 0;
        fl_drop(status);
        return fl_task_call_error(fl_make(timed_out ? CALL_TIMEOUT : CALL_STOPPED, 0, 0, NULL));
    }
    if (parked == 2) fl_group_park_end();
    if (wait) fl_drop(wait);
    if (mode != OFFER && cancelled(outer)) {
        if (error >= 0) fl_drop(item);
        return fl_task_abandon();
    }
    if (wait) {
        static const int tags[] = {CALL_FULL, CALL_STOPPED, CALL_TIMEOUT, CALL_INVALID, CALL_SELF, CALL_CAPACITY, CALL_RESTARTING};
        fl_drop(item);
        return fl_task_call_error(error == TIMED_INVALID ? fl_make1(CALL_INVALID, 0, ms) : fl_make(tags[error], 0, 0, NULL));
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

Word fl_actor_offer(Word box, Word item) { return enqueue(box, item, OFFER, 0, 0, 0); }
Word fl_actor_send(Word box, Word item) { return enqueue(box, item, SEND, 0, INT64_MAX, 0); }
Word fl_actor_send_within(Word box, Word ms, Word item) { return enqueue(box, item, TIMED, ms, fl_task_timer_deadline(ms), 0); }

static Word request(Word item, Word reply) {
    Word mask = fl_field_owned(item, 0) | 2;
    return fl_make2(1, mask, fl_take_field(item, 0), reply);
}

Word fl_actor_request(Word box, Word ms, Word immediate, Word item) {
    int64_t deadline = fl_task_timer_deadline(ms);
    Word pair = fl_chan_call_pair(deadline);
    Word reply = fl_field(pair, 0);
    Word wait = fl_take_field(pair, 1);
    return enqueue(box, request(item, reply), immediate ? TRY_CALL : CALL, ms, deadline, wait);
}

Word fl_actor_post(Word box, Word reply, Word item) {
    return enqueue(box, request(item, reply), OFFER, 0, 0, 0);
}

Word fl_actor_take(Word wait) {
    Word value, managed;
    int status = fl_chan_try_take(wait, &value, &managed);
    fl_drop(wait);
    return status == FL_TAKE_OK ? fl_make1(0, managed, value) : fl_task_error(fl_make(status - 1, 0, 0, NULL));
}
