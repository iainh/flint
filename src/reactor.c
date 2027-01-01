#define _POSIX_C_SOURCE 200809L
#include "reactor.h"
#include <errno.h>
#include <limits.h>
#include <stdlib.h>
#ifdef _WIN32
#include <ws2tcpip.h>
#include <windows.h>
#ifdef _MSC_VER
#pragma comment(lib, "ws2_32.lib")
#endif
#else
#include <sys/eventfd.h>
#include <time.h>
#include <unistd.h>
#endif

typedef struct {
    FlSocket fd;
    uint32_t mask;
    uint64_t token;
    int64_t deadline;
    unsigned pos;
    int armed; // Windows: one-shot registration still pending
} Slot;

// A readiness report copied out of the poller. Token zero is the wake socket.
typedef struct {
    uint64_t token;
    uint32_t events;
} Ready;

#ifdef _WIN32
enum { Error = 1u << 3, ReadHangup = 0 };
#else
enum { Error = EPOLLERR | EPOLLHUP, ReadHangup = EPOLLRDHUP };
#endif

enum { Batch = 32, Millisecond = 1000000 };
struct FlLoop {
    FlSocket wake, wake_send; // the same eventfd on Linux
    unsigned count, timers;
    Slot *slots;
    unsigned *heap;
    Ready batch[Batch];
    int next, end, timer_last;
#ifdef _WIN32
    unsigned scan; // rotates so a busy low slot cannot starve the rest
#else
    int poll;
#endif
};

#ifdef _WIN32
// Winsock reports failures through WSAGetLastError. Map the codes callers
// distinguish onto errno so both platforms share one protocol.
static int socket_errno(void) {
    switch (WSAGetLastError()) {
    case WSAEWOULDBLOCK: return errno = EAGAIN;
    case WSAEINPROGRESS: return errno = EINPROGRESS;
    case WSAEINTR: return errno = EINTR;
    case WSAEINVAL: return errno = EINVAL;
    default: return errno = EIO;
    }
}

// WSAStartup is reference counted; sockets stay valid until process exit.
static BOOL CALLBACK start_winsock(PINIT_ONCE once, PVOID unused, PVOID *context) {
    (void)once;
    (void)unused;
    (void)context;
    WSADATA data;
    WSAStartup(MAKEWORD(2, 2), &data);
    return TRUE;
}

static void sockets_init(void) {
    static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
    InitOnceExecuteOnce(&once, start_winsock, NULL, NULL);
}

// Winsock has no eventfd or socketpair. Connect two loopback TCP sockets;
// any byte on the receiving end means FL_WAKE.
static int nonblocking(SOCKET s) {
    u_long on = 1;
    return ioctlsocket(s, FIONBIO, &on) ? -1 : 0;
}

static int wake_pair(FlLoop *l) {
    SOCKET listener = WSASocketW(AF_INET, SOCK_STREAM, IPPROTO_TCP, NULL, 0, WSA_FLAG_NO_HANDLE_INHERIT);
    if (listener == INVALID_SOCKET) return socket_errno(), -1;
    struct sockaddr_in addr = {.sin_family = AF_INET};
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    int size = sizeof addr, rc = -1;
    if (bind(listener, (struct sockaddr *)&addr, size) || listen(listener, 1) ||
        getsockname(listener, (struct sockaddr *)&addr, &size)) goto done;
    l->wake_send = WSASocketW(AF_INET, SOCK_STREAM, IPPROTO_TCP, NULL, 0, WSA_FLAG_NO_HANDLE_INHERIT);
    if (l->wake_send == INVALID_SOCKET || connect(l->wake_send, (struct sockaddr *)&addr, size)) goto done;
    l->wake = accept(listener, NULL, NULL);
    if (l->wake == INVALID_SOCKET) goto done;
    BOOL on = TRUE;
    setsockopt(l->wake_send, IPPROTO_TCP, TCP_NODELAY, (const char *)&on, sizeof on);
    rc = nonblocking(l->wake) || nonblocking(l->wake_send) ? -1 : 0;
done:
    if (rc) socket_errno();
    closesocket(listener);
    return rc;
}

void fl_wake(FlSocket wake) {
    // WSAEWOULDBLOCK means unread bytes already make the receiver readable.
    char one = 1;
    send(wake, &one, 1, 0);
}

static int drain_wake(FlLoop *l) {
    char buf[64];
    for (;;) {
        int n = recv(l->wake, buf, sizeof buf, 0);
        if (n > 0) continue;
        if (n < 0 && WSAGetLastError() == WSAEWOULDBLOCK) return 0;
        return n ? (socket_errno(), -1) : (errno = EPIPE, -1);
    }
}

// select() is level-triggered and stateless: every armed slot joins the
// sets, and a reported slot is disarmed to match EPOLLONESHOT. Failed
// nonblocking connects are reported through the exception set.
static int poll_batch(FlLoop *l, int timeout) {
    fd_set in, out, err;
    FD_ZERO(&in);
    FD_ZERO(&out);
    FD_ZERO(&err);
    FD_SET(l->wake, &in);
    for (unsigned i = 0; i < l->count; i++) {
        Slot *s = &l->slots[i];
        if (!s->mask || !s->armed) continue;
        if (s->mask & FL_IN) FD_SET(s->fd, &in);
        if (s->mask & FL_OUT) FD_SET(s->fd, &out);
        FD_SET(s->fd, &err);
    }
    struct timeval tv = {timeout / 1000, timeout % 1000 * 1000};
    int n = select(0, &in, &out, &err, timeout < 0 ? NULL : &tv);
    if (n < 0) return socket_errno(), -1;
    int end = 0;
    if (FD_ISSET(l->wake, &in)) l->batch[end++] = (Ready){0, FL_IN};
    for (unsigned k = 0; k < l->count && end < Batch; k++) {
        unsigned i = (l->scan + k) % l->count;
        Slot *s = &l->slots[i];
        if (!s->mask || !s->armed) continue;
        uint32_t events = (FD_ISSET(s->fd, &in) ? FL_IN : 0) | (FD_ISSET(s->fd, &out) ? FL_OUT : 0) |
            (FD_ISSET(s->fd, &err) ? Error : 0);
        if (!events) continue;
        s->armed = 0;
        l->batch[end++] = (Ready){s->token, events};
    }
    l->scan = l->count ? (l->scan + 1) % l->count : 0;
    return end;
}

static int unregister(FlLoop *l, Slot *s) {
    (void)l;
    s->armed = 0;
    return 0;
}

static int reregister(FlLoop *l, Slot *s, FlSocket fd, uint32_t events, uint64_t token) {
    (void)l;
    (void)fd;
    (void)events;
    (void)token;
    s->armed = 1;
    return 0;
}

int64_t fl_loop_now(void) {
    static LARGE_INTEGER frequency;
    LARGE_INTEGER now;
    if (!frequency.QuadPart) QueryPerformanceFrequency(&frequency);
    QueryPerformanceCounter(&now);
    int64_t f = frequency.QuadPart, t = now.QuadPart;
    return t / f * 1000000000 + t % f * 1000000000 / f;
}
#else
void fl_wake(FlSocket wake) {
    // eventfd(2): EAGAIN means the counter is already readable.
    uint64_t one = 1;
    while (write(wake, &one, sizeof one) < 0 && errno == EINTR) {}
}

static int drain_wake(FlLoop *l) {
    // eventfd(2): one non-semaphore read consumes the whole counter.
    eventfd_t value;
    while (eventfd_read(l->wake, &value)) {
        if (errno != EINTR) return -1;
    }
    return 0;
}

static int poll_batch(FlLoop *l, int timeout) {
    struct epoll_event batch[Batch];
    int n = epoll_wait(l->poll, batch, Batch, timeout);
    for (int i = 0; i < n; i++) l->batch[i] = (Ready){batch[i].data.u64, batch[i].events};
    return n;
}

static int unregister(FlLoop *l, Slot *s) {
    return epoll_ctl(l->poll, EPOLL_CTL_DEL, s->fd, NULL);
}

static int reregister(FlLoop *l, Slot *s, FlSocket fd, uint32_t events, uint64_t token) {
    struct epoll_event ev = {.events = events | EPOLLONESHOT, .data.u64 = token};
    if (events & EPOLLIN) ev.events |= EPOLLRDHUP;
    return epoll_ctl(l->poll, s->mask ? EPOLL_CTL_MOD : EPOLL_CTL_ADD, fd, &ev);
}

int64_t fl_loop_now(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts)) return -1;
    return (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}
#endif

void fl_loop_free(FlLoop *l) {
    if (!l) return;
#ifdef _WIN32
    if (l->wake_send != FL_NO_SOCKET) closesocket(l->wake_send);
#else
    if (l->poll >= 0) close(l->poll);
#endif
#ifdef _WIN32
    if (l->wake != FL_NO_SOCKET) closesocket(l->wake);
#else
    if (l->wake != FL_NO_SOCKET) close(l->wake);
#endif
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
    l->wake = l->wake_send = FL_NO_SOCKET;
#ifdef _WIN32
    sockets_init();
    if (wake_pair(l)) goto fail;
#else
    l->poll = epoll_create1(EPOLL_CLOEXEC);
    if (l->poll < 0) goto fail;
    l->wake = l->wake_send = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
    if (l->wake < 0) goto fail;
    struct epoll_event wake = {.events = EPOLLIN, .data.u64 = 0};
    if (epoll_ctl(l->poll, EPOLL_CTL_ADD, l->wake, &wake)) goto fail;
#endif
    l->slots = calloc(slots, sizeof *l->slots);
    l->heap = calloc(slots, sizeof *l->heap);
    if (!l->slots || !l->heap) goto fail;
    return l;
fail:
    fl_loop_free(l);
    return NULL;
}

FlSocket fl_loop_wake_fd(FlLoop *l) { return l->wake_send; }

int fl_loop_remove(FlLoop *l, unsigned i) {
    if (i >= l->count) return errno = EINVAL, -1;
    Slot *s = &l->slots[i];
    if (!s->mask) return 0;
    s->mask = 0;
    return unregister(l, s);
}

int fl_loop_arm(FlLoop *l, unsigned i, FlSocket fd, uint32_t events) {
    if (i >= l->count || fd == FL_NO_SOCKET || fd == l->wake || fd == l->wake_send || !events ||
        (events & ~(uint32_t)(FL_IN | FL_OUT)))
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
    if (reregister(l, s, fd, events, token)) {
        int saved = errno;
        fl_loop_remove(l, i);
        return errno = saved, -1;
    }
    s->token = token;
    s->fd = fd;
    s->mask = events;
    return 0;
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

// epoll_wait(2) and select() take an int of milliseconds. Round up without
// overflow, and let a longer wait come back early to recheck the clock.
static int wait_ms(int64_t left) {
    if (left <= 0) return 0;
    int64_t ms = left / Millisecond + (left % Millisecond != 0);
    return ms > INT_MAX ? INT_MAX : (int)ms;
}

int fl_loop_wait(FlLoop *l, FlEvent *out) {
    for (;;) {
        // Alternate due timers with I/O, even in the middle of a batch.
        // epoll_wait(2) and select() take milliseconds. Round up and recheck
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
                *out = (FlEvent){i, FL_TIMER};
                l->timer_last = 1;
                return 0;
            }
            timeout = wait_ms(left);
        }
        if (l->next == l->end) {
            int n = poll_batch(l, timeout);
            if (n < 0) {
                if (errno == EINTR) continue;
                return -1;
            }
            l->next = 0;
            l->end = n;
            if (!n) l->timer_last = 0;
            continue;
        }
        Ready ev = l->batch[l->next++];
        if (!ev.token) {
            if (drain_wake(l)) return -1;
            *out = (FlEvent){0, FL_WAKE};
            l->timer_last = 0;
            return 0;
        }
        unsigned i = ev.token % l->count;
        Slot *s = &l->slots[i];
        if (!s->mask || s->token != ev.token) continue;
        // epoll_ctl(2): ERR/HUP are implicit. Let both sides retry; a
        // peer half-close alone only completes the read interest.
        uint32_t ready = ev.events & s->mask;
        if (ev.events & Error) ready = s->mask;
        if (ev.events & ReadHangup) ready |= s->mask & FL_IN;
        uint32_t remaining = s->mask & ~ready;
        *out = (FlEvent){i, s->mask};
        l->timer_last = 0;
        if (!remaining) return fl_loop_remove(l, i);
        if (fl_loop_arm(l, i, s->fd, remaining)) return -1;
        if (!ready) continue;
        out->events = ready;
        return 0;
    }
}
