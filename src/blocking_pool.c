#include "rt.h"
#include "blocking_pool.h"
#include "pool.h"
#include "task_failure.h"
#include <pthread.h>
#include <stdlib.h>

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t queued = PTHREAD_COND_INITIALIZER, finished = PTHREAD_COND_INITIALIZER;
static pthread_once_t once = PTHREAD_ONCE_INIT;
static FlBlockingJob *head, **tail = &head;
static int max_threads, max_jobs, threads, idle, admitted;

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
}

static void *worker(void *unused) {
    (void)unused;
    pthread_mutex_lock(&lock);
    for (;;) {
        while (!head) {
            idle++;
            pthread_cond_wait(&queued, &lock);
            idle--;
        }
        FlBlockingJob *job = head;
        head = job->next;
        if (!head) tail = &head;
        pthread_mutex_unlock(&lock);
        job->run(job->ctx);
        pthread_mutex_lock(&lock);
        job->done = 1;
        admitted--;
        pthread_cond_broadcast(&finished);
    }
    return NULL;
}

int fl_task_blocking_submit(FlBlockingJob *job) {
    pthread_once(&once, init);
    pthread_mutex_lock(&lock);
    if (admitted == max_jobs) {
        pthread_mutex_unlock(&lock);
        return 0;
    }
    // Start a thread only when no idle one can take the job. Keep at least
    // one thread for the queue, or refuse before accepting anything.
    if (!idle && threads < max_threads) {
        pthread_t thread;
        if (!pthread_create(&thread, NULL, worker, NULL)) {
            pthread_detach(thread);
            threads++;
        } else if (!threads) {
            pthread_mutex_unlock(&lock);
            return 0;
        }
    }
    admitted++;
    job->done = 0;
    job->next = NULL;
    *tail = job;
    tail = &job->next;
    pthread_cond_signal(&queued);
    pthread_mutex_unlock(&lock);
    return 1;
}

void fl_task_blocking_wait(FlBlockingJob *job) {
    fl_group_lend_permit();
    pthread_mutex_lock(&lock);
    while (!job->done) pthread_cond_wait(&finished, &lock);
    pthread_mutex_unlock(&lock);
    fl_group_reclaim_permit();
}

typedef struct {
    Word (*invoke)(Word);
    Word work, value;
    FlInvokeStatus status;
} Call;

static void call(void *ctx) {
    Call *c = ctx;
    c->status = fl_task_enter1(c->invoke, c->work, &c->value);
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
    FlBlockingJob job = {.run = call, .ctx = &c};
    if (!fl_task_blocking_submit(&job)) {
        fl_drop(work);
        return fl_task_error(fl_task_failure(FL_TASK_WAIT_CAPACITY_FULL, 0));
    }
    fl_task_blocking_wait(&job);
    if (c.status != FL_OK) return fl_task_error(fl_task_failure(FL_TASK_CHILD_RUNTIME_FAILED, 0));
    if (fl_group_current_cancelled()) {
        if (managed) fl_drop(c.value);
        return fl_task_abandon();
    }
    return fl_make(0, 1, managed, &c.value);
}
