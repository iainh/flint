// cc -DFLINT_NO_MAIN -Isrc -pthread tests/task_map.c src/{runtime,pool,task_scope,task_map}.c -lm
#include "rt.h"
#include "pool.h"
#include "task_failure.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include "compat.h"

Word fl_task_map_run(Word items, Word callback, Word limit, Word (*invoke)(Word, Word),
                     Word fallible, Word input_managed, Word output_managed, Word error_managed);

static pal_mutex lock = PAL_MUTEX_INIT;
static pal_cond changed = PAL_COND_INIT;
static int gated, first, third, active, peak, calls;

static Word returned(Word call) {
    assert(fl_tag(call) == FL_CALL_OK && fl_field_owned(call, 0));
    return fl_take_field(call, 0);
}

static Word tax_value(Word callback, Word item) {
    pal_mutex_lock(&lock);
    calls++;
    if (++active > peak) peak = active;
    // ROADMAP 0.7: hold 200 in cleanup until the other runner has
    // returned 100's result and entered the next call. No timing races.
    if (gated && item == 100)
        while (!first) pal_cond_wait(&changed, &lock);
    Word tax = item * fl_field(callback, 0) / 100;
    if (gated && item == 200) {
        first = 1;
        pal_cond_broadcast(&changed);
        while (!third) pal_cond_wait(&changed, &lock);
    }
    if (gated && item == -199) {
        third = 1;
        pal_cond_broadcast(&changed);
    }
    fl_drop(callback);
    active--;
    pal_mutex_unlock(&lock);
    return tax;
}

static Word tax_map(Word callback, Word item) {
    return fl_task_call_ok(tax_value(callback, item), 0);
}

static Word try_tax(Word callback, Word item) {
    Word tax = tax_value(callback, item);
    if (item == -1) return fl_task_call_ok(fl_make1(1, 0, -73), 1);
    return fl_task_call_ok(fl_make1(0, 0, tax), 1);
}

static Word map(Word items, Word callback, Word limit, int fallible) {
    return returned(fl_task_map_run(items, fl_copy(callback), limit, fallible ? try_tax : tax_map,
                                    fallible, 0, 0, 0));
}

static Word list(const Word *values, int n) {
    Word items = fl_make(0, 0, 0, NULL);
    while (n) items = fl_make(1, 2, 2, (Word[]){values[--n], items});
    return items;
}

// src/task.fl: TaskFailure(Some(cause), []) with an optional Int detail.
static void check_failure(Word failure, Word cause, Word detail) {
    assert(fl_tag(failure) == 0 && fl_tag(fl_field_borrow(failure, 1)) == 0);
    Word primary = fl_field_borrow(failure, 0);
    assert(fl_tag(primary) == 0);
    Word reason = fl_field_borrow(primary, 0);
    assert(fl_tag(reason) == cause);
    if (cause != FL_TASK_LAUNCH_FAILED) assert(fl_field_borrow(reason, 0) == detail);
    fl_drop(failure);
}

// Unwrap Error(..) and, for the try_ variants, TryRuntimeFailed(..).
static void check_runtime(Word result, int fallible, Word cause, Word detail) {
    assert(fl_tag(result) == 1);
    Word error = fl_field(result, 0);
    fl_drop(result);
    if (fallible) {
        assert(fl_tag(error) == 1);
        Word failure = fl_field(error, 0);
        fl_drop(error);
        error = failure;
    }
    check_failure(error, cause, detail);
}

// Error(TryChildFailed(detail, [])) and return the owned detail.
static Word child_error(Word result) {
    assert(fl_tag(result) == 1);
    Word error = fl_field(result, 0);
    fl_drop(result);
    assert(fl_tag(error) == 0 && fl_tag(fl_field_borrow(error, 1)) == 0);
    Word detail = fl_field(error, 0);
    fl_drop(error);
    return detail;
}

static Word box(Word callback, Word item) {
    fl_drop(callback);
    return fl_task_call_ok(fl_make1(0, 0, item), 1);
}

static Word try_box(Word callback, Word item) {
    fl_drop(callback);
    if (item < 0) return fl_task_call_ok(fl_make1(1, 0, item), 1);
    return fl_task_call_ok(fl_make1(0, 1, fl_make1(0, 0, item)), 1);
}

static Word fail_second(Word callback, Word item) {
    fl_drop(callback);
    if (item == 200) return fl_task_abandon();
    return fl_task_call_ok(fl_make1(0, 0, item), 1);
}

// Force the second cleanup to report first when two workers are available.
static Word cleanup(Word callback, Word item) {
    fl_drop(callback);
    pal_mutex_lock(&lock);
    while (item == 23 && fl_workers() >= 2 && !first) pal_cond_wait(&changed, &lock);
    FlTaskOccurrence occurrence = {0};
    fl_task_report_teardown(&occurrence, "file", "close", "io", item);
    first = 1;
    pal_cond_broadcast(&changed);
    pal_mutex_unlock(&lock);
    if (item == -1) return fl_task_abandon();
    if (item == -2) return fl_task_call_ok(fl_make1(1, 0, 42), 1);
    return fl_task_call_ok(fl_make1(0, 0, item), 1);
}

static void check_cleanup(Word callback) {
    Word items = list((Word[]){23, 9}, 2);
    Word result = returned(fl_task_map_run(items, fl_copy(callback), 2, cleanup, 0, 0, 1, 0));
    assert(fl_tag(result) == 1);
    Word failure = fl_field_borrow(result, 0);
    assert(fl_tag(fl_field_borrow(failure, 0)) == 1);
    Word reports = fl_field_borrow(failure, 1);
    for (int i = 0; i < 2; i++) {
        assert(fl_tag(reports) == 1);
        Word report = fl_field_borrow(reports, 0);
        assert(fl_field_borrow(report, 0) == i && fl_field_borrow(report, 4) == (i ? 9 : 23));
        reports = fl_field_borrow(reports, 1);
    }
    assert(fl_tag(reports) == 0);
    fl_drop(result);
    for (Word item = -1; item >= -2; item--) {
        result = returned(fl_task_map_run(list(&item, 1), fl_copy(callback), 1, cleanup, 1, 0, 0, 0));
        assert(fl_tag(result) == 1);
        failure = fl_field_borrow(result, 0);
        if (item == -1) {
            assert(fl_tag(failure) == 1);
            failure = fl_field_borrow(failure, 0);
            Word primary = fl_field_borrow(failure, 0);
            assert(fl_tag(primary) == 0 && fl_tag(fl_field_borrow(primary, 0)) == FL_TASK_CHILD_RUNTIME_FAILED);
        } else assert(fl_tag(failure) == 0 && fl_field_borrow(failure, 0) == 42);
        reports = fl_field_borrow(failure, 1);
        assert(fl_tag(reports) == 1 && fl_field_borrow(fl_field_borrow(reports, 0), 4) == item);
        fl_drop(result);
    }
}

static Word try_unbox(Word callback, Word item) {
    fl_drop(callback);
    Word value = fl_field(item, 0);
    if (value < 0) {
        // Force two admitted calls to compete for ChildFailed. Each moves
        // its own input reference into the error, including the loser.
        pal_mutex_lock(&lock);
        calls++;
        pal_cond_broadcast(&changed);
        while (gated && calls < 2) pal_cond_wait(&changed, &lock);
        pal_mutex_unlock(&lock);
        return fl_task_call_ok(fl_make1(1, 1, item), 1);
    }
    fl_drop(item);
    return fl_task_call_ok(fl_make1(0, 0, value), 1);
}

static Word boxed_list(Word callback, const Word *values, int n) {
    Word result = returned(fl_task_map_run(list(values, n), fl_copy(callback), INT64_MAX, box, 0, 0, 1, 0));
    assert(fl_tag(result) == 0);
    Word boxes = fl_field(result, 0);
    fl_drop(result);
    return boxes;
}

static Word cancel_first(Word callback, Word item) {
    assert(fl_field(item, 0) == 17 && !calls);
    calls++;
    fl_group_cancel((FlGroup *)fl_field(callback, 0));
    fl_drop(item);
    return box(callback, 42);
}

// Run one batch the way compiled code does: through an entry shim that
// reports whether the callee left abnormally (src/task_scope.c).
static Word (*batch)(Word, Word);
static FlInvokeStatus entered(Word callback, Word items) {
    Word out = 0x5eed;
    FlInvokeStatus status = fl_task_enter2(batch, callback, items, 1, &out);
    assert(status == FL_ABNORMAL ? out == 0x5eed : out != 0x5eed);
    if (status == FL_OK) fl_drop(out);
    return status;
}

static Word cancel_batch(Word callback, Word boxes) {
    return fl_task_map_run(boxes, callback, 1, cancel_first, 0, 1, 1, 0);
}

static void interrupted(void *ctx) {
    // Cancellation leaves one new box and three untouched inputs, including
    // the second item in the runner's first claim. Join must drop all four.
    // DESIGN §17: the parent cancelled, so the batch leaves abnormally
    // instead of returning a catchable Error.
    Word callback = fl_make1(0, 0, (Word)ctx);
    Word boxes = boxed_list(callback, (Word[]){17, 18, 19, 20}, 4);
    batch = cancel_batch;
    assert(entered(callback, boxes) == FL_ABNORMAL);
}

static Word refused_batch(Word callback, Word boxes) {
    // Enter the outer callback first so this exercises runner admission,
    // rather than refusal of the callback itself.
    fl_group_cancel((FlGroup *)fl_field_borrow(callback, 0));
    return fl_task_map_run(boxes, callback, 2, try_unbox, 1, 1, 0, 1);
}

static void refused(void *ctx) {
    // pool.h: a cancelled ancestor prevents even the first runner starting.
    Word callback = fl_make1(0, 0, (Word)ctx);
    Word boxes = boxed_list(callback, (Word[]){-1, -2}, 2);
    batch = refused_batch;
    assert(entered(callback, boxes) == FL_ABNORMAL);
}

// A String -> String map whose callback leaves abnormally after entry: it
// releases its own item, so join drops only the other, untouched inputs.
static FlGroup *outer_group;
static Word leave_after_entry(Word callback, Word item) {
    fl_drop(callback);
    fl_drop(item);
    fl_group_cancel(outer_group);
    return fl_task_abandon();
}

static Word strings_batch(Word callback, Word items) {
    return fl_task_map_run(items, callback, 1, leave_after_entry, 0, 1, 1, 0);
}

static void strings(void *ctx) {
    outer_group = ctx;
    Word text = fl_literal("abc", 3);
    Word items = fl_make(0, 0, 0, NULL);
    for (int i = 0; i < 3; i++) items = fl_make(1, 2, 3, (Word[]){fl_copy(text), items});
    batch = strings_batch;
    assert(entered(fl_make(0, 0, 0, NULL), items) == FL_ABNORMAL);
    fl_drop(text);
}

int main(void) {
    alarm(15);
    Word callback = fl_make(0, 1, 0, (Word[]){13});
    check_cleanup(callback);
    Word items = list((Word[]){200, 100, -199, 0}, 4);
    Word expected[] = {26, 13, -25, 0};
    for (int fallible = 0; fallible <= 1; fallible++) {
        calls = peak = first = third = 0;
        gated = fl_workers() >= 2;
        // DESIGN §17: validate before inspecting even an empty list.
        for (Word limit = -1; limit <= 0; limit++) {
            check_runtime(map(list(NULL, 0), callback, limit, fallible), fallible, FL_TASK_INVALID_CONCURRENCY, limit);
            check_runtime(map(fl_copy(items), callback, limit, fallible), fallible, FL_TASK_INVALID_CONCURRENCY, limit);
        }
        // An entered callback failed, not a launch. The first output is a
        // managed box for map and an Ok(Int) wrapper for try_map.
        Word failed = fl_task_map_run(list((Word[]){100, 200, 300}, 3), fl_copy(callback), 1,
                                      fail_second, fallible, 0, !fallible, 0);
        check_runtime(returned(failed), fallible, FL_TASK_CHILD_RUNTIME_FAILED, 1);
        Word empty = map(list(NULL, 0), callback, INT64_MAX, fallible);
        assert(!calls && fl_tag(empty) == 0);
        Word nil = fl_field(empty, 0);
        assert(fl_tag(nil) == 0);
        fl_drop(nil);
        fl_drop(empty);

        Word result = map(fl_copy(items), callback, 2, fallible);
        assert(!active && peak == (gated ? 2 : 1) && calls == 4);
        assert(fl_tag(result) == 0);
        Word values = fl_field(result, 0);
        fl_drop(result);
        for (int i = 0; i < 4; i++) {
            assert(fl_tag(values) == 1 && fl_field(values, 0) == expected[i]);
            Word tail = fl_field(values, 1);
            fl_drop(values);
            values = tail;
        }
        assert(fl_tag(values) == 0);
        fl_drop(values);
    }
    fl_drop(items);

    // DESIGN §18: even the rest of an already reserved range must stop.
    gated = calls = peak = 0;
    Word batch[64] = {100, -1, 200};
    assert(child_error(map(list(batch, 64), callback, 1, 1)) == -73);
    assert(calls == 2 && peak == 1 && !active);
    // Discard the completed managed output without dropping untouched Ints.
    assert(child_error(returned(fl_task_map_run(list(batch, 64), fl_copy(callback), 1, try_box, 1, 0, 1, 0))) == -1);

    Word boxes = boxed_list(callback, (Word[]){37, 8}, 2);
    check_runtime(returned(fl_task_map_run(fl_copy(boxes), fl_copy(callback), -3, try_unbox, 1, 1, 0, 1)), 1, FL_TASK_INVALID_CONCURRENCY, -3);
    Word result = returned(fl_task_map_run(boxes, fl_copy(callback), INT64_MAX, try_unbox, 1, 1, 0, 1));
    assert(fl_tag(result) == 0);
    Word values = fl_field(result, 0);
    Word tail = fl_field(values, 1);
    assert(fl_field(values, 0) == 37 && fl_field(tail, 0) == 8);
    fl_drop(tail);
    fl_drop(values);
    fl_drop(result);

    for (int limit = 1; limit <= 2 && limit <= fl_workers(); limit++) {
        gated = limit == 2;
        calls = 0;
        boxes = boxed_list(callback, (Word[]){7, -1, -2, 9}, 4);
        result = returned(fl_task_map_run(boxes, fl_copy(callback), limit, try_unbox, 1, 1, 0, 1));
        assert(calls == limit);
        Word detail = child_error(result);
        Word code = fl_field(detail, 0);
        assert(code == -1 || (gated && code == -2));
        fl_drop(detail);
    }
    fl_drop(callback);
    calls = gated = 0;
    FlGroup *parent = fl_group_new();
    assert(parent && fl_group_start(parent, refused, parent));
    assert(!fl_group_join(parent) && !calls);
    parent = fl_group_new();
    assert(parent && fl_group_start(parent, interrupted, parent));
    assert(!fl_group_join(parent) && calls == 1);
    parent = fl_group_new();
    assert(parent && fl_group_start(parent, strings, parent));
    assert(!fl_group_join(parent));
    return 0;
}
