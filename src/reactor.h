#ifndef FLINT_REACTOR_H
#define FLINT_REACTOR_H

// src/reactor.c is the runtime's shared poller, linked with the task
// runtime: epoll on Linux, Winsock select() on Windows. Projects that drive
// their own loop, such as examples/lookup, declare this interface and link
// against that one copy.

#include <stdint.h>
#ifdef _WIN32
// select() takes a fixed-size fd_set: 64 sockets by default. Define the
// size before any Winsock header, in every unit that includes this one.
#ifndef FD_SETSIZE
#define FD_SETSIZE 512
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
typedef SOCKET FlSocket;
#define FL_NO_SOCKET INVALID_SOCKET
enum { FL_IN = 1u << 0, FL_OUT = 1u << 2 };
#else
#include <sys/epoll.h>
typedef int FlSocket;
#define FL_NO_SOCKET (-1)
enum { FL_IN = EPOLLIN, FL_OUT = EPOLLOUT };
#endif

typedef struct FlLoop FlLoop;
typedef struct {
    unsigned slot;
    uint32_t events;
} FlEvent;

enum { FL_WAKE = 1u << 24, FL_TIMER = 1u << 25 };

// One poller owns the loop. Workers may signal the borrowed wake socket
// with fl_wake until joined: a nonblocking eventfd on Linux, the sending
// end of a loopback socket pair on Windows. The poller drains it on FL_WAKE.
FlLoop *fl_loop_new(unsigned slots);
void fl_loop_free(FlLoop *loop);
FlSocket fl_loop_wake_fd(FlLoop *loop);
void fl_wake(FlSocket wake);

// Replace the full FL_IN/FL_OUT mask for a nonblocking socket. Each
// delivered direction disarms independently. Remove before closing the fd
// or changing sockets. Removal leaves the slot's timer untouched.
int fl_loop_arm(FlLoop *loop, unsigned slot, FlSocket fd, uint32_t events);
int fl_loop_remove(FlLoop *loop, unsigned slot);
int fl_loop_timer(FlLoop *loop, unsigned slot, int delay_ms); // -1 cancels
// Fire at an absolute monotonic deadline in nanoseconds; 0 cancels.
// Any positive deadline works, up to INT64_MAX, without overflow.
int fl_loop_timer_at(FlLoop *loop, unsigned slot, int64_t deadline_ns);
// The monotonic clock in nanoseconds, or -1 with errno set.
int64_t fl_loop_now(void);

// Block for ready directions, FL_TIMER or FL_WAKE (slot ignored). Like
// arm/remove/timer, returns 0 or -1 with errno set. On automatic rearm
// failure the registration is retired and out identifies all affected waits.
int fl_loop_wait(FlLoop *loop, FlEvent *out);

#endif
