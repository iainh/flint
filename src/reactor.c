#define _POSIX_C_SOURCE 200809L
#include "reactor.h"
#include <errno.h>
#include <limits.h>
#include <stdlib.h>
#include <sys/eventfd.h>
#include <time.h>
#include <unistd.h>

typedef struct {
    int fd;
    uint32_t mask;
    uint64_t token;
    int64_t deadline;
    unsigned pos;
} Slot;

enum { Batch = 32, Millisecond = 1000000 };
struct FlLoop {
    int poll, wake;
    unsigned count, timers;
    Slot *slots;
    unsigned *heap;
    struct epoll_event batch[Batch];
    int next, end, timer_last;
};

void fl_loop_free(FlLoop *l) {
    if (!l) return;
    if (l->poll >= 0) close(l->poll);
    if (l->wake >= 0) close(l->wake);
    free(l->heap);
    free(l->slots);
    free(l);
}

FlLoop *fl_loop_new(unsigned slots) {
    if (!slots) {
        errno = EINVAL;
        return NULL;
    }
    FlLoop *l = calloc(1, sizeof *l);
    if (!l) return NULL;
    l->count = slots;
    l->wake = -1;
    l->poll = epoll_create1(EPOLL_CLOEXEC);
    if (l->poll < 0) goto fail;
    l->wake = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
    if (l->wake < 0) goto fail;
    struct epoll_event wake = { .events = EPOLLIN, .data.u64 = 0 };
    if (epoll_ctl(l->poll, EPOLL_CTL_ADD, l->wake, &wake)) goto fail;
    l->slots = calloc(slots, sizeof *l->slots);
    l->heap = calloc(slots, sizeof *l->heap);
    if (!l->slots || !l->heap) goto fail;
    return l;
fail:
    fl_loop_free(l);
    return NULL;
}

int fl_loop_wake_fd(FlLoop *l) { return l->wake; }

int fl_loop_remove(FlLoop *l, unsigned i) {
    if (i >= l->count) return errno = EINVAL, -1;
    Slot *s = &l->slots[i];
    if (!s->mask) return 0;
    s->mask = 0;
    return epoll_ctl(l->poll, EPOLL_CTL_DEL, s->fd, NULL);
}

int fl_loop_arm(FlLoop *l, unsigned i, int fd, uint32_t events) {
    if (i >= l->count || fd < 0 || !events || (events & ~(EPOLLIN | EPOLLOUT)))
        return errno = EINVAL, -1;
    Slot *s = &l->slots[i];
    if (s->mask && s->fd != fd) return errno = EBUSY, -1;

    // DESIGN §18, epoll(7) / Event cache: a DEL or MOD can't recall a
    // copied event. Encode generation * count + index, reserving zero for wake.
    uint64_t token = s->token ? s->token : i;
    if (token > UINT64_MAX - l->count) {
        fl_loop_remove(l, i);
        return errno = EOVERFLOW, -1;
    }
    token += l->count;
    struct epoll_event ev = { .events = events | EPOLLONESHOT, .data.u64 = token };
    if (events & EPOLLIN) ev.events |= EPOLLRDHUP;
    int op = s->mask ? EPOLL_CTL_MOD : EPOLL_CTL_ADD;
    if (epoll_ctl(l->poll, op, fd, &ev)) {
        int saved = errno;
        fl_loop_remove(l, i);
        return errno = saved, -1;
    }
    s->token = token;
    s->fd = fd;
    s->mask = events;
    return 0;
}

int64_t fl_loop_now(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts)) return -1;
    return (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}

// Indexed min-heap (DESIGN §18). A zero deadline means absent. Moving the
// last entry into a cancelled timer's place can require either sift direction.
int fl_loop_timer_at(FlLoop *l, unsigned i, int64_t deadline) {
    if (i >= l->count || deadline < 0) return errno = EINVAL, -1;
    Slot *s = &l->slots[i];
    unsigned p = s->pos, *h = l->heap;
    if (!deadline) {
        if (!s->deadline) return 0;
        s->deadline = 0;
        if (p == --l->timers) return 0;
        i = h[l->timers];
        s = &l->slots[i];
    } else {
        if (!s->deadline) p = l->timers++;
        s->deadline = deadline;
    }
    while (p) {
        unsigned parent = (p - 1) / 2;
        if (l->slots[h[parent]].deadline <= s->deadline) break;
        h[p] = h[parent];
        l->slots[h[p]].pos = p;
        p = parent;
    }
    while (p < l->timers / 2) {
        unsigned c = 2 * p + 1;
        if (c + 1 < l->timers && l->slots[h[c + 1]].deadline < l->slots[h[c]].deadline) c++;
        if (s->deadline <= l->slots[h[c]].deadline) break;
        h[p] = h[c];
        l->slots[h[p]].pos = p;
        p = c;
    }
    h[p] = i;
    s->pos = p;
    return 0;
}

int fl_loop_timer(FlLoop *l, unsigned i, int delay_ms) {
    if (i >= l->count || delay_ms < -1) return errno = EINVAL, -1;
    if (delay_ms < 0) return fl_loop_timer_at(l, i, 0);
    int64_t now = fl_loop_now();
    if (now < 0) return -1;
    // An int delay in nanoseconds fits easily; only the sum can overflow.
    int64_t delay = (int64_t)delay_ms * Millisecond;
    return fl_loop_timer_at(l, i, now > INT64_MAX - delay ? INT64_MAX : now + delay + !(now + delay));
}

// epoll_wait(2) takes an int of milliseconds. Round up without overflow,
// and let a longer wait come back early to recheck the clock.
static int wait_ms(int64_t left) {
    if (left <= 0) return 0;
    int64_t ms = left / Millisecond + (left % Millisecond != 0);
    return ms > INT_MAX ? INT_MAX : (int)ms;
}

int fl_loop_wait(FlLoop *l, FlEvent *out) {
    for (;;) {
        // Alternate due timers with I/O, even in the middle of a batch.
        // epoll_wait(2) uses monotonic milliseconds. Round up and recheck
        // after interrupts, stale batches and timeout expiry.
        int timeout = -1;
        if (l->timers) {
            unsigned i = l->heap[0];
            int64_t now = fl_loop_now();
            if (now < 0) return -1;
            // Both are non-negative, so the difference cannot overflow.
            int64_t left = l->slots[i].deadline - now;
            if (left <= 0 && !l->timer_last) {
                fl_loop_timer_at(l, i, 0);
                *out = (FlEvent){ i, FL_TIMER };
                l->timer_last = 1;
                return 0;
            }
            timeout = wait_ms(left);
        }
        if (l->next == l->end) {
            int n = epoll_wait(l->poll, l->batch, Batch, timeout);
            if (n < 0) {
                if (errno == EINTR) continue;
                return -1;
            }
            l->next = 0;
            l->end = n;
            if (!n) l->timer_last = 0;
            continue;
        }
        struct epoll_event ev = l->batch[l->next++];
        if (!ev.data.u64) {
            // eventfd(2): one non-semaphore read consumes the whole counter.
            eventfd_t value;
            while (eventfd_read(l->wake, &value)) {
                if (errno != EINTR) return -1;
            }
            *out = (FlEvent){ 0, FL_WAKE };
            l->timer_last = 0;
            return 0;
        }
        unsigned i = ev.data.u64 % l->count;
        Slot *s = &l->slots[i];
        if (!s->mask || s->token != ev.data.u64) continue;
        // epoll_ctl(2): ERR/HUP are implicit. Let both sides retry; a
        // peer half-close alone only completes the read interest.
        uint32_t ready = ev.events & s->mask;
        if (ev.events & (EPOLLERR | EPOLLHUP)) ready = s->mask;
        if (ev.events & EPOLLRDHUP) ready |= s->mask & EPOLLIN;
        uint32_t remaining = s->mask & ~ready;
        *out = (FlEvent){ i, s->mask };
        l->timer_last = 0;
        if (!remaining) return fl_loop_remove(l, i);
        if (fl_loop_arm(l, i, s->fd, remaining)) return -1;
        if (!ready) continue;
        out->events = ready;
        return 0;
    }
}
