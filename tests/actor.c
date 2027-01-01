// cc -std=c11 -DFLINT_NO_MAIN -Isrc -pthread tests/actor.c src/{runtime,pool,task_scope,actor,channel,reactor,timer_service}.c -lm
#define _POSIX_C_SOURCE 200809L
#include "rt.h"
#include "actor.h"
#include "channel.h"
#include <stdatomic.h>
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include "compat.h"

FlInvokeStatus fl_task_scope_run(Word body, Word (*apply)(Word, Word), Word managed, Word *out);

enum { PUBLISH, REQUEUE, ACTIVE, SELF_STOP, ABORT_HANDLER, REFUSE_HANDLER, REFUSE_STOP, ABORT_STOP };
static int scenario, handled, cleaned;
static atomic_int paused, disposed, filled, finished;
static pal_thread sender, waiting[2];
static atomic_int full, stopped;
static Word pending[31];

// The last unread message releases a paused publisher. Shutdown must drop
// the queue before joining, but may not run cleanup before publication.
static void dispose(void *unused) {
    (void)unused;
    atomic_store(&disposed, 1);
}

static void pause_publish(int requeue) {
    if (scenario != (requeue ? REQUEUE : PUBLISH)) return;
    atomic_store(&paused, 1);
    while (!atomic_load(&disposed)) pal_yield();
}

static Word dispatch(Word run, Word event) {
    if (fl_tag(event) == 1) {
        assert(!fl_group_current_cancelled());
        assert(!cleaned++);
        Word last = fl_field_borrow(event, 0);
        assert(fl_tag(last) == (scenario == ABORT_HANDLER || scenario == REFUSE_HANDLER));
        if (scenario == PUBLISH || scenario == REQUEUE || scenario == ACTIVE) assert(atomic_load(&disposed));
        if (scenario == REFUSE_STOP) return fl_make(FL_CALL_REFUSED, 0, 0, NULL);
        fl_drop(event);
        fl_drop(run);
        atomic_store(&finished, 1);
        if (scenario == ABORT_STOP) return fl_task_abandon();
        return fl_task_call_ok(fl_make(1, 0, 0, NULL), 1);
    }
    assert(fl_field_borrow(event, 1) == handled++);
    // A checked stack refusal leaves both arguments with the entry shim.
    if (scenario == REFUSE_HANDLER) return fl_make(FL_CALL_REFUSED, 0, 0, NULL);
    fl_drop(run);
    if (scenario == ABORT_HANDLER) {
        fl_drop(event);
        return fl_task_abandon();
    }
    if (scenario == ACTIVE || scenario == REQUEUE) {
        while (!atomic_load(&filled)) pal_yield();
        if (scenario == ACTIVE) {
            atomic_store(&paused, 1);
            while (!fl_group_current_cancelled()) pal_yield();
            // Shutdown cannot wait for the active callback before waking
            // every unread caller. No worker permit is available to help.
            for (int i = 0; i < 31; i++) {
                Word value, managed;
                int status;
                do {
                    status = fl_chan_try_take(pending[i], &value, &managed);
                    if (status == FL_TAKE_PENDING) pal_yield();
                } while (status == FL_TAKE_PENDING);
                assert(status == FL_TAKE_ABANDONED);
                fl_drop(pending[i]);
            }
        }
    }
    Word next = fl_make1(scenario == SELF_STOP, 1, fl_take_field(event, 0));
    return fl_task_call_ok(fl_make1(0, 1, next), 1);
}

static void offer(Word box, Word item) {
    Word sent = fl_actor_offer(box, item);
    assert(fl_tag(sent) == 0);
    fl_drop(sent);
}

static PAL_THREAD_FN(publish) {
    offer((Word)arg, fl_make1(0, 1, fl_external_new(99, dispose, NULL)));
    return PAL_THREAD_RETURN;
}

static Word rejected(Word status) {
    assert(fl_tag(status) == FL_CALL_OK);
    Word result = fl_take_field(status, 0);
    assert(fl_tag(result) == 1);
    Word failure = fl_take_field(result, 0);
    assert(fl_field_borrow(failure, 0) == 71);
    Word tag = fl_tag(failure);
    fl_drop(failure);
    return tag;
}

static void no_replacement(void *ctx) {
    Word box = (Word)ctx;
    if (scenario == ACTIVE) {
        // Refuse before committing, even when the queue has space.
        Word status = fl_actor_request(fl_copy(box), 60000, 1, fl_make1(0, 0, 99));
        assert(fl_tag(status) == FL_CALL_OK);
        Word result = fl_take_field(status, 0);
        assert(fl_tag(result) == 1 && fl_tag(fl_field_borrow(result, 0)) == 5);
        fl_drop(result);
        return;
    }
    assert(rejected(fl_actor_send(fl_copy(box), fl_make1(0, 0, 71))) == 2);
    assert(rejected(fl_actor_send_within(fl_copy(box), 60000, fl_make1(0, 0, 71))) == 5);
}

static PAL_THREAD_FN(wait_for_space) {
    Word tag = rejected(fl_actor_send_within((Word)arg, INT64_MAX, fl_make1(0, 0, 71)));
    assert(tag == 0 || tag == 1);
    if (tag == 0) atomic_fetch_add(&full, 1);
    else atomic_fetch_add(&stopped, 1);
    return PAL_THREAD_RETURN;
}

static Word body(Word state, Word owner) {
    Word result = fl_actor_launch(owner, fl_make(0, 0, 0, NULL), fl_make1(0, 1, state),
                                  scenario == PUBLISH ? 1 : 33, 1, dispatch);
    assert(fl_tag(result) == 0);
    Word box = fl_take_field(result, 0);
    if (scenario == PUBLISH) {
        assert(!pal_thread_start(&sender, publish, (void *)fl_copy(box)));
        while (!atomic_load(&paused)) pal_yield();
        // A refused worker must leave the sole mailbox waiter slot free.
        FlGroup *g = fl_group_new();
        assert(g && fl_group_start(g, no_replacement, (void *)box));
        assert(fl_group_join(g));
        for (int i = 0; i < 2; i++) assert(!pal_thread_start(&waiting[i], wait_for_space, (void *)fl_copy(box)));
        // One refusal proves the other sender is parked before scope exit.
        while (!atomic_load(&full)) pal_yield();
    } else if (scenario == REQUEUE || scenario == ACTIVE) {
        if (scenario == ACTIVE) {
            FlGroup *g = fl_group_new();
            assert(g && fl_group_start(g, no_replacement, (void *)box));
            assert(fl_group_join(g));
            offer(fl_copy(box), fl_make1(0, 0, 0));
            for (int i = 0; i < 31; i++) {
                Word pair = fl_chan_oneshot();
                Word reply = fl_field(pair, 0);
                pending[i] = fl_take_field(pair, 1);
                Word sent = fl_actor_post(fl_copy(box), reply, fl_make1(0, 0, i + 1));
                assert(fl_tag(sent) == 0);
                fl_drop(sent);
            }
        } else {
            for (int i = 0; i < 32; i++) offer(fl_copy(box), fl_make1(0, 0, i));
        }
        offer(fl_copy(box), fl_make1(0, 1, fl_external_new(99, dispose, NULL)));
        atomic_store(&filled, 1);
    } else if (scenario == SELF_STOP || scenario == ABORT_HANDLER || scenario == REFUSE_HANDLER) {
        offer(fl_copy(box), fl_make1(0, 0, 0));
        while (!atomic_load(&finished)) pal_yield();
        if (scenario != SELF_STOP) assert(fl_actor_link(box)->exit == FL_EXIT_ABNORMAL);
    }
    if (scenario <= ACTIVE) while (!atomic_load(&paused)) pal_yield();
    return fl_task_call_ok(box, 1);
}

// Supervisor names: each send resolves one generation. Retirement refuses
// commits to the old actor before it closes, and only the binding owner
// can move the name to a new generation.
static atomic_int delivered[2];

static Word counting(Word run, Word event) {
    fl_drop(run);
    if (fl_tag(event) == 1) {
        fl_drop(event);
        return fl_task_call_ok(fl_make(1, 0, 0, NULL), 1);
    }
    atomic_fetch_add(&delivered[fl_field_borrow(event, 0)], 1);
    Word next = fl_make1(0, 0, fl_field_borrow(event, 0));
    fl_drop(event);
    return fl_task_call_ok(fl_make1(0, 1, next), 1);
}

static Word tag_of(Word result) {
    Word tag = fl_tag(result) ? fl_tag(fl_field_borrow(result, 0)) : -1;
    fl_drop(result);
    return tag;
}

static Word names(Word unused, Word owner) {
    (void)unused;
    Word boxes[2];
    for (int i = 0; i < 2; i++) {
        Word started = fl_actor_launch(fl_copy(owner), fl_make(0, 0, 0, NULL), fl_make1(0, 0, i), 4, 0, counting);
        assert(fl_tag(started) == 0);
        boxes[i] = fl_take_field(started, 0);
    }
    fl_drop(owner);
    static const char first[1], second[1];
    Word name = fl_actor_name(), other = fl_actor_name();
    enum { FULL, STOPPED, RESTARTING };
    assert(tag_of(fl_actor_offer(fl_copy(name), fl_make1(0, 0, 7))) == STOPPED);
    assert(fl_actor_name_bind(name, boxes[0], 0, first) == FL_NAME_BOUND);
    assert(fl_actor_name_bind(name, boxes[1], 0, second) == FL_NAME_DUPLICATE);
    assert(fl_actor_name_bind(name, other, 0, first) == FL_NAME_INDIRECT);
    assert(fl_actor_link(name) == NULL && fl_actor_link(boxes[0]) != NULL);
    assert(tag_of(fl_actor_offer(fl_copy(name), fl_make1(0, 0, 7))) == -1);
    while (!atomic_load(&delivered[0])) pal_yield();
    // A receiver's name refuses requests: nothing could answer them.
    Word pair = fl_chan_oneshot();
    Word reply = fl_field(pair, 0);
    fl_drop(pair);
    assert(tag_of(fl_actor_post(fl_copy(name), reply, fl_make1(0, 0, 7))) == STOPPED);
    fl_actor_name_retire(name, 0);
    assert(tag_of(fl_actor_offer(fl_copy(name), fl_make1(0, 0, 7))) == RESTARTING);
    // The old generation is still open, but it admits nothing new.
    assert(tag_of(fl_actor_offer(fl_copy(boxes[0]), fl_make1(0, 0, 7))) == STOPPED);
    assert(fl_actor_name_bind(name, boxes[1], 0, second) == FL_NAME_DUPLICATE);
    assert(fl_actor_name_bind(name, boxes[1], 0, first) == FL_NAME_BOUND);
    assert(tag_of(fl_actor_offer(fl_copy(name), fl_make1(0, 0, 7))) == -1);
    while (!atomic_load(&delivered[1])) pal_yield();
    fl_actor_name_retire(name, 1);
    assert(tag_of(fl_actor_offer(fl_copy(name), fl_make1(0, 0, 7))) == STOPPED);
    assert(fl_actor_name_bind(name, boxes[1], 0, first) == FL_NAME_STOPPED);
    fl_drop(name);
    fl_drop(other);
    fl_drop(boxes[0]);
    fl_drop(boxes[1]);
    return fl_task_call_ok(0, 0);
}

int main(void) {
    alarm(20);
    assert(!setenv("FLINT_MAX_WAIT_THREADS", "0", 1));
    fl_actor_pause = pause_publish;
    for (scenario = PUBLISH; scenario <= ABORT_STOP; scenario++) {
        handled = cleaned = paused = disposed = filled = finished = 0;
        Word state = fl_array_new(1, 31), result;
        assert(fl_task_scope_run(fl_copy(state), body, 1, &result) == FL_OK);
        if (scenario == PUBLISH) {
            assert(!pal_thread_join(sender));
            for (int i = 0; i < 2; i++) assert(!pal_thread_join(waiting[i]));
            assert(full == 1 && stopped == 1);
        }
        assert(cleaned == 1);
        assert(handled == (scenario == REQUEUE ? 32 : scenario >= ACTIVE && scenario <= REFUSE_HANDLER));
        if (scenario < ABORT_HANDLER) {
            assert(fl_tag(result) == 0);
            Word late = fl_actor_offer(fl_field(result, 0), fl_make1(0, 1, fl_copy(state)));
            assert(fl_tag(late) == 1 && fl_tag(fl_field_borrow(late, 0)) == 1);
            fl_drop(late);
        } else {
            assert(fl_tag(result) == 1);
            Word failure = fl_field_borrow(result, 0);
            assert(fl_tag(fl_field_borrow(failure, 0)) == (scenario >= REFUSE_STOP));
            assert(fl_tag(fl_field_borrow(failure, 1)) == (scenario >= REFUSE_STOP));
        }
        fl_drop(result);
        assert(fl_array_set_or_keep(state, 0, 7) == state);
        fl_drop(state);
    }
    Word done;
    assert(fl_task_scope_run(0, names, 0, &done) == FL_OK && fl_tag(done) == 0);
    fl_drop(done);
    assert(delivered[0] == 1 && delivered[1] == 1);
    return 0;
}
