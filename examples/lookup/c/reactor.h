#ifndef LOOKUP_C_REACTOR_H
#define LOOKUP_C_REACTOR_H

// The task runtime links the shared poller (src/reactor.c in the Flint
// repository) into every program that imports flint/task. This copy of its
// header lets the lookup driver use it. tests/lookup.py keeps them equal.

#include <stdint.h>
#include <sys/epoll.h>

typedef struct FlLoop FlLoop;
typedef struct {
    unsigned slot;
    uint32_t events;
} FlEvent;

enum { FL_WAKE = 1u << 24, FL_TIMER = 1u << 25 };

// One poller owns the loop. Workers may write a uint64_t to the borrowed
// nonblocking eventfd until joined. The poller drains it on FL_WAKE.
FlLoop *fl_loop_new(unsigned slots);
void fl_loop_free(FlLoop *loop);
int fl_loop_wake_fd(FlLoop *loop);

// Replace the full EPOLLIN/EPOLLOUT mask for a nonblocking socket. Each
// delivered direction disarms independently. Remove before closing the fd
// or changing sockets. Removal leaves the slot's timer untouched.
int fl_loop_arm(FlLoop *loop, unsigned slot, int fd, uint32_t events);
int fl_loop_remove(FlLoop *loop, unsigned slot);
int fl_loop_timer(FlLoop *loop, unsigned slot, int delay_ms); // -1 cancels
// Fire at an absolute CLOCK_MONOTONIC deadline in nanoseconds; 0 cancels.
// Any positive deadline works, up to INT64_MAX, without overflow.
int fl_loop_timer_at(FlLoop *loop, unsigned slot, int64_t deadline_ns);
// CLOCK_MONOTONIC in nanoseconds, or -1 with errno set.
int64_t fl_loop_now(void);

// Block for ready directions, FL_TIMER or FL_WAKE (slot ignored). Like
// arm/remove/timer, returns 0 or -1 with errno set. On automatic rearm
// failure the registration is retired and out identifies all affected waits.
int fl_loop_wait(FlLoop *loop, FlEvent *out);

#endif
