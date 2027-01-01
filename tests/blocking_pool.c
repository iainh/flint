// cc -std=c11 -pthread -DFLINT_NO_MAIN -Isrc tests/blocking_pool.c src/blocking_pool.c
//    src/pool.c src/task_scope.c src/runtime.c -lm
// The Windows CI builds the same files with clang --target=x86_64-pc-windows-msvc.
#define _DEFAULT_SOURCE
#include "rt.h"
#include "blocking_pool.h"
#include "pool.h"
#include "task_failure.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdlib.h>
#include "compat.h"

// DESIGN §18's single-worker gated-writer test, without fibres. A reader
// blocks in read(2) on the blocking pool while the only CPU permit's other
// job, a writer, must still run and write the byte that releases it.
static int pipe_fd[2];
static atomic_int entered, work_entered, released;

static void blocking_read(void *unused) {
    (void)unused;
    atomic_fetch_add(&entered, 1);
    char byte;
    assert(read(pipe_fd[0], &byte, 1) == 1 && byte == 'x');
}

static void reader(void *unused) {
    (void)unused;
    FlBlockingJob job = {.run = blocking_read};
    assert(fl_group_park_begin() == 2);
    assert(fl_task_blocking_submit(&job));
    fl_task_blocking_wait(&job);
    fl_group_park_end();
}

static void writer(void *unused) {
    (void)unused;
    // Wait for the reader to be inside C, so the write can't satisfy it
    // before it parks. The writer's descriptor never blocks.
    while (!atomic_load(&entered)) compat_sleep_us(100);
    assert(write(pipe_fd[1], "x", 1) == 1);
}

static void gated(void *unused) {
    (void)unused;
    FlGroup *g = fl_group_new();
    assert(g);
    assert(fl_group_start(g, reader, NULL));
    assert(fl_group_start(g, writer, NULL));
    assert(fl_group_join(g));
}

// Run f as a job so it holds the only CPU permit, as Flint code does.
static void in_pool(void (*f)(void *)) {
    FlGroup *g = fl_group_new();
    assert(g);
    assert(fl_group_start(g, f, NULL));
    assert(fl_group_join(g));
}

// A closure stand-in: a box whose release is counted through its payload.
static Word closure(void) { return fl_make(0, 1, 1, (Word[]){fl_literal("capture", 7)}); }

static int gate[2];

static Word gated_work(Word env) {
    fl_drop(env);
    atomic_fetch_add(&work_entered, 1);
    char byte;
    assert(read(gate[0], &byte, 1) == 1);
    return fl_task_call_ok(fl_literal("result", 6), 1);
}

Word fl_task_blocking_run(Word work, Word (*invoke)(Word), Word managed);
static Word blocking(Word work) { return fl_task_blocking_run(work, gated_work, 1); }

static Word echo(Word work) { return fl_task_call_ok(work, 1); }

static Word returned(Word call) {
    assert(fl_tag(call) == FL_CALL_OK && fl_field_owned(call, 0));
    return fl_take_field(call, 0);
}

static void capture_limit(void) {
    // One job slot remains, but a 32-byte closure with a 64-byte capture
    // exceeds the remaining 95 bytes. Completion restores the whole budget.
    FlBlockingJob held = {.run = blocking_read, .capture_bytes = 1};
    assert(fl_task_blocking_submit(&held));
    Word out = returned(fl_task_blocking_run(closure(), echo, 1));
    assert(fl_tag(out) == 1);
    fl_drop(out);
    writer(NULL);
    fl_task_blocking_wait(&held);
    out = returned(fl_task_blocking_run(closure(), echo, 1));
    assert(fl_tag(out) == 0);
    fl_drop(out);

    // A managed array's slots retain their contents, including aliases.
    Word items = fl_array_new_managed(40, fl_literal("x", 1));
    assert(fl_task_capture_bytes(items, 512 + 40 * 64) == 512 + 40 * 64);
    out = returned(fl_task_blocking_run(fl_make1(0, 1, items), echo, 1));
    assert(fl_tag(out) == 1);
    fl_drop(out);
}

// With the pool full, a request is refused before its work enters C. Its
// captures are released once, here, and the result is TaskWaitCapacityFull.
// The writer outside the refused caller still runs and opens the gate.
static void full(void *unused) {
    (void)unused;
    // gated() left one worker idle. Two back-to-back submissions must not
    // both claim that worker: neither job can finish until both enter.
    FlBlockingJob first = {.run = blocking_read}, second = {.run = blocking_read};
    assert(fl_task_blocking_submit(&first));
    assert(fl_task_blocking_submit(&second));
    while (atomic_load(&entered) != 2) compat_sleep_us(100);
    Word out = returned(fl_task_blocking_run(closure(), gated_work, 1));
    assert(atomic_load(&work_entered) == 0);
    assert(fl_tag(out) == 1);
    Word failure = fl_field_borrow(out, 0);
    Word primary = fl_field_borrow(failure, 0);
    assert(fl_tag(primary) == 0 && fl_tag(fl_field_borrow(primary, 0)) == FL_TASK_WAIT_CAPACITY_FULL);
    fl_drop(out);
    FlGroup *g = fl_group_new();
    assert(fl_group_start(g, writer, NULL));
    assert(fl_group_start(g, writer, NULL));
    assert(fl_group_join(g));
    fl_task_blocking_wait(&first);
    fl_task_blocking_wait(&second);
}

static FlGroup *cancel_me;

static void cancelled_child(void *unused) {
    (void)unused;
    Word out;
    // Entered C, then cancelled: the job runs to the end, its String is
    // released and the caller leaves abnormally without a value.
    assert(fl_task_enter1(blocking, closure(), &out) == FL_ABNORMAL);
    atomic_fetch_add(&released, 1);
}

static void canceller(void *unused) {
    (void)unused;
    while (atomic_load(&work_entered) < 1) compat_sleep_us(100);
    fl_group_cancel(cancel_me);
    assert(write(gate[1], "g", 1) == 1);
}

static void after_entry(void *unused) {
    (void)unused;
    FlGroup *outer = fl_group_new();
    cancel_me = fl_group_new();
    assert(outer && cancel_me);
    assert(fl_group_start(cancel_me, cancelled_child, NULL));
    assert(fl_group_start(outer, canceller, NULL));
    assert(!fl_group_join(cancel_me));
    assert(fl_group_join(outer));
}

// Refused before entry: an already cancelled caller never submits, and
// releases the captures itself.
static FlGroup *own;

static Word cancel_before_submit(Word work) {
    fl_group_cancel(own);
    return blocking(work);
}

static void refused_child(void *unused) {
    (void)unused;
    Word out = 0x5eed;
    assert(fl_task_enter1(cancel_before_submit, closure(), &out) == FL_ABNORMAL);
    assert(out == 0x5eed);
    assert(atomic_load(&work_entered) == 1);
}

static void before_entry(void *unused) {
    (void)unused;
    own = fl_group_new();
    assert(own && fl_group_start(own, refused_child, NULL));
    assert(!fl_group_join(own));
}

int main(void) {
    alarm(20);
    setenv("FLINT_WORKERS", "1", 1);
    setenv("FLINT_BLOCKING_THREADS", "2", 1);
    setenv("FLINT_BLOCKING_JOBS", "2", 1);
    setenv("FLINT_BLOCKING_BYTES", "96", 1);
    assert(fl_workers() == 1);
    assert(!pipe(pipe_fd) && !pipe(gate));
#ifndef _WIN32
    // The writer writes one byte to an empty pipe, which never blocks
    // anyway; a nonblocking descriptor makes that explicit where possible.
    assert(!fcntl(pipe_fd[1], F_SETFL, O_NONBLOCK));
#endif
    in_pool(gated);
    atomic_store(&entered, 0);
    in_pool(full);
    atomic_store(&entered, 0);
    in_pool(after_entry);
    assert(atomic_load(&released) == 1);
    in_pool(before_entry);
    capture_limit();
    return 0;
}
