// cc -std=c11 -pthread -Isrc tests/timer_service.c src/timer_service.c src/reactor.c
#define _DEFAULT_SOURCE
#include "timer_service.h"
#include "reactor.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <time.h>
#include <unistd.h>

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static int order[8], fired_count;

static void record(void *ctx) {
    pthread_mutex_lock(&lock);
    order[fired_count++] = (int)(long)ctx;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
}

static void wait_fired(int n) {
    pthread_mutex_lock(&lock);
    while (fired_count < n) pthread_cond_wait(&changed, &lock);
    pthread_mutex_unlock(&lock);
}

// Deadlines fire in order, whatever order they arrive in, and a cancelled
// one never fires.
static void ordering(void) {
    FlTimer *t[4];
    t[0] = fl_task_timer_start(fl_task_timer_deadline(30), record, (void *)3L);
    t[1] = fl_task_timer_start(fl_task_timer_deadline(10), record, (void *)1L);
    t[2] = fl_task_timer_start(fl_task_timer_deadline(20), record, (void *)2L);
    t[3] = fl_task_timer_start(fl_task_timer_deadline(15), record, (void *)9L);
    for (int i = 0; i < 4; i++) assert(t[i]);
    assert(!fl_task_timer_cancel(t[3]));
    wait_fired(3);
    assert(order[0] == 1 && order[1] == 2 && order[2] == 3);
    for (int i = 0; i < 3; i++) assert(fl_task_timer_cancel(t[i]));
    usleep(30000);
    assert(fired_count == 3);
}

// Int milliseconds past INT_MAX, or up to INT64_MAX, saturate instead of
// wrapping into the past. Such a timer waits and cancels cleanly.
static void far(void) {
    assert(fl_task_timer_deadline(-1) == -1);
    int64_t now = fl_loop_now();
    int64_t big = fl_task_timer_deadline(3000000000LL);
    assert(big > now + 2999999999LL * 1000000 && big < INT64_MAX);
    assert(fl_task_timer_deadline(INT64_MAX) == INT64_MAX);
    assert(fl_task_timer_deadline(INT64_MAX / 1000000) == INT64_MAX);
    FlTimer *a = fl_task_timer_start(big, record, (void *)7L);
    FlTimer *b = fl_task_timer_start(INT64_MAX, record, (void *)8L);
    assert(a && b);
    // A near deadline still fires promptly behind the far ones.
    FlTimer *c = fl_task_timer_start(fl_task_timer_deadline(1), record, (void *)4L);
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
    usleep(20000);
    atomic_fetch_add(&slow_runs, 1);
    atomic_store(&left, 1);
}

// Retirement waits for a firing callback, so its context may be freed as
// soon as cancel returns.
static void cancel_while_firing(void) {
    FlTimer *t = fl_task_timer_start(fl_task_timer_deadline(0), slow, NULL);
    assert(t);
    while (!atomic_load(&inside)) usleep(100);
    assert(fl_task_timer_cancel(t));
    assert(atomic_load(&left));
}

static atomic_int hits[256];

static void hit(void *ctx) { atomic_fetch_add(&hits[(long)ctx], 1); }

// Expiry racing cancellation: each timer fires at most once, and cancel
// reports exactly whether it did.
static void racing(void) {
    for (int round = 0; round < 20; round++) {
        FlTimer *t[256];
        for (long i = 0; i < 256; i++) {
            t[i] = fl_task_timer_start(fl_task_timer_deadline(i % 3), hit, (void *)i);
            assert(t[i]);
        }
        usleep((unsigned)(round % 4) * 500);
        for (int i = 0; i < 256; i++) {
            int ran = fl_task_timer_cancel(t[i]);
            assert(atomic_exchange(&hits[i], 0) == ran);
        }
    }
    usleep(5000);
    for (int i = 0; i < 256; i++) assert(!atomic_load(&hits[i]));
}

int main(void) {
    alarm(20);
    ordering();
    far();
    cancel_while_firing();
    racing();
    assert(atomic_load(&slow_runs) == 1);
    return 0;
}
