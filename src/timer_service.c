#define _POSIX_C_SOURCE 200809L
#include "timer_service.h"
#include "reactor.h"
#include <pthread.h>
#include <stdlib.h>
#include <sys/eventfd.h>

enum { ARMED, FIRING, FIRED };
enum { Millisecond = 1000000 };

struct FlTimer {
    int64_t deadline;
    void (*fire)(void *);
    void *ctx;
    unsigned pos;
    int state;
};

// The lock guards the heap and every timer's state. The poller alone owns
// the loop; submitters only write its eventfd.
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t fired = PTHREAD_COND_INITIALIZER;
static pthread_once_t once = PTHREAD_ONCE_INIT;
static FlLoop *loop;
static int wake = -1;
static FlTimer **heap;
static unsigned count, capacity;

int64_t fl_task_timer_deadline(int64_t ms) {
    if (ms < 0) return -1;
    int64_t now = fl_loop_now();
    if (now < 0) return INT64_MAX;
    // Checked Int milliseconds to nanoseconds: saturate instead of wrapping.
    if (ms > (INT64_MAX - now) / Millisecond) return INT64_MAX;
    int64_t deadline = now + ms * Millisecond;
    return deadline ? deadline : 1;
}

static void place(FlTimer *t, unsigned p) {
    heap[p] = t;
    t->pos = p;
}

static void sift(unsigned p) {
    FlTimer *t = heap[p];
    while (p) {
        unsigned parent = (p - 1) / 2;
        if (heap[parent]->deadline <= t->deadline) break;
        place(heap[parent], p);
        p = parent;
    }
    while (2 * p + 1 < count) {
        unsigned c = 2 * p + 1;
        if (c + 1 < count && heap[c + 1]->deadline < heap[c]->deadline) c++;
        if (t->deadline <= heap[c]->deadline) break;
        place(heap[c], p);
        p = c;
    }
    place(t, p);
}

static void unlink_timer(FlTimer *t) {
    unsigned p = t->pos;
    FlTimer *last = heap[--count];
    if (p == count) return;
    place(last, p);
    sift(p);
}

static void *poller(void *unused) {
    (void)unused;
    pthread_mutex_lock(&lock);
    for (;;) {
        int64_t now = fl_loop_now();
        while (count && heap[0]->deadline <= now) {
            FlTimer *t = heap[0];
            unlink_timer(t);
            t->state = FIRING;
            // Fire outside the lock: it may take the pool lock, and a
            // canceller waiting on this timer must not hold either.
            pthread_mutex_unlock(&lock);
            t->fire(t->ctx);
            pthread_mutex_lock(&lock);
            t->state = FIRED;
            pthread_cond_broadcast(&fired);
        }
        fl_loop_timer_at(loop, 0, count ? heap[0]->deadline : 0);
        pthread_mutex_unlock(&lock);
        FlEvent ev;
        // A failed wait only delays the recheck; the next wake retries.
        fl_loop_wait(loop, &ev);
        pthread_mutex_lock(&lock);
    }
    return NULL;
}

static void init(void) {
    loop = fl_loop_new(1);
    if (!loop) return;
    pthread_t thread;
    if (pthread_create(&thread, NULL, poller, NULL)) {
        fl_loop_free(loop);
        loop = NULL;
        return;
    }
    pthread_detach(thread);
    wake = fl_loop_wake_fd(loop);
}

FlTimer *fl_task_timer_start(int64_t deadline, void (*fire)(void *), void *ctx) {
    pthread_once(&once, init);
    if (wake < 0 || deadline <= 0) return NULL;
    FlTimer *t = malloc(sizeof *t);
    if (!t) return NULL;
    *t = (FlTimer){.deadline = deadline, .fire = fire, .ctx = ctx, .state = ARMED};
    pthread_mutex_lock(&lock);
    if (count == capacity) {
        unsigned next = capacity ? capacity * 2 : 16;
        FlTimer **grown = next > capacity ? realloc(heap, next * sizeof *heap) : NULL;
        if (!grown) {
            pthread_mutex_unlock(&lock);
            free(t);
            return NULL;
        }
        heap = grown;
        capacity = next;
    }
    heap[count] = t;
    t->pos = count++;
    sift(t->pos);
    int earliest = heap[0] == t;
    pthread_mutex_unlock(&lock);
    // Only a new earliest deadline changes how long the poller sleeps.
    if (earliest) eventfd_write(wake, 1);
    return t;
}

int fl_task_timer_cancel(FlTimer *t) {
    if (!t) return 0;
    pthread_mutex_lock(&lock);
    if (t->state == ARMED) unlink_timer(t);
    while (t->state == FIRING) pthread_cond_wait(&fired, &lock);
    int ran = t->state == FIRED;
    pthread_mutex_unlock(&lock);
    free(t);
    return ran;
}
