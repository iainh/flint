#ifndef FLINT_POOL_H
#define FLINT_POOL_H

#include <stdint.h>

typedef struct FlGroup FlGroup;

// Process-wide CPU permits. Set FLINT_WORKERS before the first pool call.
int fl_workers(void);

// Only the owner starts, waits and joins. Join every nested group before
// returning from its enclosing callback. Creation returns NULL on failure.
FlGroup *fl_group_new(void);

// 1 admits a child; 0 publishes nothing and cancels the group. The owner
// keeps contexts stable through join and disposes them even on
// refusal. Cancellation can skip queued callbacks. Claimed callbacks run
// through cleanup and can poll for cancellation (including from ancestors).
int fl_group_start(FlGroup *group, void (*run)(void *), void *ctx);
// A private actor group holds a single reusable job. Reserve before sharing
// the mailbox. Any sender can publish a turn. The last turn must retire
// the job, even during cancellation, before the scope's join can finish.
int fl_group_reserve(FlGroup *group, void (*run)(void *), void *ctx);
void fl_group_publish(FlGroup *group);
// Called only by the last turn, before non-suspending mandatory cleanup.
void fl_group_retire(void);
void fl_group_cancel(FlGroup *group);
int fl_group_cancelled(FlGroup *group);
// Whether the job running on this thread, if any, has been cancelled.
int fl_group_current_cancelled(void);
// Follow logical parents, not unrelated jobs helping on this stack.
int fl_group_inside(FlGroup *group);
// Cancel one admitted child, found by its ctx, and everything it started,
// without cancelling its siblings. A finished child is left alone.
void fl_group_cancel_child(FlGroup *group, void *ctx);
// Let other work run: a job lends its permit to resuming threads, and to a
// ready job on another thread. Past FLINT_MAX_WAIT_THREADS extra threads,
// one ready job runs on this stack instead. Anything else yields the CPU.
void fl_group_yield(void);
// DESIGN §17: a group may carry a CLOCK_MONOTONIC deadline, set before its
// first start. The current job inherits the earliest one among its
// ancestors; 0 means none.
void fl_group_set_deadline(FlGroup *group, int64_t deadline_ns);
int64_t fl_group_current_deadline(void);
void fl_group_expire_deadlines(int64_t now);

// Wait for one admitted child to finish or be skipped. Only children waited
// on individually need unique ctx values. Admission stays open unless
// cancelled. Check cancellation before reading a result slot.
void fl_group_wait(FlGroup *group, void *ctx);

// Close admission, drain all children and free the group. 0 means cancelled.
int fl_group_join(FlGroup *group);

// Like fl_group_join, but tell local from outer cancellation. DESIGN §17:
// cancellation from an ancestor wins even when a local failure came first.
enum { FL_GROUP_OK, FL_GROUP_CANCELLED, FL_GROUP_OUTER_CANCELLED };
int fl_group_join_status(FlGroup *group);

// DESIGN §18: call before a thread parks outside the pool, for example on
// a channel. On a pool job, 2 lends this worker's CPU permit and keeps
// width + 1 other threads able to run ready jobs, spawning up to
// FLINT_MAX_WAIT_THREADS (default 64) replacements; 0 means
// WaitCapacityFull and changes nothing. Any other thread gets 1: it holds
// no permit and cannot be cancelled.
int fl_group_park_begin(void);
// After waking from a park_begin that returned 2: reacquire a permit in
// the same arrival order as a returning join.
void fl_group_park_end(void);

#endif
