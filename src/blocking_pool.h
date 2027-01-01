#ifndef FLINT_BLOCKING_POOL_H
#define FLINT_BLOCKING_POOL_H
#include <stddef.h>

// DESIGN §18: a bounded pool of threads for calls that block in C, kept
// apart from the CPU workers in pool.c. FLINT_BLOCKING_THREADS caps its
// threads (default 16) and FLINT_BLOCKING_JOBS caps admitted jobs, queued
// or running (default 64). The caller owns each job record, so admission
// already holds the completion slot.
typedef struct FlBlockingJob FlBlockingJob;
struct FlBlockingJob {
    void (*run)(void *);
    void *ctx;
    FlBlockingJob *next;
    int done;
    size_t capture_bytes;
};

// 1 admits the job. 0 refuses it before anything runs: the caller still
// owns ctx and releases it on its own thread.
int fl_task_blocking_submit(FlBlockingJob *job);

// Wait for an admitted job. A CPU worker lends its permit while waiting and
// reclaims one before returning, so other Flint work can use it meanwhile.
void fl_task_blocking_wait(FlBlockingJob *job);

#endif
