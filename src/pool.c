#define _GNU_SOURCE
#include "pool.h"
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

// DESIGN §§17–18: the parent's job remains live through every nested join.
// Follow that logical ancestry, not the stack of a thread helping a waiter.
typedef struct Job Job;
struct FlGroup {
    Job *parent, *children;
    int closed;
    atomic_int cancelled;
    int64_t deadline; // set once before the first start, 0 for none
};

struct Job {
    FlGroup *group;
    void (*run)(void *);
    void *ctx;
    Job *next, **prev;          // ready FIFO
    Job *sibling, **link;       // unfinished children, including running jobs
    atomic_int cancelled;       // this job alone, e.g. a race's loser
};

static _Thread_local Job *current;
static pthread_once_t once = PTHREAD_ONCE_INIT;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static Job *ready, **tail = &ready;
static int width, active, outstanding;
static unsigned long returning, turn;
enum { MaxWorkers = 256, MaxJobs = 65536 };

// Parent and group links are immutable and live through the nested join.
// Poll without taking the queue lock on every map item. Writers still hold
// the lock to serialize cancellation with admission and wake waiters.
static int job_cancelled(Job *job) { return atomic_load(&job->cancelled) || fl_group_cancelled(job->group); }

int fl_group_cancelled(FlGroup *g) {
    for (;;) {
        if (atomic_load(&g->cancelled)) return 1;
        if (!g->parent) return 0;
        if (atomic_load(&g->parent->cancelled)) return 1;
        g = g->parent->group;
    }
}

int fl_group_current_cancelled(void) { return current && job_cancelled(current); }

void fl_group_set_deadline(FlGroup *g, int64_t deadline_ns) { g->deadline = deadline_ns; }

int64_t fl_group_current_deadline(void) {
    int64_t best = 0;
    for (Job *job = current; job; job = job->group->parent) {
        int64_t d = job->group->deadline;
        if (d && (!best || d < best)) best = d;
    }
    return best;
}

static void execute(Job *job) {
    *job->prev = job->next;
    if (job->next) job->next->prev = job->prev;
    else tail = job->prev;

    if (!job_cancelled(job)) {
        Job *saved = current;
        current = job;
        pthread_mutex_unlock(&lock);
        job->run(job->ctx);
        pthread_mutex_lock(&lock);
        current = saved;
    }

    *job->link = job->sibling;
    if (job->sibling) job->sibling->link = job->link;
    outstanding--;
    free(job);
    pthread_cond_broadcast(&changed);
}

static void *worker(void *unused) {
    (void)unused;
    pthread_mutex_lock(&lock);
    for (;;) {
        while (!ready || active == width || turn != returning)
            pthread_cond_wait(&changed, &lock);
        active++;
        execute(ready);
        active--;
    }
    return NULL;
}

static void init(void) {
    long count = sysconf(_SC_NPROCESSORS_ONLN);
#ifdef __linux__
    cpu_set_t mask;
    if (!sched_getaffinity(0, sizeof mask, &mask)) count = CPU_COUNT(&mask);
    // Linux cgroup v2 cpu.max: quota and period in microseconds, or max.
    FILE *limit = fopen("/sys/fs/cgroup/cpu.max", "r");
    if (limit) {
        long quota, period;
        if (fscanf(limit, "%ld%ld", &quota, &period) == 2 && quota > 0 && period > 0) {
            long cpus = 1 + (quota - 1) / period;
            if (cpus < count) count = cpus;
        }
        fclose(limit);
    }
#endif
    const char *env = getenv("FLINT_WORKERS");
    if (env) {
        char *end;
        long n = strtol(env, &end, 10);
        if (n > 0 && !*end) count = n;
    }
    width = count < 1 ? 1 : count > MaxWorkers ? MaxWorkers : (int)count;

    // One spare stack can use a lent permit. Never create a thread per wait.
    // Fall back to fewer workers on resource pressure, or refuse creation.
    for (int i = 0; i <= width; i++) {
        pthread_t thread;
        if (pthread_create(&thread, NULL, worker, NULL)) {
            pthread_mutex_lock(&lock);
            width = i;
            pthread_mutex_unlock(&lock);
            break;
        }
        // Process lifetime: an atexit join could wait on the worker that
        // called fl_trap (runtime.c) or on a parent waiting for that worker.
        pthread_detach(thread);
    }
}

int fl_workers(void) {
    pthread_once(&once, init);
    return width ? width : 1;
}

FlGroup *fl_group_new(void) {
    pthread_once(&once, init);
    if (!width) return NULL;
    FlGroup *g = calloc(1, sizeof *g);
    if (g) {
        g->parent = current;
        atomic_init(&g->cancelled, 0);
    }
    return g;
}

int fl_group_start(FlGroup *g, void (*run)(void *), void *ctx) {
    pthread_mutex_lock(&lock);
    Job *job = NULL;
    if (!g->closed && !fl_group_cancelled(g) && outstanding < MaxJobs)
        job = malloc(sizeof *job);
    if (!job) {
        atomic_store(&g->cancelled, 1);
    } else {
        *job = (Job){ .group = g, .run = run, .ctx = ctx, .prev = tail,
                      .sibling = g->children, .link = &g->children };
        atomic_init(&job->cancelled, 0);
        if (g->children) g->children->link = &job->sibling;
        g->children = job;
        *tail = job;
        tail = &job->next;
        outstanding++;
    }
    int admitted = job != NULL;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
    return admitted;
}

// DESIGN §17: a yielding job lends its stack to one ready job, so a
// one-worker race still runs both branches. Only one level deep: a job run
// here that yields again just gives up the CPU.
static _Thread_local int yielding;

void fl_group_yield(void) {
    pthread_mutex_lock(&lock);
    int ran = 0;
    if (current && !yielding && ready && turn == returning) {
        yielding = 1;
        execute(ready);
        yielding = 0;
        ran = 1;
    }
    pthread_mutex_unlock(&lock);
    if (!ran) sched_yield();
}

void fl_group_cancel_child(FlGroup *g, void *ctx) {
    pthread_mutex_lock(&lock);
    for (Job *job = g->children; job; job = job->sibling)
        if (job->ctx == ctx) atomic_store(&job->cancelled, 1);
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
}

void fl_group_cancel(FlGroup *g) {
    pthread_mutex_lock(&lock);
    atomic_store(&g->cancelled, 1);
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
}

// DESIGN §18, “A join should run the work it needs”. A single-child wait
// excludes even siblings. A group join prefers direct children to descendants.
static Job *eligible(FlGroup *g, Job *target) {
    Job *descendant = NULL;
    for (Job *job = ready; job; job = job->next) {
        if (target ? job == target : job->group == g) return job;
        if (descendant) continue;
        for (Job *p = job->group->parent; p; p = p->group->parent) {
            if (target ? p == target : p->group == g) {
                descendant = job;
                break;
            }
        }
    }
    return descendant;
}

static void drain(FlGroup *g, int single, void *ctx) {
    int held = current != NULL;
    for (;;) {
        Job *target = g->children;
        if (single) while (target && target->ctx != ctx) target = target->sibling;
        if (!target) break;
        if (held || (active < width && turn == returning)) {
            Job *job = eligible(g, single ? target : NULL);
            if (job) {
                if (!held) active++;
                execute(job);
                if (!held) active--;
                continue;
            }
        }
        // POSIX pthread_cond_wait atomically releases lock and registers the
        // waiter. No completion or enqueue can slip between check and sleep.
        if (held) {
            held = 0;
            active--;
            pthread_cond_broadcast(&changed);
        }
        pthread_cond_wait(&changed, &lock);
    }
    // Native drivers need a permit only while helping. Resume parked Flint
    // frames in ticket order before admitting fresh work.
    if (current && !held) {
        unsigned long ticket = returning++;
        while (ticket != turn || active == width) pthread_cond_wait(&changed, &lock);
        active++;
        turn++;
        pthread_cond_broadcast(&changed);
    }
}

void fl_group_wait(FlGroup *g, void *ctx) {
    pthread_mutex_lock(&lock);
    drain(g, 1, ctx);
    pthread_mutex_unlock(&lock);
}

int fl_group_join_status(FlGroup *g) {
    pthread_mutex_lock(&lock);
    g->closed = 1;
    drain(g, 0, NULL);
    int status = g->parent && job_cancelled(g->parent)              ? FL_GROUP_OUTER_CANCELLED
                 : atomic_load(&g->cancelled)                     ? FL_GROUP_CANCELLED
                                                                  : FL_GROUP_OK;
    pthread_mutex_unlock(&lock);
    free(g);
    return status;
}

// Give up this worker's CPU permit around a passive wait, and take one back
// in ticket order, as a join does after it stops helping.
void fl_group_lend_permit(void) {
    pthread_mutex_lock(&lock);
    if (current) {
        active--;
        pthread_cond_broadcast(&changed);
    }
    pthread_mutex_unlock(&lock);
}

void fl_group_reclaim_permit(void) {
    pthread_mutex_lock(&lock);
    if (current) {
        unsigned long ticket = returning++;
        while (ticket != turn || active == width) pthread_cond_wait(&changed, &lock);
        active++;
        turn++;
        pthread_cond_broadcast(&changed);
    }
    pthread_mutex_unlock(&lock);
}

int fl_group_join(FlGroup *g) { return fl_group_join_status(g) == FL_GROUP_OK; }
