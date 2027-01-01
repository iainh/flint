#ifndef FLINT_TASK_WAIT_H
#define FLINT_TASK_WAIT_H
#include "pal_thread.h"
#include "pool.h"
#include "reactor.h"
#include "timer_service.h"
#include <time.h>

// Channel and mailbox waits share the reactor's monotonic clock. Every
// caller rechecks its condition after a signal or a spurious wake.
#ifdef _WIN32
static int cond_init_monotonic(pal_cond *c) { return pal_cond_init(c); }
static void cond_wait_until(pal_cond *c, pal_mutex *m, int64_t deadline_ns) {
    int64_t left = deadline_ns - fl_loop_now();
    if (left <= 0) return;
    // Round up to milliseconds, staying below INFINITE (0xFFFFFFFF).
    int64_t ms = left / 1000000 + (left % 1000000 != 0);
    SleepConditionVariableSRW(c, m, ms > 0x7FFFFFFF ? 0x7FFFFFFF : (DWORD)ms, 0);
}
#else
static int cond_init_monotonic(pal_cond *c) {
    pthread_condattr_t attr;
    if (pthread_condattr_init(&attr)) return -1;
    int failed = pthread_condattr_setclock(&attr, CLOCK_MONOTONIC) || pthread_cond_init(c, &attr);
    pthread_condattr_destroy(&attr);
    return failed ? -1 : 0;
}
static void cond_wait_until(pal_cond *c, pal_mutex *m, int64_t deadline_ns) {
    struct timespec at = {(time_t)(deadline_ns / 1000000000), (long)(deadline_ns % 1000000000)};
    pthread_cond_timedwait(c, m, &at);
}
#endif

// Ambient cancellation has no notifier. Poll at most every 10 ms and
// wake at the inherited deadline even when the local wait is unbounded.
static int64_t next_wake(int64_t deadline, int64_t outer, int parked) {
    if (parked != 2) return deadline;
    int64_t slice = fl_task_timer_deadline(10);
    if (outer && outer < deadline) deadline = outer;
    return slice < deadline ? slice : deadline;
}

static int cancelled(int64_t outer) {
    if (outer) {
        int64_t now = fl_loop_now();
        if (now >= outer) fl_group_expire_deadlines(now);
    }
    return fl_group_current_cancelled();
}
#endif
