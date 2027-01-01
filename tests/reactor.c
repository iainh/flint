// cc -std=c11 -pthread tests/reactor.c src/reactor.c -o test-reactor
// Windows runs the wake and timer cases against the select() poller:
// clang --target=x86_64-pc-windows-msvc tests/reactor.c src/reactor.c -lws2_32
#define _POSIX_C_SOURCE 200809L
#include "../src/reactor.h"
#include <limits.h>
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <errno.h>
#ifndef _WIN32
#include <sys/eventfd.h>
#include <sys/socket.h>
#include <time.h>
#endif
#include "compat.h"

static FlLoop *loop;
static FlSocket wake;

static void expect(unsigned slot, uint32_t events) {
    FlEvent ev;
    assert(!fl_loop_wait(loop, &ev));
    assert(ev.events == events && (events == FL_WAKE || ev.slot == slot));
}

static PAL_THREAD_FN(notify) {
    (void)arg;
    fl_wake(wake);
    return PAL_THREAD_RETURN;
}

#ifndef _WIN32

static void partial_read(void) {
    int p[2];
    char byte;
    assert(!socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, p));
    assert(!fl_loop_arm(loop, 0, p[0], EPOLLIN | EPOLLOUT));
    expect(0, EPOLLOUT);
    assert(write(p[1], "ab", 2) == 2);
    expect(0, EPOLLIN);
    assert(read(p[0], &byte, 1) == 1 && byte == 'a');
    assert(!eventfd_write(wake, 1));
    assert(!eventfd_write(wake, 1));
    expect(0, FL_WAKE);
    eventfd_t value;
    assert(eventfd_read(wake, &value) == -1 && errno == EAGAIN);
    assert(!fl_loop_arm(loop, 0, p[0], EPOLLIN));
    expect(0, EPOLLIN);
    assert(read(p[0], &byte, 1) == 1 && byte == 'b');

    // DESIGN §18: a half-close wakes the reader, not a blocked writer.
    char buf[4096] = {0};
    while (write(p[0], buf, sizeof buf) > 0) {}
    assert(errno == EAGAIN);
    assert(!fl_loop_arm(loop, 0, p[0], EPOLLIN | EPOLLOUT));
    assert(!shutdown(p[1], SHUT_WR));
    expect(0, EPOLLIN);
    while (read(p[1], buf, sizeof buf) > 0) {}
    assert(errno == EAGAIN);
    expect(0, EPOLLOUT);
    assert(!fl_loop_arm(loop, 0, p[0], EPOLLIN | EPOLLOUT));
    close(p[1]);
    expect(0, EPOLLIN | EPOLLOUT);
    close(p[0]);
}

// DESIGN §18: make two descriptors ready before polling. Whichever comes
// second has a saved read event. Replace its waiter before consuming it.
static void stale(int reuse) {
    int p[2][2];
    for (unsigned i = 0; i < 2; i++) {
        assert(!socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, p[i]));
        assert(!fl_loop_arm(loop, i, p[i][0], EPOLLIN));
        assert(write(p[i][1], "x", 1) == 1);
    }
    FlEvent first;
    assert(!fl_loop_wait(loop, &first) && first.events == EPOLLIN && first.slot < 2);
    unsigned i = 1 - first.slot;
    int fd = p[i][0];
    if (reuse) {
        assert(!fl_loop_remove(loop, i));
        close(fd);
        assert(dup2(p[first.slot][0], fd) == fd);
    }
    char byte;
    assert(read(fd, &byte, 1) == 1 && byte == 'x');
    assert(!fl_loop_arm(loop, i, fd, EPOLLIN | EPOLLOUT));
    expect(i, EPOLLOUT);
    assert(write(p[reuse ? first.slot : i][1], "y", 1) == 1);
    expect(i, EPOLLIN);
    assert(read(fd, &byte, 1) == 1 && byte == 'y');
    for (int j = 0; j < 2; j++) {
        close(p[j][0]);
        close(p[j][1]);
    }
}

#endif

static void timers(void) {
    assert(!fl_loop_timer(loop, 0, 0));
    assert(!fl_loop_timer(loop, 1, 0));
    assert(!fl_loop_timer(loop, 2, 10000));
    assert(!fl_loop_timer(loop, 0, 20000));
    assert(!fl_loop_timer(loop, 1, -1));
    int64_t start = fl_loop_now();
    assert(!fl_loop_timer(loop, 2, 5));
    assert(!fl_loop_remove(loop, 2));
    expect(2, FL_TIMER);
    assert(fl_loop_now() - start >= 5000000);
    assert(!fl_loop_timer(loop, 0, -1));
#ifndef _WIN32

    int p[2];
    assert(!socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, p));
    // Keep both sources ready throughout. Neither can starve the other.
    assert(!fl_loop_arm(loop, 1, p[0], EPOLLOUT));
    for (int i = 0; i < 64; i++) {
        assert(!fl_loop_timer(loop, 1, 0));
        expect(1, EPOLLOUT);
        assert(!fl_loop_arm(loop, 1, p[0], EPOLLOUT));
        expect(1, FL_TIMER);
    }
    assert(!fl_loop_remove(loop, 1));
    close(p[0]);
    close(p[1]);
#endif
}

// Deadlines past INT_MAX ms, or near INT64_MAX ns, must neither fire early
// nor overflow the epoll timeout. A wake still returns promptly.
static void far_timers(void) {
    int64_t now = fl_loop_now();
    assert(now > 0);
    assert(fl_loop_timer_at(loop, 0, -1) == -1 && errno == EINVAL);
    pal_thread worker;
    // Alone in the heap, a deadline near INT64_MAX sets the epoll timeout.
    assert(!fl_loop_timer_at(loop, 2, INT64_MAX - 1));
    assert(!pal_thread_start(&worker, notify, NULL));
    expect(0, FL_WAKE);
    assert(!pal_thread_join(worker));
    assert(!fl_loop_timer_at(loop, 0, now + ((int64_t)INT_MAX + 1000) * 1000000));
    assert(!fl_loop_timer_at(loop, 1, INT64_MAX));
    assert(!fl_loop_timer(loop, 2, INT_MAX));
    assert(!pal_thread_start(&worker, notify, NULL));
    expect(0, FL_WAKE);
    assert(!pal_thread_join(worker));
    // Replacing the earliest deadline reorders the heap; a near one wins.
    assert(!fl_loop_timer_at(loop, 1, fl_loop_now() + 2000000));
    expect(1, FL_TIMER);
    for (unsigned i = 0; i < 3; i++) assert(!fl_loop_timer_at(loop, i, 0));
    fl_wake(wake);
    expect(0, FL_WAKE);
}

int main(void) {
    alarm(10);
    loop = fl_loop_new(3);
    assert(loop);
    wake = fl_loop_wake_fd(loop);
    assert(fl_loop_arm(loop, 3, wake, FL_IN) == -1);
    assert(fl_loop_timer(loop, 0, -2) == -1);
    pal_thread worker;
    assert(!pal_thread_start(&worker, notify, NULL));
    expect(0, FL_WAKE);
    assert(!pal_thread_join(worker));
#ifndef _WIN32
    partial_read();
    stale(0);
    stale(1);
#endif
    timers();
    far_timers();
    fl_loop_free(loop);
}
