#include "rt.h"
#include "blocking_pool.h"
#include "pool.h"
#include "task_failure.h"
#include "pal_thread.h"
#include <stdlib.h>

static pal_mutex lock = PAL_MUTEX_INIT;
static pal_cond queued = PAL_COND_INIT, finished = PAL_COND_INIT;
static pal_once once = PAL_ONCE_INIT;
static FlBlockingJob *head, **tail = &head;
static int max_threads, max_jobs, threads, admitted;
static size_t max_bytes = 64 * 1024 * 1024, retained;

static int limit(const char *name, int fallback) {
    const char *env = getenv(name);
    if (!env) return fallback;
    char *end;
    long n = strtol(env, &end, 10);
    return n > 0 && n <= 4096 && !*end ? (int)n : fallback;
}

static void init(void) {
    max_threads = limit("FLINT_BLOCKING_THREADS", 16);
    max_jobs = limit("FLINT_BLOCKING_JOBS", 64);
    const char *env = getenv("FLINT_BLOCKING_BYTES");
    if (env && *env >= '1' && *env <= '9') {
        char *end;
        unsigned long long n = strtoull(env, &end, 10);
        if (!*end && n < SIZE_MAX) max_bytes = n;
    }
}

static PAL_THREAD_FN(worker) {
    (void)arg;
    pal_mutex_lock(&lock);
    for (;;) {
        while (!head) pal_cond_wait(&queued, &lock);
        FlBlockingJob *job = head;
        head = job->next;
        if (!head) tail = &head;
        pal_mutex_unlock(&lock);
        job->run(job->ctx);
        pal_mutex_lock(&lock);
        job->done = 1;
        admitted--;
        retained -= job->capture_bytes;
        pal_cond_broadcast(&finished);
    }
    return PAL_THREAD_RETURN;
}

int fl_task_blocking_submit(FlBlockingJob *job) {
    pal_call_once(&once, init);
    pal_mutex_lock(&lock);
    if (admitted == max_jobs || job->capture_bytes > max_bytes - retained) {
        pal_mutex_unlock(&lock);
        return 0;
    }
    // Count queued jobs too: a signalled worker cannot claim its job until
    // it reacquires the lock, and another submission can arrive first.
    if (admitted >= threads && threads < max_threads) {
        pal_thread thread;
        if (!pal_thread_start(&thread, worker, NULL)) {
            pal_thread_detach(thread);
            threads++;
        } else if (!threads) {
            pal_mutex_unlock(&lock);
            return 0;
        }
    }
    admitted++;
    retained += job->capture_bytes;
    job->done = 0;
    job->next = NULL;
    *tail = job;
    tail = &job->next;
    pal_cond_signal(&queued);
    pal_mutex_unlock(&lock);
    return 1;
}

void fl_task_blocking_wait(FlBlockingJob *job) {
    pal_mutex_lock(&lock);
    while (!job->done) pal_cond_wait(&finished, &lock);
    pal_mutex_unlock(&lock);
}

typedef struct {
    Word (*invoke)(Word);
    Word work, value;
    FlInvokeStatus status;
    FlTaskReports reports;
} Call;

static void call(void *ctx) {
    Call *c = ctx;
    FlTaskSink saved = fl_task_bind_reports((FlTaskSink){&c->reports, 0});
    c->status = fl_task_enter1(c->invoke, c->work, &c->value);
    fl_task_bind_reports(saved);
}

// src/task.fl blocking. DESIGN §18: refuse before the work is handed over
// when the pool is full, releasing the captures here. Once the job has
// started it runs to the end; a cancellation that arrived meanwhile drops
// the value and leaves abnormally.
Word fl_task_blocking_run(Word work, Word (*invoke)(Word), Word managed) {
    if (fl_group_current_cancelled()) {
        fl_drop(work);
        return fl_task_abandon();
    }
    Call c = {.invoke = invoke, .work = work};
    pal_call_once(&once, init);
    FlBlockingJob job = {.run = call, .ctx = &c, .capture_bytes = fl_task_capture_bytes(work, max_bytes)};
    // After publication the native worker borrows our stack until done.
    // Reserve the wait first: it must never fail after that point.
    int parked = job.capture_bytes == SIZE_MAX ? 0 : fl_group_park_begin();
    if (!parked || !fl_task_blocking_submit(&job)) {
        if (parked == 2) fl_group_park_end();
        fl_drop(work);
        return fl_task_call_error(fl_task_failure(FL_TASK_WAIT_CAPACITY_FULL, 0));
    }
    fl_task_blocking_wait(&job);
    if (parked == 2) fl_group_park_end();
    if (fl_group_current_cancelled()) {
        if (c.status == FL_OK && managed) fl_drop(c.value);
        fl_task_forward_reports(&c.reports);
        return fl_task_abandon();
    }
    if (c.status != FL_OK || c.reports.count) {
        if (c.status == FL_OK && managed) fl_drop(c.value);
        return fl_task_call_error(fl_task_failure_with(c.status == FL_OK ? -1 : FL_TASK_CHILD_RUNTIME_FAILED, 0, &c.reports));
    }
    return fl_task_call_ok(fl_make1(0, managed, c.value), 1);
}
