#include "rt.h"
#include "pool.h"
#include "task_failure.h"
#include "timer_service.h"
#include <stdatomic.h>

// DESIGN §17: race, race_ok and with_timeout each run their callbacks as
// children of a private group, so the caller's pool thread helps run them
// and nested work inherits cancellation. Each branch moves Unstarted ->
// Entered -> Completed or Abnormal, as in task_scope.c: the runtime owns
// the closure only while Unstarted and the value only while Completed.
enum { UNSTARTED, ENTERED, COMPLETED, ABNORMAL };

typedef struct Race Race;
typedef struct {
    Word (*invoke)(Word);
    Word work, value;
    atomic_int state;
    int order; // completion order, for choosing the first failure
    Race *race; // NULL for with_timeout's body
    FlTaskSink sink;
} Branch;

struct Race {
    FlGroup *group;
    FlTaskReports reports;
    Branch b[2];
    atomic_int seq, winner; // winner: branch index, or -1
    int ok_only;            // race_ok: only an Ok result wins
};

// The winner cancels its sibling itself. The thread waiting on the race
// may be running that sibling while it helps the join, so it can't.
static void run_branch(void *ctx) {
    Branch *b = ctx;
    atomic_store(&b->state, ENTERED);
    Word value;
    FlTaskSink saved = fl_task_bind_reports(b->sink);
    FlInvokeStatus status = fl_task_enter1(b->invoke, b->work, &value);
    fl_task_bind_reports(saved);
    Race *r = b->race;
    if (status == FL_OK) b->value = value;
    if (r) b->order = atomic_fetch_add(&r->seq, 1);
    atomic_store(&b->state, status == FL_OK ? COMPLETED : ABNORMAL);
    if (!r || status != FL_OK || (r->ok_only && fl_tag(value) != 0)) return;
    int none = -1, i = (int)(b - r->b);
    if (atomic_compare_exchange_strong(&r->winner, &none, i)) fl_group_cancel_child(r->group, &r->b[1 - i]);
}

static void release(Branch *b, Word managed) {
    int state = atomic_load(&b->state);
    if (state == UNSTARTED) fl_drop(b->work);
    else if (state == COMPLETED && managed) fl_drop(b->value);
}

// The earliest branch that left abnormally, or -1.
static int first_abnormal(Branch *b, int n) {
    int best = -1;
    for (int i = 0; i < n; i++)
        if (atomic_load(&b[i].state) == ABNORMAL && (best < 0 || b[i].order < b[best].order)) best = i;
    return best;
}

typedef enum { RACED, REFUSED, OUTER } Outcome;

// Start both branches and join. Each branch's own descendants see only its
// cancellation, so stopping the loser never touches the winner's work.
static Outcome contest(Race *r, long *failed_start) {
    r->group = fl_group_new();
    if (!r->group) return REFUSED;
    // Pre-entry refusal: an ancestor was already cancelled.
    if (fl_group_cancelled(r->group)) {
        fl_group_join(r->group);
        return OUTER;
    }
    int started = 0;
    for (int i = 0; i < 2; i++) {
        if (!fl_group_start(r->group, run_branch, &r->b[i])) break;
        started++;
    }
    *failed_start = started < 2;
    // The first branch may have won before the second was admitted, when
    // its cancel_child found nothing to cancel.
    int w = atomic_load(&r->winner);
    if (w >= 0) fl_group_cancel_child(r->group, &r->b[1 - w]);
    return fl_group_join_status(r->group) == FL_GROUP_OUTER_CANCELLED ? OUTER : RACED;
}

static void prepare(Race *r, Word first, Word second, Word (*invoke)(Word), int ok_only) {
    r->ok_only = ok_only;
    atomic_init(&r->seq, 0);
    atomic_init(&r->winner, -1);
    Word work[2] = {first, second};
    for (int i = 0; i < 2; i++) {
        r->b[i] = (Branch){.invoke = invoke, .work = work[i], .race = r};
        r->b[i].sink = (FlTaskSink){&r->reports, i};
        atomic_init(&r->b[i].state, UNSTARTED);
    }
}

static Word race_failure(Race *r, int winner, long failed_start) {
    // Cancellation of a losing branch isn't a second runtime failure.
    if (winner >= 0) return fl_task_failure_with(-1, 0, &r->reports);
    int i = first_abnormal(r->b, 2);
    Word cause = failed_start || i < 0 ? FL_TASK_LAUNCH_FAILED : FL_TASK_CHILD_RUNTIME_FAILED;
    return fl_task_failure_with(cause, i, &r->reports);
}

// src/task.fl race: Ok with the first value, or the first runtime failure
// when neither branch produced one.
Word fl_task_race_run(Word first, Word second, Word (*invoke)(Word), Word managed) {
    Race r = {0};
    prepare(&r, first, second, invoke, 0);
    Branch *b = r.b;
    long failed_start = 0;
    Outcome outcome = contest(&r, &failed_start);
    int w = outcome == RACED && !failed_start ? atomic_load(&r.winner) : -1;
    for (int i = 0; i < 2; i++)
        if (i != w || r.reports.count) release(&b[i], managed);
    if (outcome == OUTER) {
        fl_task_forward_reports(&r.reports);
        return fl_task_abandon();
    }
    if (w < 0 || r.reports.count) return fl_task_call_error(race_failure(&r, w, failed_start));
    return fl_task_call_ok(fl_make1(0, managed, b[w].value), 1);
}

// src/task.fl race_ok: the first Ok wins. An Error doesn't stop the other
// branch. When both return Error, AllBranchesFailed keeps them in branch
// order. Ok(a) in Result(a, e) has the same layout as in the returned
// Result(a, RaceOkFailure(e)), so the winner's box is returned as it is.
Word fl_task_race_ok_run(Word first, Word second, Word (*invoke)(Word), Word error_managed) {
    Race r = {0};
    prepare(&r, first, second, invoke, 1);
    Branch *b = r.b;
    long failed_start = 0;
    Outcome outcome = contest(&r, &failed_start);
    int w = outcome == RACED && !failed_start ? atomic_load(&r.winner) : -1;
    int both = outcome == RACED && !failed_start && w < 0 && atomic_load(&b[0].state) == COMPLETED &&
               atomic_load(&b[1].state) == COMPLETED;
    if (both) {
        Word errors = fl_make(0, 0, 0, NULL);
        for (int i = 1; i >= 0; i--)
            errors = fl_make(1, 2, 2 | (error_managed ? 1 : 0), (Word[]){fl_take_field(b[i].value, 0), errors});
        Word failed = fl_make2(0, 3, errors, fl_task_take_reports(&r.reports));
        return fl_task_call_error(failed);
    }
    for (int i = 0; i < 2; i++)
        if (i != w || r.reports.count) release(&b[i], 1);
    if (outcome == OUTER) {
        fl_task_forward_reports(&r.reports);
        return fl_task_abandon();
    }
    if (w >= 0 && !r.reports.count) return fl_task_call_ok(b[w].value, 1);
    Word failure = race_failure(&r, w, failed_start);
    Word runtime = fl_make(1, 1, 1, &failure);
    return fl_task_call_error(runtime);
}

typedef struct {
    FlGroup *group;
    atomic_int expired;
} Deadline;

static void expire(void *ctx) {
    Deadline *d = ctx;
    atomic_store(&d->expired, 1);
    fl_group_cancel(d->group);
}

// src/task.fl with_timeout. DESIGN §17: the earlier deadline governs. When
// an enclosing boundary's deadline comes first, or ties, this one inherits
// it and never reports TimedOut itself: the owner's expiry arrives here as
// outer cancellation and leaves abnormally. A body that returned before
// cleanup finished keeps its value.
Word fl_task_with_timeout_run(Word body, Word ms, Word (*invoke)(Word), Word managed) {
    if (ms < 0) {
        fl_drop(body);
        return fl_task_call_error(fl_task_failure(FL_TASK_INVALID_TIMEOUT, ms));
    }
    FlTaskReports reports = {0};
    Branch b = {.invoke = invoke, .work = body, .sink = {&reports, 0}};
    atomic_init(&b.state, UNSTARTED);
    Deadline d = {.group = fl_group_new()};
    atomic_init(&d.expired, 0);
    if (!d.group) {
        fl_drop(body);
        return fl_task_call_error(fl_task_failure(FL_TASK_LAUNCH_FAILED, 0));
    }
    if (fl_group_cancelled(d.group)) {
        fl_drop(body);
        fl_group_join(d.group);
        return fl_task_abandon();
    }
    int64_t own = fl_task_timer_deadline(ms), outer = fl_group_current_deadline();
    FlTimer *timer = NULL;
    int timed = 0;
    if (!outer || own < outer) {
        fl_group_set_deadline(d.group, own);
        timer = fl_task_timer_start(own, expire, &d);
        timed = 1;
    }
    int started = (!timed || timer) && fl_group_start(d.group, run_branch, &b);
    if (started) fl_group_wait(d.group, &b);
    // Retire the timer before the group goes away; expire may be running.
    fl_task_timer_cancel(timer);
    int status = fl_group_join_status(d.group);
    int state = atomic_load(&b.state);
    if (status == FL_GROUP_OUTER_CANCELLED) {
        release(&b, managed);
        fl_task_forward_reports(&reports);
        return fl_task_abandon();
    }
    // A channel wait can observe the deadline before the poller does.
    int expired = atomic_load(&d.expired) || (started && timed && status == FL_GROUP_CANCELLED);
    if (reports.count) {
        release(&b, managed);
        Word cause = state == COMPLETED || expired ? -1 : FL_TASK_CHILD_RUNTIME_FAILED;
        return fl_task_call_error(fl_task_failure_with(cause, 0, &reports));
    }
    if (state == COMPLETED) {
        Word completed = fl_make(0, 1, managed, &b.value);
        return fl_task_call_ok(fl_make1(0, 1, completed), 1);
    }
    release(&b, managed);
    // After admission only expiry can cancel this private group locally.
    if (expired) {
        Word timed_out = fl_make(1, 0, 0, NULL);
        return fl_task_call_ok(fl_make1(0, 1, timed_out), 1);
    }
    if (!started) return fl_task_call_error(fl_task_failure(FL_TASK_LAUNCH_FAILED, 0));
    return fl_task_call_error(fl_task_failure(FL_TASK_CHILD_RUNTIME_FAILED, 0));
}
