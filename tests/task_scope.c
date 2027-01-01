// zig cc -DFLINT_NO_MAIN -Isrc -pthread tests/task_scope.c src/{runtime,pool,task_scope,task_race,reactor,timer_service}.c
#define _POSIX_C_SOURCE 200809L
#include "rt.h"
#include "pool.h"
#include "task_failure.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <stdlib.h>
#include "compat.h"

FlInvokeStatus fl_task_scope_run(Word body, Word (*apply)(Word, Word), Word result_managed, Word *out_result);
Word fl_task_start_run(Word owner, Word work, Word (*invoke)(Word), Word managed);
FlInvokeStatus fl_task_await_run(Word handle, Word *out_value);
Word fl_task_await_status(Word handle);
Word fl_task_discard_run(Word handle);
Word fl_task_yield(void);
Word fl_task_fail_fast(Word result, Word error_managed);
Word fl_task_race_run(Word first, Word second, Word (*invoke)(Word), Word managed);
Word fl_task_race_ok_run(Word first, Word second, Word (*invoke)(Word), Word error_managed);

static const Word untouched = 0x5eed;

// Error(TaskFailure(Some(cause), [])) with an optional Int detail.
static void failed(FlInvokeStatus status, Word result, Word cause, Word detail) {
    assert(status == FL_OK && fl_tag(result) == 1);
    Word failure = fl_field(result, 0);
    fl_drop(result);
    Word primary = fl_field_borrow(failure, 0);
    assert(fl_tag(failure) == 0 && fl_tag(primary) == 0);
    Word reason = fl_field_borrow(primary, 0);
    assert(fl_tag(reason) == cause);
    if (cause == FL_TASK_CHILD_RUNTIME_FAILED) assert(fl_field_borrow(reason, 0) == detail);
    assert(fl_tag(fl_field_borrow(failure, 1)) == 0);
    fl_drop(failure);
}

// A capture holding one array. runtime.c reuses an exclusive array in
// place, so fl_array_set_or_keep proves that every other reference is gone.
static Word capture(Word array) { return fl_make(0, 1, 1, &array); }

static void exclusive(Word array) { assert(fl_array_set_or_keep(array, 0, 23) == array); }

static Word unpack(Word work) {
    return fl_task_call_ok(fl_take_field(work, 0), 1);
}

static Word scalar(Word work) {
    fl_drop(work);
    return fl_task_call_ok(-37, 0);
}

static int discarded;
static Word finish(Word work) {
    discarded++;
    return unpack(work);
}

// A child that leaves abnormally releases its own inputs first.
static Word abnormal(Word work) {
    fl_drop(work);
    return fl_task_abandon();
}

static Word mixed(Word body, Word owner) {
    Word a = fl_task_start_run(fl_copy(owner), fl_copy(body), finish, 1);
    Word b = fl_task_start_run(fl_copy(owner), fl_copy(body), scalar, 0);
    Word c = fl_task_start_run(owner, body, unpack, 1);
    assert(fl_task_discard_run(a) == 0);
    Word number = untouched;
    assert(fl_task_await_run(b, &number) == FL_OK && number == -37);
    Word status = fl_task_await_status(c);
    assert(fl_tag(status) == 0);
    Word result = fl_field(status, 0);
    fl_drop(status);
    return fl_task_call_ok(result, 1);
}

// src/task_await.zig: the body stops at the failed await, releases what it
// still holds and leaves through abandon. Its unawaited sibling's result
// and the skipped closure stay with the scope.
static Word stops(Word body, Word owner) {
    Word done = fl_task_start_run(fl_copy(owner), fl_copy(body), unpack, 1);
    Word broken = fl_task_start_run(owner, fl_copy(body), abnormal, 0);
    Word value = untouched;
    assert(fl_task_await_run(broken, &value) == FL_ABNORMAL && value == untouched);
    // The handle box is an ordinary value; the scope still joins its child.
    fl_drop(done);
    fl_drop(body);
    return fl_task_abandon();
}

// The body returns normally, but a discarded child fails afterwards. The
// scope must drop the displaced managed result exactly once.
static Word late(Word body, Word owner) {
    Word broken = fl_task_start_run(owner, fl_copy(body), abnormal, 0);
    fl_task_discard_run(broken);
    return unpack(body);
}

// A callback can refuse before taking ownership even without cancellation.
static Word refuse(Word work) {
    (void)work;
    return fl_make(FL_CALL_REFUSED, 0, 0, NULL);
}

static Word refuse_pair(Word body, Word item) {
    (void)item;
    return refuse(body);
}

static Word abnormal_pair(Word body, Word item) {
    fl_drop(item);
    return abnormal(body);
}

static void checked_returns(Word value) {
    Word out = untouched;
    assert(fl_task_enter1(refuse, capture(fl_copy(value)), &out) == FL_ABNORMAL && out == untouched);
    exclusive(value);
    assert(fl_task_enter2(refuse_pair, capture(fl_copy(value)), fl_copy(value), 1, &out) == FL_ABNORMAL && out == untouched);
    exclusive(value);
    assert(fl_task_enter1(abnormal, capture(fl_copy(value)), &out) == FL_ABNORMAL && out == untouched);
    exclusive(value);
    assert(fl_task_enter2(abnormal_pair, capture(fl_copy(value)), fl_copy(value), 1, &out) == FL_ABNORMAL && out == untouched);
    exclusive(value);
    Word call = fl_task_yield();
    assert(fl_tag(call) == FL_CALL_OK && !fl_field_owned(call, 0));
    assert(fl_take_field(call, 0) == 0);
}

static FlGroup *parent;

static Word cancel(Word work) {
    fl_group_cancel(parent);
    return unpack(work);
}

static Word skipped(Word work) {
    (void)work;
    abort();
}

// DESIGN §18 and tests/pool.c: hold the sole permit in the parent. The
// targeted wait runs cancel before its older sibling can claim the work.
static Word cancelling(Word body, Word owner) {
    Word queued = fl_task_start_run(fl_copy(owner), fl_copy(body), skipped, 1);
    Word running = fl_task_start_run(owner, fl_copy(body), cancel, 1);
    Word value = untouched;
    assert(fl_task_await_run(running, &value) == FL_ABNORMAL && value == untouched);
    fl_drop(queued);
    fl_drop(body);
    return fl_task_abandon();
}

// Outer cancellation wins over the local failure: leave out untouched.
static void nested(void *ctx) {
    Word out = untouched;
    assert(fl_task_scope_run(capture(fl_copy(*(Word *)ctx)), cancelling, 1, &out) == FL_ABNORMAL);
    assert(out == untouched);
}

// try_all: the binding already returned the step failure to the application.
// Its repeated status isn't a second error, but a sibling's close is.
static Word erroring(Word work) {
    Word array = fl_take_field(work, 0);
    FlTaskOccurrence step = {.reported = 1};
    fl_task_report_teardown(&step, "statement", "finalize", "sqlite", 1);
    return fl_task_call_ok(fl_task_fail_fast(fl_make1(1, 1, array), 1), 1);
}

static Word closing(Word work) {
    fl_group_yield();
    assert(fl_group_current_cancelled());
    FlTaskOccurrence close = {0};
    fl_task_report_teardown(&close, "file", "close", "io", 1);
    return abnormal(work);
}

static Word fails_fast(Word body, Word owner) {
    Word failing = fl_task_start_run(fl_copy(owner), fl_copy(body), erroring, 1);
    Word sibling = fl_task_start_run(owner, fl_copy(body), closing, 1);
    Word value = untouched;
    assert(fl_task_await_run(sibling, &value) == FL_ABNORMAL && value == untouched);
    fl_drop(failing);
    fl_drop(body);
    return fl_task_abandon();
}

static void first_error(void *ctx) {
    Word array = *(Word *)ctx, out = untouched;
    assert(fl_task_scope_run(capture(fl_copy(array)), fails_fast, 1, &out) == FL_OK);
    assert(fl_tag(out) == 0);
    Word error = fl_field(out, 0);
    fl_drop(out);
    assert(fl_tag(error) == 1);
    Word child = fl_field_borrow(error, 0);
    assert(fl_tag(child) == 0 && fl_field_borrow(child, 0) == array);
    Word reports = fl_field_borrow(child, 1);
    assert(fl_tag(reports) == 1 && fl_tag(fl_field_borrow(reports, 1)) == 0);
    assert(fl_field_borrow(fl_field_borrow(reports, 0), 0) == 1);
    fl_drop(error);
}

// With one permit, the first branch to enter runs the winner on its own
// stack. On resumption the loser's cleanup must still reach the join.
static int entered, ok_only;
static Word branch(Word work) {
    if (entered++) {
        Word value = fl_take_field(work, 0);
        return fl_task_call_ok(ok_only ? fl_make1(0, 1, value) : value, 1);
    }
    fl_group_yield();
    assert(fl_group_current_cancelled());
    FlTaskOccurrence a = {0}, b = {0};
    fl_task_report_teardown(&a, "file", "close", "io", 7);
    fl_task_report_teardown(&a, "file", "finish", "io", 7);
    fl_task_report_teardown(&b, "file", "close", "io", 7);
    return abnormal(work);
}

static void losing_cleanup(void *ctx) {
    Word array = *(Word *)ctx;
    for (ok_only = 0; ok_only <= 1; ok_only++) {
        entered = 0;
        Word a = capture(fl_copy(array)), b = capture(fl_copy(array));
        Word call = ok_only ? fl_task_race_ok_run(a, b, branch, 1) : fl_task_race_run(a, b, branch, 1);
        assert(fl_tag(call) == FL_CALL_OK && entered == 2);
        Word result = fl_take_field(call, 0);
        assert(fl_tag(result) == 1);
        Word failure = fl_field_borrow(result, 0);
        if (ok_only) {
            assert(fl_tag(failure) == 1);
            failure = fl_field_borrow(failure, 0);
        }
        assert(fl_tag(fl_field_borrow(failure, 0)) == 1);
        Word reports = fl_field_borrow(failure, 1);
        for (int i = 0; i < 2; i++) {
            assert(fl_tag(reports) == 1 && fl_field_borrow(fl_field_borrow(reports, 0), 4) == 7);
            reports = fl_field_borrow(reports, 1);
        }
        assert(fl_tag(reports) == 0);
        fl_drop(result);
        exclusive(array);
    }
}

// Pre-entry refusal: the ancestor is already cancelled, so the scope
// releases its body once without running it and leaves out untouched.
static Word never(Word body, Word owner) {
    (void)body, (void)owner;
    abort();
}

static void refused_entry(void *ctx) {
    fl_group_cancel(parent);
    Word out = untouched;
    assert(fl_task_scope_run(capture(fl_copy(*(Word *)ctx)), never, 1, &out) == FL_ABNORMAL);
    assert(out == untouched);
    // Cancellation can land after a worker claims a job but before it
    // calls the closure. Neither the body nor a map item has entered yet.
    Word array = *(Word *)ctx;
    assert(fl_task_enter1(unpack, capture(fl_copy(array)), &out) == FL_ABNORMAL);
    assert(out == untouched);
    exclusive(array);
    assert(fl_task_enter2(never, capture(fl_copy(array)), fl_copy(array), 1, &out) == FL_ABNORMAL);
    assert(out == untouched);
    exclusive(array);
    assert(fl_task_enter2(never, capture(fl_copy(array)), -37, 0, &out) == FL_ABNORMAL);
    assert(out == untouched);
    exclusive(array);
}

int main(void) {
    alarm(15);
    assert(!setenv("FLINT_WORKERS", "1", 1));
    Word array = fl_array_new(1, 19);
    Word result = untouched;
    assert(fl_task_scope_run(capture(array), mixed, 1, &result) == FL_OK);
    assert(discarded == 1 && fl_tag(result) == 0);
    Word value = fl_field(result, 0);
    fl_drop(result);
    Word len;
    assert(value == array && fl_array_data(value, &len)[0] == 19 && len == 1);
    exclusive(value);

    // TaskSupervisorEscalated owns a String. Use an array as a managed
    // witness so we can check exclusivity after the failure is dropped.
    Word escalation = fl_task_failure(FL_TASK_SUPERVISOR_ESCALATED, fl_copy(value));
    fl_drop(escalation);
    exclusive(value);

    FlInvokeStatus status = fl_task_scope_run(capture(fl_copy(value)), stops, 1, &result);
    failed(status, result, FL_TASK_CHILD_RUNTIME_FAILED, 1);
    exclusive(value);

    status = fl_task_scope_run(capture(fl_copy(value)), late, 1, &result);
    failed(status, result, FL_TASK_CHILD_RUNTIME_FAILED, 0);
    exclusive(value);

    checked_returns(value);
    status = fl_task_scope_run(capture(fl_copy(value)), abnormal_pair, 1, &result);
    failed(status, result, FL_TASK_LAUNCH_FAILED, 0);
    exclusive(value);

    FlGroup *owner = fl_group_new();
    assert(owner && fl_group_start(owner, first_error, &value));
    assert(fl_group_join_status(owner) == FL_GROUP_OK);
    exclusive(value);
    owner = fl_group_new();
    assert(owner && fl_group_start(owner, losing_cleanup, &value));
    assert(fl_group_join_status(owner) == FL_GROUP_OK);
    exclusive(value);

    parent = fl_group_new();
    assert(parent && fl_group_start(parent, nested, &value));
    assert(fl_group_join_status(parent) == FL_GROUP_CANCELLED);
    exclusive(value);
    parent = fl_group_new();
    assert(parent && fl_group_start(parent, refused_entry, &value));
    assert(fl_group_join_status(parent) == FL_GROUP_CANCELLED);
    exclusive(value);
    fl_drop(value);
    return 0;
}
