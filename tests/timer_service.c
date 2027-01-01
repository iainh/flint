// cc -std=c11 -pthread -Isrc tests/timer_service.c src/timer_service.c src/reactor.c
// clang --target=x86_64-pc-windows-msvc -Isrc tests/timer_service.c src/timer_service.c src/reactor.c -lws2_32
#define _DEFAULT_SOURCE
#include "timer_service.h"
#include "reactor.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <stdatomic.h>
#include "compat.h"

static pal_mutex lock = PAL_MUTEX_INIT;
static pal_cond changed = PAL_COND_INIT;
static int order[8], fired_count;

static void record(void *ctx) {
    pal_mutex_lock(&lock);
    order[fired_count++] = (int)(intptr_t)ctx;
    pal_cond_broadcast(&changed);
    pal_mutex_unlock(&lock);
}

static void wait_fired(int n) {
    pal_mutex_lock(&lock);
    while (fired_count < n) pal_cond_wait(&changed, &lock);
    pal_mutex_unlock(&lock);
}

// Deadlines fire in order, whatever order they arrive in, and a cancelled
// one never fires.
static void ordering(void) {
    FlTimer *t[4];
    t[0] = fl_task_timer_start(fl_task_timer_deadline(30), record, (void *)(intptr_t)3);
    t[1] = fl_task_timer_start(fl_task_timer_deadline(10), record, (void *)(intptr_t)1);
    t[2] = fl_task_timer_start(fl_task_timer_deadline(20), record, (void *)(intptr_t)2);
    t[3] = fl_task_timer_start(fl_task_timer_deadline(15), record, (void *)(intptr_t)9);
    for (int i = 0; i < 4; i++) assert(t[i]);
    assert(!fl_task_timer_cancel(t[3]));
    wait_fired(3);
    assert(order[0] == 1 && order[1] == 2 && order[2] == 3);
    for (int i = 0; i < 3; i++) assert(fl_task_timer_cancel(t[i]));
    compat_sleep_us(30000);
    assert(fired_count == 3);
}

// Int milliseconds past INT_MAX, or up to INT64_MAX, saturate instead of
// wrapping into the past. Such a timer waits and cancels cleanly.
static void far_deadlines(void) {
    assert(fl_task_timer_deadline(-1) == -1);
    int64_t now = fl_loop_now();
    int64_t big = fl_task_timer_deadline(3000000000LL);
    assert(big > now + 2999999999LL * 1000000 && big < INT64_MAX);
    assert(fl_task_timer_deadline(INT64_MAX) == INT64_MAX);
    assert(fl_task_timer_deadline(INT64_MAX / 1000000) == INT64_MAX);
    FlTimer *a = fl_task_timer_start(big, record, (void *)(intptr_t)7);
    FlTimer *b = fl_task_timer_start(INT64_MAX, record, (void *)(intptr_t)8);
    assert(a && b);
    // A near deadline still fires promptly behind the far ones.
    FlTimer *c = fl_task_timer_start(fl_task_timer_deadline(1), record, (void *)(intptr_t)4);
    wait_fired(4);
    assert(order[3] == 4);
    assert(fl_task_timer_cancel(c));
    assert(!fl_task_timer_cancel(a) && !fl_task_timer_cancel(b));
    assert(!fl_task_timer_start(0, record, NULL) && !fl_task_timer_start(-5, record, NULL));
}

static atomic_int inside, left, slow_runs;

static void slow(void *unused) {
    (void)unused;
    atomic_store(&inside, 1);
    compat_sleep_us(20000);
    atomic_fetch_add(&slow_runs, 1);
    atomic_store(&left, 1);
}

// Retirement waits for a firing callback, so its context may be freed as
// soon as cancel returns.
static void cancel_while_firing(void) {
    FlTimer *t = fl_task_timer_start(fl_task_timer_deadline(0), slow, NULL);
    assert(t);
    while (!atomic_load(&inside)) compat_sleep_us(100);
    assert(fl_task_timer_cancel(t));
    assert(atomic_load(&left));
}

static atomic_int hits[256];

static void hit(void *ctx) { atomic_fetch_add(&hits[(intptr_t)ctx], 1); }

// Expiry racing cancellation: each timer fires at most once, and cancel
// reports exactly whether it did.
static void racing(void) {
    for (int round = 0; round < 20; round++) {
        FlTimer *t[256];
        for (intptr_t i = 0; i < 256; i++) {
            t[i] = fl_task_timer_start(fl_task_timer_deadline(i % 3), hit, (void *)i);
            assert(t[i]);
        }
        compat_sleep_us((unsigned)(round % 4) * 500);
        for (int i = 0; i < 256; i++) {
            int ran = fl_task_timer_cancel(t[i]);
            assert(atomic_exchange(&hits[i], 0) == ran);
        }
    }
    compat_sleep_us(5000);
    for (int i = 0; i < 256; i++) assert(!atomic_load(&hits[i]));
}

int main(void) {
    alarm(20);
    ordering();
    far_deadlines();
    cancel_while_firing();
    racing();
    assert(atomic_load(&slow_runs) == 1);
    return 0;
}
