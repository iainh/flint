#ifndef FLINT_TIMER_SERVICE_H
#define FLINT_TIMER_SERVICE_H

#include <stdint.h>

// DESIGN §17: one poller thread, started on demand, fires deadlines for
// every worker. Submitters queue under a mutex and wake it through the
// shared reactor's eventfd (src/reactor.c). Only that thread runs fire.
typedef struct FlTimer FlTimer;

// The absolute CLOCK_MONOTONIC deadline ms milliseconds from now. Returns
// -1 for a negative ms and INT64_MAX when the sum would overflow.
int64_t fl_task_timer_deadline(int64_t ms);

// Call fire(ctx) once at deadline_ns unless cancelled first. NULL means the
// service could not start or allocate; nothing will fire.
FlTimer *fl_task_timer_start(int64_t deadline_ns, void (*fire)(void *), void *ctx);

// Retire a timer and free it. On return fire is not running and never will.
// A timer whose fire has begun is waited for. Returns 1 if fire ran.
int fl_task_timer_cancel(FlTimer *timer);

#endif
