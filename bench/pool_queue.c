// Measure ready CPU jobs, never suspended callbacks or pinned continuations.
// See tasks.md for the Linux build command and workload.
#define _POSIX_C_SOURCE 200809L
#include "pool.h"
#include <inttypes.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

enum { Batch = 128, Count = 4096 };
typedef struct {
    uint64_t submitted, delay;
    uint32_t seed, result;
    unsigned steps;
} Job;
static Job internal[Count], external[Count];
static pthread_barrier_t start;

static uint64_t now(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) abort();
    return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

static uint32_t mix(uint32_t x, unsigned steps) {
    while (steps--) {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
    }
    return x;
}

static void compute(void *ctx) {
    Job *job = ctx;
    job->delay = now() - job->submitted;
    job->result = mix(job->seed, job->steps);
}

static void submit(void *ctx) {
    Job *jobs = ctx;
    int rc = pthread_barrier_wait(&start);
    if (rc && rc != PTHREAD_BARRIER_SERIAL_THREAD) abort();
    for (int base = 0; base < Count; base += Batch) {
        FlGroup *group = fl_group_new();
        if (!group) abort();
        for (int i = base; i < base + Batch; i++) {
            jobs[i].submitted = now();
            if (!fl_group_start(group, compute, &jobs[i])) abort();
        }
        if (!fl_group_join(group)) abort();
    }
}

static int compare(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return (x > y) - (x < y);
}

static uint64_t p95(Job *jobs, const uint32_t *expected) {
    uint64_t delays[Count];
    for (int i = 0; i < Count; i++) {
        if (jobs[i].result != expected[i]) abort();
        delays[i] = jobs[i].delay;
    }
    qsort(delays, Count, sizeof *delays, compare);
    return delays[(Count * 95 + 99) / 100 - 1];
}

int main(void) {
    int workers = fl_workers();
    if (pthread_barrier_init(&start, NULL, 2)) abort();
    uint32_t expected[2][Count];
    for (int w = 0; w < 2; w++) {
        for (int i = 0; i < Count; i++)
            expected[w][i] = mix(i + 1, w && i % 8 == 0 ? 8192 : 64);
    }
    // Alternate the two workloads and discard one warm-up of each.
    for (int run = 0; run < 42; run++) {
        int w = run % 2;
        for (int i = 0; i < Count; i++) {
            external[i] = internal[i] = (Job){ .seed = i + 1, .steps = w && i % 8 == 0 ? 8192 : 64 };
        }
        FlGroup *parent = fl_group_new();
        uint64_t before = now();
        if (!parent || !fl_group_start(parent, submit, internal)) abort();
        submit(external);
        if (!fl_group_join(parent)) abort();
        uint64_t elapsed = now() - before;
        uint64_t inside = p95(internal, expected[w]), outside = p95(external, expected[w]);
        if (run >= 2) printf("%d,%s,%d,%" PRIu64 ",%" PRIu64 ",%" PRIu64 "\n",
                             workers, w ? "uneven" : "cheap", run / 2, elapsed, inside, outside);
    }
    pthread_barrier_destroy(&start);
}
