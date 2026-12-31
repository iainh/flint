// zig cc -DFLINT_NO_MAIN -Isrc -pthread tests/task_scope.c src/{runtime,pool,task_scope}.c
#define _POSIX_C_SOURCE 200809L
#include "rt.h"
#include "pool.h"
#include "task_failure.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <stdlib.h>
#include <unistd.h>

Word fl_task_scope_run(Word body, Word (*invoke)(Word, Word));
Word fl_task_start_run(Word owner, Word work, Word (*invoke)(Word), Word managed);
Word fl_task_await_run(Word handle);
Word fl_task_discard_run(Word handle);

static void refused(Word result) {
    assert(fl_tag(result) == 1);
    Word failure = fl_field(result, 0);
    fl_drop(result);
    // src/task.fl: TaskFailure(Some(TaskLaunchFailed), [])
    Word primary = fl_field_borrow(failure, 0);
    assert(fl_tag(failure) == 0 && fl_tag(primary) == 0);
    assert(fl_tag(fl_field_borrow(primary, 0)) == FL_TASK_LAUNCH_FAILED);
    assert(fl_tag(fl_field_borrow(failure, 1)) == 0);
    fl_drop(failure);
}

static Word capture(Word array) {
    return fl_make(0, 1, 1, &array);
}

static Word unpack(Word work) {
    Word array = fl_field(work, 0);
    fl_drop(work);
    return array;
}

static Word scalar(Word work) {
    fl_drop(work);
    return -37;
}

static int discarded;
static Word finish(Word work) {
    discarded++;
    return unpack(work);
}

static Word mixed(Word body, Word owner) {
    Word a = fl_task_start_run(fl_copy(owner), fl_copy(body), finish, 1);
    Word b = fl_task_start_run(fl_copy(owner), fl_copy(body), scalar, 0);
    Word c = fl_task_start_run(owner, body, unpack, 1);
    assert(fl_task_discard_run(fl_copy(a)) == 0);
    refused(fl_task_await_run(a));
    Word number = fl_task_await_run(b);
    assert(fl_tag(number) == 0 && fl_field(number, 0) == -37);
    fl_drop(number);
    Word result = fl_task_await_run(fl_copy(c));
    refused(fl_task_await_run(c));
    return result;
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
    Word running = fl_task_start_run(fl_copy(owner), fl_copy(body), cancel, 1);
    refused(fl_task_await_run(running));
    refused(fl_task_await_run(queued));
    refused(fl_task_await_run(fl_task_start_run(owner, fl_copy(body), skipped, 1)));
    return body; // DESIGN §17: cancellation displaces this owned Ok.
}

static void nested(void *ctx) {
    refused(fl_task_scope_run(capture(fl_copy(*(Word *)ctx)), cancelling));
}

int main(void) {
    alarm(15);
    assert(!setenv("FLINT_WORKERS", "1", 1));
    Word array = fl_array_new(1, 19);
    Word result = fl_task_scope_run(capture(array), mixed);
    assert(discarded == 1 && fl_tag(result) == 0);
    Word value = fl_field(result, 0);
    fl_drop(result);
    Word len;
    assert(value == array && fl_array_data(value, &len)[0] == 19 && len == 1);
    // runtime.c: a leaked capture or result would force a copy on update.
    assert(fl_array_set_or_keep(value, 0, 23) == value);
    parent = fl_group_new();
    assert(parent && fl_group_start(parent, nested, &value));
    assert(!fl_group_join(parent));
    assert(fl_array_set_or_keep(value, 0, 29) == value);
    fl_drop(value);
    return 0;
}
