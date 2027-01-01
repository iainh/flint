#define _GNU_SOURCE
#include "pool.h"
#include "pal_thread.h"
#ifdef __linux__
#include <sched.h>
#endif
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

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
    _Bool persistent, executing, pending, retiring;
};

static _Thread_local Job *current;
static pal_once once = PAL_ONCE_INIT;
static pal_mutex lock = PAL_MUTEX_INIT;
static pal_cond changed = PAL_COND_INIT;
static Job *ready, **tail = &ready;
static int width, active, outstanding;
// DESIGN §18: threads counts every worker; parked counts those blocked
// outside the pool (channel, reply and select waits) by fl_group_park_begin.
static int threads, parked, max_parked;
// Threads waiting for a permit in arrival order, each on its own stack.
typedef struct Turn Turn;
struct Turn {
    Turn *next;
    pal_cond wake;
};
static Turn *turns, **turns_tail = &turns;
// Yielding jobs hand ready work to idle threads. claims counts every such
// thread until it holds a permit; handoffs counts those yet to get in line.
static int queued, idle, claims, handoffs;
enum { MaxWorkers = 256, MaxJobs = 65536, MaxParked = 4096 };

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

int fl_group_current_cancelled(void) { return current && !current->retiring && job_cancelled(current); }

int fl_group_inside(FlGroup *group) {
    for (Job *job = current; job; job = job->group->parent)
        if (job->group == group) return 1;
    return 0;
}

void fl_group_set_deadline(FlGroup *g, int64_t deadline_ns) { g->deadline = deadline_ns; }

int64_t fl_group_current_deadline(void) {
    int64_t best = 0;
    for (Job *job = current; job; job = job->group->parent) {
        int64_t d = job->group->deadline;
        if (d && (!best || d < best)) best = d;
    }
    return best;
}

// A timed wait may wake before the poller fires. Cancel the owning group
// before leaving the wait so intermediate joins see outer cancellation too.
void fl_group_expire_deadlines(int64_t now) {
    for (Job *job = current; job; job = job->group->parent) {
        FlGroup *g = job->group;
        if (g->deadline && g->deadline <= now) fl_group_cancel(g);
    }
}

static void enqueue(Job *job) {
    job->prev = tail;
    job->next = NULL;
    *tail = job;
    tail = &job->next;
    queued++;
    pal_cond_broadcast(&changed);
}

static void execute(Job *job) {
    *job->prev = job->next;
    if (job->next) job->next->prev = job->prev;
    else tail = job->prev;
    queued--;

    if (job->persistent || !job_cancelled(job)) {
        Job *saved = current;
        current = job;
        job->executing = 1;
        pal_mutex_unlock(&lock);
        job->run(job->ctx);
        pal_mutex_lock(&lock);
        current = saved;
        job->executing = 0;
        if (job->persistent && !job->retiring) {
            if (job->pending) {
                job->pending = 0;
                enqueue(job);
            } else {
                // An idle turn also returns a CPU permit. A sender may
                // already be waiting to resume after admission.
                pal_cond_broadcast(&changed);
            }
            return;
        }
    }

    *job->link = job->sibling;
    if (job->sibling) job->sibling->link = job->link;
    outstanding--;
    free(job);
    pal_cond_broadcast(&changed);
}

// Return a permit to the first thread in line, or to anyone if none is.
static void release(void) {
    active--;
    if (turns) pal_cond_signal(&turns->wake);
    else pal_cond_broadcast(&changed);
}

// DESIGN §18: after lending its permit, a thread waits for a fair turn to
// get one back. Arrival order resumes earlier frames before fresh work.
// Wake only the next thread, or many yielding jobs would wake each other.
static void resume(void) {
    Turn self = { .next = NULL };
    pal_cond_init(&self.wake);
    *turns_tail = &self;
    turns_tail = &self.next;
    while (turns != &self || active == width) pal_cond_wait(&self.wake, &lock);
    turns = self.next;
    if (!turns) turns_tail = &turns;
    active++;
    if (active < width) {
        if (turns) pal_cond_signal(&turns->wake);
        else if (ready) pal_cond_broadcast(&changed);
    }
    pal_cond_destroy(&self.wake);
}

static PAL_THREAD_FN(worker) {
    (void)arg;
    pal_mutex_lock(&lock);
    for (;;) {
        while (!handoffs && (!ready || active == width || turns))
            pal_cond_wait(&changed, &lock);
        idle--;
        if (handoffs) {
            // Fresh work normally waits until the line is empty. Yielding jobs
            // keep rejoining it, so wait for a permit among them.
            handoffs--;
            pal_cond_broadcast(&changed); // the yielding job follows this thread
            resume();
            claims--;
        } else {
            active++;
        }
        if (ready) execute(ready);
        idle++;
        release();
    }
    return PAL_THREAD_RETURN;
}

// Count a new thread as idle before it first takes the lock.
static int add_worker(void) {
    pal_thread thread;
    if (pal_thread_start(&thread, worker, NULL)) return 0;
    // Process lifetime: an atexit join could wait on the worker that
    // called fl_trap (runtime.c) or on a parent waiting for that worker.
    pal_thread_detach(thread);
    threads++;
    idle++;
    return 1;
}

static void init(void) {
    long count = pal_processor_count();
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
    max_parked = 64;
    const char *waits = getenv("FLINT_MAX_WAIT_THREADS");
    if (waits) {
        char *end;
        long n = strtol(waits, &end, 10);
        if (n >= 0 && !*end) max_parked = n > MaxParked ? MaxParked : (int)n;
    }

    // One spare stack can use a lent permit. Never create a thread per wait.
    // Fall back to fewer workers on resource pressure, or refuse creation.
    pal_mutex_lock(&lock);
    while (threads <= width && add_worker()) {}
    if (threads < width) width = threads;
    pal_mutex_unlock(&lock);
}

int fl_workers(void) {
    pal_call_once(&once, init);
    return width ? width : 1;
}

FlGroup *fl_group_new(void) {
    pal_call_once(&once, init);
    if (!width) return NULL;
    FlGroup *g = calloc(1, sizeof *g);
    if (g) {
        g->parent = current;
        atomic_init(&g->cancelled, 0);
    }
    return g;
}

static int admit(FlGroup *g, void (*run)(void *), void *ctx, int persistent) {
    pal_mutex_lock(&lock);
    Job *job = NULL;
    if (!g->closed && !fl_group_cancelled(g) && outstanding < MaxJobs)
        job = malloc(sizeof *job);
    if (!job) {
        atomic_store(&g->cancelled, 1);
    } else {
        *job = (Job){ .group = g, .run = run, .ctx = ctx, .persistent = persistent,
                      .sibling = g->children, .link = &g->children };
        atomic_init(&job->cancelled, 0);
        if (g->children) g->children->link = &job->sibling;
        g->children = job;
        if (!persistent) enqueue(job);
        outstanding++;
    }
    int admitted = job != NULL;
    if (!admitted) pal_cond_broadcast(&changed);
    pal_mutex_unlock(&lock);
    return admitted;
}

int fl_group_start(FlGroup *g, void (*run)(void *), void *ctx) { return admit(g, run, ctx, 0); }
int fl_group_reserve(FlGroup *g, void (*run)(void *), void *ctx) { return admit(g, run, ctx, 1); }

void fl_group_publish(FlGroup *g) {
    pal_mutex_lock(&lock);
    Job *job = g->children;
    // A sender can see Idle just before the previous turn returns. Never
    // let two workers enter the same ticket, even during that handoff.
    if (job->executing) job->pending = 1;
    else enqueue(job);
    pal_mutex_unlock(&lock);
}

void fl_group_retire(void) { current->retiring = 1; }

// DESIGN §17: a yielding job lends its permit, so a one-worker race still
// runs both branches. Give ready work its own stack. Run on this one, it
// could wait for the job beneath it. Only when no thread can be added does a
// job run here, one level deep, rather than leave ready work stranded.
static _Thread_local int yielding;

void fl_group_yield(void) {
    pal_mutex_lock(&lock);
    if (!current || (!ready && !turns)) {
        pal_mutex_unlock(&lock);
        pal_yield();
        return;
    }
    if (queued > claims) {
        // Share the wait budget, but not its slots: yields never refuse a wait.
        if (idle > handoffs || (threads - parked <= width + max_parked && add_worker())) {
            claims++;
            handoffs++;
            pal_cond_broadcast(&changed);
        } else if (!yielding) {
            yielding = 1;
            execute(ready);
            yielding = 0;
            pal_mutex_unlock(&lock);
            return;
        }
    }
    release();
    pal_mutex_unlock(&lock);
    pal_yield();
    pal_mutex_lock(&lock);
    // With one permit, a single yield must run the ready job first. Idle
    // threads need only the lock to get in line, so this wait is short.
    while (handoffs) pal_cond_wait(&changed, &lock);
    resume();
    pal_mutex_unlock(&lock);
}

void fl_group_cancel_child(FlGroup *g, void *ctx) {
    pal_mutex_lock(&lock);
    for (Job *job = g->children; job; job = job->sibling)
        if (job->ctx == ctx) atomic_store(&job->cancelled, 1);
    pal_cond_broadcast(&changed);
    pal_mutex_unlock(&lock);
}

void fl_group_cancel(FlGroup *g) {
    pal_mutex_lock(&lock);
    atomic_store(&g->cancelled, 1);
    pal_cond_broadcast(&changed);
    pal_mutex_unlock(&lock);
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
        if (held || (active < width && !turns)) {
            Job *job = eligible(g, single ? target : NULL);
            if (job) {
                if (!held) active++;
                execute(job);
                if (!held) release();
                continue;
            }
        }
        // POSIX pal_cond_wait atomically releases lock and registers the
        // waiter. No completion or enqueue can slip between check and sleep.
        if (held) {
            held = 0;
            release();
        }
        pal_cond_wait(&changed, &lock);
    }
    // Native drivers need a permit only while helping.
    if (current && !held) resume();
}

void fl_group_wait(FlGroup *g, void *ctx) {
    pal_mutex_lock(&lock);
    drain(g, 1, ctx);
    pal_mutex_unlock(&lock);
}

int fl_group_join_status(FlGroup *g) {
    pal_mutex_lock(&lock);
    g->closed = 1;
    drain(g, 0, NULL);
    int status = g->parent && job_cancelled(g->parent)              ? FL_GROUP_OUTER_CANCELLED
                 : atomic_load(&g->cancelled)                     ? FL_GROUP_CANCELLED
                                                                  : FL_GROUP_OK;
    pal_mutex_unlock(&lock);
    free(g);
    return status;
}

int fl_group_join(FlGroup *g) { return fl_group_join_status(g) == FL_GROUP_OK; }

// DESIGN §18: a parked worker keeps its stack, so replace it before it
// sleeps. Keep width + 1 unparked threads, as init does, and lend the
// permit. Mandatory joins never come here: they help or wait inside the
// pool and take nothing from this budget.
int fl_group_park_begin(void) {
    if (!current) return 1;
    pal_mutex_lock(&lock);
    if (parked >= max_parked) {
        pal_mutex_unlock(&lock);
        return 0;
    }
    parked++;
    while (threads - parked < width + 1) {
        if (add_worker()) continue;
        parked--;
        pal_mutex_unlock(&lock);
        return 0;
    }
    release();
    pal_mutex_unlock(&lock);
    return 2;
}

void fl_group_park_end(void) {
    if (!current) return;
    pal_mutex_lock(&lock);
    parked--;
    resume();
    pal_mutex_unlock(&lock);
}
