// cc -std=c11 -DFLINT_NO_MAIN -Isrc -pthread tests/native_owner.c src/{runtime,pool,task_scope,actor,channel,native_owner,reactor,timer_service}.c -lm
// Each setup callback below stands in for compiled Flint: it receives
// NativeStart(init, loop), returns a checked FlCallStatus box and drives
// the owner-thread primitives exactly as src/actor.fl's dispatch_loop does.
#define _POSIX_C_SOURCE 200809L
#include "rt.h"
#include "native_owner.h"
#include <stdatomic.h>
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <string.h>
#include "compat.h"
#ifdef __linux__
#include <sys/eventfd.h>
#endif

FlInvokeStatus fl_task_scope_run(Word body, Word (*apply)(Word, Word), Word managed, Word *out);
Word fl_task_start_run(Word owner, Word work, Word (*invoke)(Word), Word managed);

enum Setup {
    SERVE,            // dispatch until shutdown, then NativeExitedOk
    EXIT_OK,          // return NativeExitedOk without dispatch
    SETUP_FAILED,     // NativeSetupFailed("open") before dispatch
    TEARDOWN_CAUSE,   // two identical reports and Some("open") before dispatch
    TEARDOWN_ONLY,    // one report and None before dispatch
    ABORT_EARLY,      // FL_ABNORMAL before dispatch
    TWICE,            // dispatch, then a second dispatch entry
    LATE_FAILED,      // dispatch, then NativeSetupFailed
    LATE_TEARDOWN,    // dispatch, then two identical reports
    LATE_ABORT,       // dispatch, C binding reports a close, then FL_ABNORMAL
    ABORT_ACTIVE,     // handler never returns to complete or leave dispatch
    WAIT_THEN_SERVE,  // block before dispatch until the scope is cancelled
};

enum { GATE = -1, FAIL = -2, STOP = -3 };
static atomic_int entered, gate_open, interrupts, interrupt_done, leaves_drained, enter_result, setups;
static atomic_int stage;
static Word wake = -1;

// A reviewed C interrupt: opens the gate and takes time to return, so a
// premature leave would observe interrupt_done == 0.
static void interrupt(void *ctx) {
    assert(ctx == &gate_open);
    atomic_fetch_add(&interrupts, 1);
    atomic_store(&gate_open, 1);
    compat_sleep_us(20000);
    atomic_fetch_add(&interrupt_done, 1);
}

static Word string(const char *s) { return fl_literal(s, strlen(s)); }

static Word report(void) {
    Word fields[] = {0, string("sqlite.connection"), string("close"), string("sqlite"), 5};
    return fl_make(0, 5, 14, fields);
}

static Word handle(Word job) {
    Word req = fl_field_borrow(job, 1);
    Word flag = fl_field_borrow(job, 0);
    if (req == FAIL) return fl_make1(2, 0, 7);
    if (req == STOP) return fl_make1(3, 0, 11); // DispatchCompletedAndStop(11)
    if (req == GATE) {
        atomic_store(&entered, 1);
        // Neither per-request cancellation nor shutdown's request flags
        // open this gate. Only the interrupt does.
        while (!atomic_load(&gate_open)) pal_yield();
        int cancelled = fl_native_cancelled(fl_make1(0, 0, flag));
        atomic_store(&entered, 0);
        return cancelled ? fl_make(1, 0, 0, NULL) : fl_make1(0, 0, 100);
    }
    return fl_make1(0, 0, req * 2);
}

static void serve(Word loop, int with_interrupt) {
    int first = fl_native_enter(fl_copy(loop), with_interrupt ? (Word)interrupt : 0, (Word)&gate_open);
    atomic_store(&enter_result, first);
    if (first) for (;;) {
        Word next = fl_native_next(fl_copy(loop));
        if (fl_tag(next) == 1) {
            fl_drop(next);
            break;
        }
        Word job = fl_take_field(next, 0);
        Word outcome = handle(job);
        fl_drop(job);
        fl_native_complete(fl_copy(loop), outcome);
    }
    fl_native_leave(fl_copy(loop));
    if (atomic_load(&interrupt_done) == atomic_load(&interrupts)) atomic_store(&leaves_drained, 1);
}

static Word setup(Word run, Word start) {
    enum Setup kind = (enum Setup)fl_field_borrow(run, 0);
    assert(fl_field_borrow(start, 0) == 42);
    Word loop = fl_field(start, 1);
    fl_drop(start);
    fl_drop(run);
    atomic_fetch_add(&setups, 1);
    Word exit = 0; // NativeExitedOk unless a case sets another exit
    switch (kind) {
    case SERVE: serve(loop, 1); break;
    case EXIT_OK: break;
    case SETUP_FAILED: exit = fl_make1(1, 1, string("open")); break;
    case TEARDOWN_CAUSE:
    case LATE_TEARDOWN: {
        if (kind == LATE_TEARDOWN) serve(loop, 0);
        Word more = fl_make2(1, 3, report(), fl_make(0, 0, 0, NULL));
        Word cause = kind == TEARDOWN_CAUSE ? fl_make1(0, 1, string("open")) : fl_make(1, 0, 0, NULL);
        exit = fl_make3(2, 7, report(), more, cause);
        break;
    }
    case TEARDOWN_ONLY:
        exit = fl_make3(2, 7, report(), fl_make(0, 0, 0, NULL), fl_make(1, 0, 0, NULL));
        break;
    case ABORT_EARLY:
        fl_drop(loop);
        return fl_task_abandon();
    case ABORT_ACTIVE:
        assert(fl_native_enter(fl_copy(loop), (Word)interrupt, (Word)&gate_open));
        fl_drop(fl_native_next(loop));
        return fl_task_abandon();
    case TWICE:
        serve(loop, 0);
        // The loop is already retired: a repeated entry must not publish.
        assert(!fl_native_enter(fl_copy(loop), 0, 0));
        break;
    case LATE_FAILED: serve(loop, 0); exit = fl_make1(1, 1, string("late")); break;
    case LATE_ABORT: {
        serve(loop, 0);
        FlTaskOccurrence close = {0};
        fl_task_report_teardown(&close, "sqlite.connection", "close", "sqlite", 10);
        fl_drop(loop);
        return fl_task_abandon();
    }
    case WAIT_THEN_SERVE:
        atomic_store(&stage, 1);
        // The launcher sees cancellation and moves Starting -> Stopping.
        while (atomic_load(&stage) != 2) pal_yield();
        compat_sleep_us(30000);
        serve(loop, 0);
        break;
    }
    fl_drop(loop);
    return fl_task_call_ok(exit ? exit : fl_make(0, 0, 0, NULL), 1);
}

static Word launch(Word owner, enum Setup kind, Word capacity) {
    return fl_native_launch(owner, fl_make1(0, 0, kind), fl_make1(0, 0, 42), capacity, wake, setup);
}

// Unwrap Ok(Ok(value)) or Ok(Error(value)) from a checked launcher call.
static Word result_of(Word status, Word *tag) {
    assert(fl_tag(status) == FL_CALL_OK);
    Word result = fl_take_field(status, 0);
    *tag = fl_tag(result);
    return fl_take_field(result, 0);
}

static Word submit(Word owner, Word req, int expected) {
    Word r = fl_native_submit(fl_copy(owner), fl_make1(0, 0, req));
    assert((Word)fl_tag(r) == (Word)(expected < 0 ? 0 : 1));
    Word value = fl_take_field(r, 0);
    if (expected >= 0) {
        assert(fl_tag(value) == (Word)expected && fl_field_borrow(value, 0) == req);
        fl_drop(value);
        return 0;
    }
    return value; // RequestId(owner_id, generation)
}

// Completion(RequestId, outcome), or -1 for Empty and -2 for Closed.
static Word take(Word owner, Word *id) {
    Word r = fl_native_take(fl_copy(owner));
    Word failed = fl_tag(r);
    Word value = fl_take_field(r, 0);
    if (failed) {
        Word closed = fl_tag(value);
        fl_drop(value);
        return closed ? -2 : -1;
    }
    *id = fl_field(value, 0);
    Word outcome = fl_field(value, 1);
    fl_drop(value);
    return outcome;
}

static Word take_wait(Word owner, Word *id) {
    for (;;) {
        Word outcome = take(owner, id);
        if (outcome != (Word)-1) return outcome;
        pal_yield();
    }
}

static Word escaped;

static Word basic(Word unused, Word scope) {
    (void)unused;
    Word tag;
    Word bad = result_of(launch(fl_copy(scope), SERVE, 0), &tag);
    assert(tag == 1 && fl_tag(bad) == 4 && fl_field_borrow(bad, 0) == 0);
    fl_drop(bad);
    Word owner = result_of(launch(scope, SERVE, 2), &tag);
    assert(tag == 0);
    Word a = submit(owner, 3, -1), b = submit(owner, GATE, -1);
    while (!atomic_load(&entered)) pal_yield();
    // Readiness is published inside fl_native_enter, before serve can
    // store its return value. Handler entry orders that store before us.
    assert(atomic_load(&enter_result) == 1);
    // The unread completion and the active request hold both credits.
    submit(owner, 9, 0);
    Word id, outcome = take_wait(owner, &id);
    assert(fl_tag(outcome) == 0 && fl_field_borrow(outcome, 0) == 6);
    assert(fl_field_borrow(id, 0) == fl_field_borrow(a, 0) && fl_field_borrow(id, 1) == fl_field_borrow(a, 1));
    fl_drop(outcome);
    fl_drop(id);
    // Stale and foreign ids never cancel the active request.
    fl_native_cancel(fl_copy(owner), fl_copy(a));
    fl_native_cancel(fl_copy(owner), fl_make2(0, 0, fl_field_borrow(b, 0) + 1000, fl_field_borrow(b, 1)));
    Word c = submit(owner, 5, -1);
    fl_native_cancel(fl_copy(owner), fl_copy(c));
    assert(fl_field_borrow(c, 1) == fl_field_borrow(b, 1) + 1);
    // Per-request cancellation sets the flag but never calls the interrupt.
    fl_native_cancel(fl_copy(owner), fl_copy(b));
    compat_sleep_us(5000);
    assert(atomic_load(&entered) && !atomic_load(&interrupts));
    atomic_store(&gate_open, 1);
    outcome = take_wait(owner, &id);
    assert(fl_tag(outcome) == 1 && fl_field_borrow(id, 1) == fl_field_borrow(b, 1));
    fl_drop(outcome);
    fl_drop(id);
    // Cancelled while queued: DispatchInterrupted without the handler.
    outcome = take_wait(owner, &id);
    assert(fl_tag(outcome) == 1 && fl_field_borrow(id, 1) == fl_field_borrow(c, 1));
    fl_drop(outcome);
    fl_drop(id);
    Word f = submit(owner, FAIL, -1);
    outcome = take_wait(owner, &id);
    assert(fl_tag(outcome) == 2 && fl_field_borrow(outcome, 0) == 7);
    fl_drop(outcome);
    fl_drop(id);
    // Leave an active request and one unread completion for shutdown.
    atomic_store(&gate_open, 0);
    fl_drop(submit(owner, 4, -1));
    Word g = submit(owner, GATE, -1);
    while (!atomic_load(&entered)) pal_yield();
    fl_drop(a);
    fl_drop(b);
    fl_drop(c);
    fl_drop(f);
    fl_drop(g);
    escaped = fl_copy(owner);
    return fl_task_call_ok(owner, 1);
}

// The handler ends its own owner: the stop reply closes admission at once,
// the request queued behind it is never answered, and no interrupt runs.
static Word stopping(Word unused, Word scope) {
    (void)unused;
    Word tag;
    Word owner = result_of(launch(scope, SERVE, 3), &tag);
    assert(tag == 0);
    Word a = submit(owner, GATE, -1);
    while (!atomic_load(&entered)) pal_yield();
    Word b = submit(owner, STOP, -1), c = submit(owner, 5, -1);
    atomic_store(&gate_open, 1);
    Word id, outcome = take_wait(owner, &id);
    assert(fl_tag(outcome) == 0 && fl_field_borrow(outcome, 0) == 100);
    fl_drop(outcome);
    fl_drop(id);
    outcome = take_wait(owner, &id);
    assert(fl_tag(outcome) == 3 && fl_field_borrow(outcome, 0) == 11);
    assert(fl_field_borrow(id, 1) == fl_field_borrow(b, 1));
    fl_drop(outcome);
    fl_drop(id);
    // Submission is refused as soon as the stop reply is visible.
    submit(owner, 6, 1);
    assert(take(owner, &id) == (Word)-2);
    while (!atomic_load(&leaves_drained)) pal_yield();
    assert(!atomic_load(&interrupts));
    fl_drop(a);
    fl_drop(b);
    fl_drop(c);
    fl_drop(owner);
    return fl_task_call_ok(0, 0);
}

// Nobody takes the stop reply: it survives the join and goes with the
// last handle.
static Word abandoned(Word unused, Word scope) {
    (void)unused;
    Word tag;
    Word owner = result_of(launch(scope, SERVE, 1), &tag);
    assert(tag == 0);
    fl_drop(submit(owner, STOP, -1));
    while (!atomic_load(&leaves_drained)) pal_yield();
    escaped = owner;
    return fl_task_call_ok(0, 0);
}

static Word pre_ready(Word kind, Word scope) {
    Word tag;
    Word error = result_of(launch(scope, (enum Setup)kind, 1), &tag);
    assert(tag == 1);
    Word kept = fl_tag(error);
    if (kept == 0) {
        assert(fl_length(fl_field_borrow(error, 0)) == 4);
        assert(!memcmp(fl_bytes(fl_field_borrow(error, 0)), "open", 4));
    }
    fl_drop(error);
    return fl_task_call_ok(kept, 0);
}

static Word late(Word kind, Word scope) {
    Word tag;
    Word owner = result_of(launch(scope, (enum Setup)kind, 1), &tag);
    assert(tag == 0);
    Word id = submit(owner, 1, -1), done;
    Word outcome = take_wait(owner, &done);
    if (kind == ABORT_ACTIVE) {
        assert(outcome == (Word)-2);
        submit(owner, 2, 1);
        fl_drop(id);
        return fl_task_call_ok(owner, 1);
    }
    fl_drop(outcome);
    fl_drop(done);
    fl_drop(id);
    return fl_task_call_ok(owner, 1);
}

static Word reports(Word result, Word *cause) {
    assert(fl_tag(result) == 1);
    Word failure = fl_field_borrow(result, 0);
    *cause = fl_field_borrow(failure, 0);
    Word n = 0;
    for (Word list = fl_field_borrow(failure, 1); fl_tag(list) == 1; list = fl_field_borrow(list, 1)) {
        Word r = fl_field_borrow(list, 0);
        assert(fl_field_borrow(r, 0) == 0 && !strcmp(fl_bytes(fl_field_borrow(r, 1)), "sqlite.connection"));
        assert(!strcmp(fl_bytes(fl_field_borrow(r, 2)), "close") && !strcmp(fl_bytes(fl_field_borrow(r, 3)), "sqlite"));
        n++;
    }
    return n;
}

// ---- Ambient cancellation: a sibling fails while the launcher waits.
// Launchers run only in a scope body, so the child opens its own scope.
static atomic_int launched;
static int cancel_after_publish;
static Word inner_body(Word unused, Word scope) {
    fl_drop(unused);
    Word status = launch(scope, cancel_after_publish ? SERVE : WAIT_THEN_SERVE, 1);
    // No fallback or continuation runs after an ambient cancellation.
    assert(fl_tag(status) == FL_CALL_ABNORMAL);
    atomic_store(&launched, 1);
    return status;
}

static Word launcher_child(Word work) {
    fl_drop(work);
    Word result;
    // The inner scope reaps a published owner exactly once, then leaves.
    assert(fl_task_scope_run(fl_make(0, 0, 0, NULL), inner_body, 0, &result) == FL_ABNORMAL);
    return fl_task_abandon();
}

static Word failing_child(Word unused) {
    fl_drop(unused);
    if (cancel_after_publish) {
        while (!atomic_load(&stage)) pal_yield();
    } else {
        while (atomic_load(&stage) != 1) pal_yield();
    }
    return fl_task_abandon();
}

static void pause_launcher(int published) {
    if (!cancel_after_publish) return;
    assert(published);
    atomic_store(&stage, 1);
    while (!fl_group_current_cancelled()) pal_yield();
}

static Word cancelling(Word unused, Word scope) {
    (void)unused;
    Word h1 = fl_task_start_run(fl_copy(scope), fl_make(0, 0, 0, NULL), launcher_child, 0);
    Word h2 = fl_task_start_run(fl_copy(scope), fl_make(0, 0, 0, NULL), failing_child, 0);
    if (!cancel_after_publish) {
        while (atomic_load(&stage) != 1) pal_yield();
        compat_sleep_us(50000); // the launcher polls every 10 ms
        atomic_store(&stage, 2);
    }
    fl_drop(h1);
    fl_drop(h2);
    fl_drop(scope);
    return fl_task_call_ok(0, 0);
}

// ---- Escaped aliases race shutdown and then observe Closed.
static atomic_int racing_done;
static PAL_THREAD_FN(race) {
    Word owner = (Word)arg;
    for (Word i = 0;; i++) {
        Word r = fl_native_submit(fl_copy(owner), fl_make1(0, 0, i % 7));
        Word failed = fl_tag(r);
        Word value = fl_take_field(r, 0);
        int stopped = failed && fl_tag(value) == 1;
        if (!failed) fl_native_cancel(fl_copy(owner), fl_copy(value));
        fl_drop(value);
        Word id = 0, outcome = take(owner, &id);
        if (outcome == (Word)-2 && stopped) break;
        if (outcome != (Word)-1 && outcome != (Word)-2) {
            fl_drop(outcome);
            fl_drop(id);
        }
    }
    fl_drop(owner);
    atomic_fetch_add(&racing_done, 1);
    return PAL_THREAD_RETURN;
}

static pal_thread racers[4];
static Word racing(Word unused, Word scope) {
    (void)unused;
    Word tag;
    Word owner = result_of(launch(scope, SERVE, 3), &tag);
    assert(tag == 0);
    for (int i = 0; i < 4; i++) assert(!pal_thread_start(&racers[i], race, (void *)fl_copy(owner)));
    compat_sleep_us(20000);
    fl_drop(owner);
    return fl_task_call_ok(0, 0);
}

static void reset(void) {
    entered = gate_open = interrupts = interrupt_done = leaves_drained = enter_result = setups = stage = 0;
}

static Word run_scope(Word (*body)(Word, Word), Word arg, Word managed) {
    Word result;
    assert(fl_task_scope_run(arg, body, managed, &result) == FL_OK);
    return result;
}

int main(void) {
    alarm(30);
#ifdef __linux__
    int fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    assert(fd >= 0);
    wake = fd;
#endif
    // A full lifecycle with an unread completion, a queued request and an
    // active handler parked until shutdown's interrupt opens its gate.
    reset();
    Word result = run_scope(basic, 0, 1);
    assert(fl_tag(result) == 0 && atomic_load(&interrupts) == 1 && atomic_load(&leaves_drained));
    Word late_submit = fl_native_submit(fl_copy(escaped), fl_make1(0, 0, 8));
    assert(fl_tag(late_submit) == 1 && fl_tag(fl_field_borrow(late_submit, 0)) == 1);
    fl_drop(late_submit);
    // Retirement drops the queued request but keeps both completions.
    Word id, outcome = take(escaped, &id);
    assert(fl_tag(outcome) == 0 && fl_field_borrow(outcome, 0) == 8);
    fl_drop(outcome);
    fl_drop(id);
    outcome = take(escaped, &id);
    assert(fl_tag(outcome) == 1);
    fl_drop(outcome);
    fl_drop(id);
    assert(take(escaped, &id) == (Word)-2);
    fl_native_cancel(fl_copy(escaped), fl_make2(0, 0, 1, 1));
    fl_drop(escaped);
    fl_drop(result);
#ifdef __linux__
    uint64_t signals;
    assert(read(fd, &signals, sizeof signals) == sizeof signals && signals >= 6);
#endif

    reset();
    result = run_scope(stopping, 0, 0);
    assert(fl_tag(result) == 0 && !atomic_load(&interrupts));
    fl_drop(result);

    reset();
    result = run_scope(abandoned, 0, 0);
    assert(fl_tag(result) == 0);
    fl_drop(result);
    outcome = take(escaped, &id);
    assert(fl_tag(outcome) == 3 && fl_field_borrow(outcome, 0) == 11);
    fl_drop(outcome);
    fl_drop(id);
    assert(take(escaped, &id) == (Word)-2);
    fl_drop(escaped);
    reset();
    result = run_scope(abandoned, 0, 0);
    fl_drop(result);
    fl_drop(escaped);

    // Before readiness: each exit maps to one StartError, is joined once by
    // the launcher, and its teardown reports still reach the scope.
    struct { enum Setup kind; Word error, reports; } cases[] = {
        {EXIT_OK, 1, 0}, {SETUP_FAILED, 0, 0}, {TEARDOWN_CAUSE, 0, 2}, {TEARDOWN_ONLY, 1, 1}, {ABORT_EARLY, 2, 0},
    };
    for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
        reset();
        result = run_scope(pre_ready, cases[i].kind, 0);
        assert(atomic_load(&setups) == 1);
        if (!cases[i].reports) {
            assert(fl_tag(result) == 0 && fl_field_borrow(result, 0) == cases[i].error);
        } else {
            Word cause;
            // Identical public fields stay distinct occurrences.
            assert(reports(result, &cause) == cases[i].reports && fl_tag(cause) == 1);
        }
        fl_drop(result);
    }

    // A repeated dispatch is a no-op and the owner still exits cleanly.
    reset();
    result = run_scope(late, TWICE, 1);
    assert(fl_tag(result) == 0);
    fl_drop(result);

    // After readiness the scope records late failures and reports.
    reset();
    result = run_scope(late, LATE_FAILED, 1);
    Word cause;
    assert(reports(result, &cause) == 0 && fl_tag(cause) == 0);
    assert(fl_tag(fl_field_borrow(cause, 0)) == 5 && fl_field_borrow(fl_field_borrow(cause, 0), 0) == 0);
    fl_drop(result);
    reset();
    result = run_scope(late, LATE_TEARDOWN, 1);
    assert(reports(result, &cause) == 2 && fl_tag(cause) == 1);
    fl_drop(result);
    reset();
    result = run_scope(late, LATE_ABORT, 1);
    assert(reports(result, &cause) == 1 && fl_tag(cause) == 0);
    assert(fl_tag(fl_field_borrow(cause, 0)) == 5);
    fl_drop(result);

    // An independent exit must close admission before scope shutdown.
    // No caller should wait for a completion or interrupt a dead owner.
    reset();
    result = run_scope(late, ABORT_ACTIVE, 1);
    assert(reports(result, &cause) == 0 && fl_tag(cause) == 0);
    assert(!atomic_load(&interrupts));
    fl_drop(result);

    // Cancellation before the first dispatch entry, then after publication.
    fl_native_pause = pause_launcher;
    for (cancel_after_publish = 0; cancel_after_publish < 2; cancel_after_publish++) {
        reset();
        launched = 0;
        result = run_scope(cancelling, 0, 0);
        assert(fl_tag(result) == 1 && atomic_load(&launched) && atomic_load(&setups) == 1);
        assert(atomic_load(&enter_result) == cancel_after_publish);
        fl_drop(result);
    }
    fl_native_pause = NULL;

    reset();
    result = run_scope(racing, 0, 0);
    for (int i = 0; i < 4; i++) assert(!pal_thread_join(racers[i]));
    assert(fl_tag(result) == 0 && atomic_load(&racing_done) == 4);
    fl_drop(result);
#ifdef __linux__
    close(fd);
#endif
    return 0;
}
