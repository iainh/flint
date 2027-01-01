// cc -std=c11 -DFLINT_NO_MAIN -Isrc -pthread tests/actor.c src/{runtime,pool,task_scope,actor}.c -lm
#include "rt.h"
#include "actor.h"
#include <stdatomic.h>
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include "compat.h"

FlInvokeStatus fl_task_scope_run(Word body, Word (*apply)(Word, Word), Word managed, Word *out);

enum { PUBLISH, REQUEUE, ACTIVE, SELF_STOP, ABORT_HANDLER, REFUSE_STOP, ABORT_STOP };
static int scenario, handled, cleaned;
static atomic_int paused, disposed, filled, finished;
static pal_thread sender;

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
        assert(fl_tag(last) == (scenario == ABORT_HANDLER));
        if (scenario == PUBLISH || scenario == REQUEUE || scenario == ACTIVE) assert(atomic_load(&disposed));
        if (scenario == REFUSE_STOP) return fl_make(FL_CALL_REFUSED, 0, 0, NULL);
        fl_drop(event);
        fl_drop(run);
        atomic_store(&finished, 1);
        if (scenario == ABORT_STOP) return fl_task_abandon();
        return fl_task_call_ok(fl_make(1, 0, 0, NULL), 1);
    }
    assert(fl_field_borrow(event, 1) == handled++);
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

static Word body(Word state, Word owner) {
    Word result = fl_actor_launch(owner, fl_make(0, 0, 0, NULL), fl_make1(0, 1, state), 33, 0, dispatch);
    assert(fl_tag(result) == 0);
    Word box = fl_take_field(result, 0);
    if (scenario == PUBLISH) {
        assert(!pal_thread_start(&sender, publish, (void *)fl_copy(box)));
    } else if (scenario == REQUEUE || scenario == ACTIVE) {
        for (int i = 0; i < 32; i++) offer(fl_copy(box), fl_make1(0, 0, i));
        offer(fl_copy(box), fl_make1(0, 1, fl_external_new(99, dispose, NULL)));
        atomic_store(&filled, 1);
    } else if (scenario == SELF_STOP || scenario == ABORT_HANDLER) {
        offer(fl_copy(box), fl_make1(0, 0, 0));
        while (!atomic_load(&finished)) pal_yield();
    }
    if (scenario <= ACTIVE) while (!atomic_load(&paused)) pal_yield();
    return fl_task_call_ok(box, 1);
}

int main(void) {
    alarm(20);
    fl_actor_pause = pause_publish;
    for (scenario = PUBLISH; scenario <= ABORT_STOP; scenario++) {
        handled = cleaned = paused = disposed = filled = finished = 0;
        Word state = fl_array_new(1, 31), result;
        assert(fl_task_scope_run(fl_copy(state), body, 1, &result) == FL_OK);
        if (scenario == PUBLISH) assert(!pal_thread_join(sender));
        assert(cleaned == 1);
        assert(handled == (scenario == REQUEUE ? 32 : scenario >= ACTIVE && scenario <= ABORT_HANDLER));
        if (scenario < ABORT_HANDLER) {
            assert(fl_tag(result) == 0);
            Word late = fl_actor_offer(fl_field(result, 0), fl_make1(0, 1, fl_copy(state)));
            assert(fl_tag(late) == 1 && fl_tag(fl_field_borrow(late, 0)) == 1);
            fl_drop(late);
        } else {
            assert(fl_tag(result) == 1);
            Word failure = fl_field_borrow(result, 0);
            assert(fl_tag(fl_field_borrow(failure, 0)) == (scenario != ABORT_HANDLER));
            assert(fl_tag(fl_field_borrow(failure, 1)) == (scenario != ABORT_HANDLER));
        }
        fl_drop(result);
        assert(fl_array_set_or_keep(state, 0, 7) == state);
        fl_drop(state);
    }
    return 0;
}
