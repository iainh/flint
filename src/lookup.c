#define _GNU_SOURCE
#include "rt.h"
#include "pool.h"
#include "loopback.h"
#include "owner.h"
#include "reactor.h"
#include <endian.h>
#include <errno.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

// DESIGN §18: progress lives in operation records, not one native stack per
// socket. Only the driver touches descriptors and advances protocol state.
enum { Limit = 64, Listener = Limit * 2, Timeout, Cancel, Slots };
typedef struct {
    int fd;
    enum { Connecting, Sending, Reading, Receiving, Waiting, Replying, Done } state;
    FlFrame frame;
} Peer;

typedef struct {
    unsigned server;
    Word key, id, callback;
    int wake;
    atomic_int ready;
} Request;

typedef struct {
    FlLoop *loop;
    FlOwner *held, *regular;
    FlGroup *cpu;
    Peer peers[Listener + 1];
    Request requests[Limit];
    unsigned count, accepted, received, finished, next;
    int held_index, timer_set, released;
    Word cancelled_at, elapsed, deferred;
} Exchange;

static Word now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (Word)t.tv_sec * 1000000000 + t.tv_nsec;
}

extern Word fl_invoke_map(Word callback, Word item);

static void convert(void *ctx) {
    Request *r = ctx;
    r->id = fl_invoke_map(fl_copy(r->callback), r->key);
    // eventfd coalesces notifications. The flag publishes this particular
    // result even if the driver woke for a different socket or owner.
    atomic_store(&r->ready, 1);
    uint64_t one = 1;
    while (write(r->wake, &one, sizeof one) < 0 && errno == EINTR) {}
}

static int receive_request(Exchange *x, unsigned slot) {
    Peer *p = &x->peers[slot];
    unsigned token = p->frame.data[0];
    if (p->frame.len != 9 || token >= x->count) return -1;
    Request *r = &x->requests[token];
    uint64_t key;
    memcpy(&key, p->frame.data + 1, sizeof key);
    if (r->server) return -1;
    r->key = (Word)be64toh(key);
    r->server = slot;
    p->state = Waiting;
    if (++x->received != x->count) return 0;
    // Wait for every request before choosing the barrier participant. TCP
    // accept order and readiness order need not match client input order.
    return fl_group_start(x->cpu, convert, &x->requests[x->held_index]) ? 0 : -1;
}

static int socket_ready(Exchange *x, unsigned slot) {
    Peer *p = &x->peers[slot];
    if (slot == Listener) {
        while (x->accepted < x->count) {
            int fd = fl_accept(p->fd);
            if (fd < 0) {
                if (errno == EINTR) continue;
                if (errno != EAGAIN) return -1;
                return fl_loop_arm(x->loop, slot, p->fd, EPOLLIN);
            }
            unsigned server = Limit + x->accepted++;
            x->peers[server] = (Peer){.fd = fd, .state = Receiving};
            if (fl_loop_arm(x->loop, server, fd, EPOLLIN)) return -1;
        }
        return 0;
    }
    if (p->state == Connecting) {
        int err;
        socklen_t len = sizeof err;
        if (getsockopt(p->fd, SOL_SOCKET, SO_ERROR, &err, &len) || err) return -1;
        p->state = Sending;
    }
    if (p->state == Sending || p->state == Replying) {
        int rc = fl_frame_send(p->fd, &p->frame);
        if (rc < 0) return -1;
        if (!rc) return fl_loop_arm(x->loop, slot, p->fd, EPOLLOUT);
        if (p->state == Replying) {
            p->state = Done;
            return 0;
        }
        p->frame = (FlFrame){0};
        p->state = Reading;
    }
    if (p->state != Reading && p->state != Receiving) return -1;
    int rc = fl_frame_recv(p->fd, &p->frame);
    if (rc < 0) return -1;
    if (!rc) return fl_loop_arm(x->loop, slot, p->fd, EPOLLIN);
    if (p->state == Receiving) return receive_request(x, slot);
    int held = (int)slot == x->held_index;
    if (!p->frame.len || p->frame.data[0] != held || (held && !x->released)) return -1;
    p->state = Done;
    x->finished++;
    return 0;
}

static int reply(Exchange *x, FlReply result, int held) {
    if (result.token >= x->count || result.status != held ||
        (held && (!x->released || fl_owner_live(x->held))) || (!held && !result.text)) {
        free(result.text);
        return -1;
    }
    if (held) x->elapsed = now_ns() - x->cancelled_at;
    unsigned slot = x->requests[result.token].server;
    Peer *p = &x->peers[slot];
    size_t len = held ? 0 : strlen(result.text);
    if (p->state != Waiting || len >= sizeof p->frame.data) {
        free(result.text);
        return -1;
    }
    p->frame = (FlFrame){.len = len + 1};
    p->frame.data[0] = held;
    if (!held) memcpy(p->frame.data + 1, result.text, len);
    free(result.text);
    p->state = Replying;
    return socket_ready(x, slot);
}

static int advance(Exchange *x) {
    Request *first = &x->requests[x->held_index];
    if (atomic_exchange(&first->ready, 0) &&
        fl_owner_submit(x->held, x->held_index, first->id, 1) != 1) return -1;
    if (!x->timer_set && fl_owner_entered(x->held)) {
        x->timer_set = 1;
        return fl_loop_timer(x->loop, Cancel, 1);
    }
    FlReply result;
    // A missing row or failed prepare may finish without entering gate().
    // Report it now instead of waiting for a timer that cannot be armed.
    if (fl_owner_take(x->held, &result) && reply(x, result, 1)) return -1;
    if (!x->cancelled_at) return 0;

    // Start the burst together. Even a very fast database must encounter
    // backpressure: the first unread completion still owns the only slot.
    if (!x->next) for (unsigned i = 0; i < x->count; i++)
        if ((int)i != x->held_index && !atomic_load(&x->requests[i].ready)) return 0;

    // DESIGN §18: the queue includes completions. On refusal keep the
    // request here, collect a reserved reply, then retry without blocking.
    for (;;) {
        while (x->next < x->count) {
            unsigned i = x->next;
            if ((int)i != x->held_index) {
                Request *r = &x->requests[i];
                int rc = fl_owner_submit(x->regular, i, r->id, 0);
                if (rc < 0) return -1;
                if (!rc) { x->deferred++; break; }
            }
            x->next++;
        }
        if (!fl_owner_take(x->regular, &result)) break;
        if (reply(x, result, 0)) return -1;
    }
    // A cancellation request is not a completion. Keep the first statement
    // live until the other clients have actually received their replies.
    if (!x->released && x->finished == x->count - 1) {
        if (fl_owner_live(x->held) != 1) return -1;
        x->released = 1;
        fl_owner_release(x->held);
    }
    return 0;
}

static int serve(Exchange *x) {
    uint16_t port;
    int fd = x->peers[Listener].fd = fl_listen(&port);
    if (fd < 0 || fl_loop_arm(x->loop, Listener, fd, EPOLLIN) || fl_loop_timer(x->loop, Timeout, 10000)) return -1;
    for (unsigned i = 0; i < x->count; i++) {
        Peer *p = &x->peers[i];
        p->fd = fl_connect(port);
        if (p->fd < 0 || fl_loop_arm(x->loop, i, p->fd, EPOLLOUT)) return -1;
        p->frame.len = 9;
        p->frame.data[0] = i;
        uint64_t key = htobe64((uint64_t)x->requests[i].key);
        memcpy(p->frame.data + 1, &key, sizeof key);
    }
    while (x->finished < x->count) {
        FlEvent event;
        if (fl_loop_wait(x->loop, &event)) return -1;
        if (event.events == FL_TIMER) {
            if (event.slot != Cancel) return -1;
            x->cancelled_at = now_ns();
            fl_owner_cancel(x->held, x->held_index);
            // All remaining CPU work starts *after* entry into sqlite3_step.
            // With one permit this cannot progress if C kept the permit.
            for (unsigned i = 0; i < x->count; i++)
                if ((int)i != x->held_index && !fl_group_start(x->cpu, convert, &x->requests[i])) return -1;
        } else if (event.events != FL_WAKE && socket_ready(x, event.slot)) return -1;
        if (advance(x)) return -1;
    }
    return 0;
}

Word fl_lookup_exchange(Word items, Word index, Word callback) {
    Exchange *x = calloc(1, sizeof *x);
    Word report = 0;
    if (!x) goto done;
    for (unsigned i = 0; i <= Listener; i++) x->peers[i].fd = -1;
    while (fl_tag(items)) {
        if (x->count == Limit) goto done;
        Request *r = &x->requests[x->count++];
        r->key = fl_field(items, 0);
        r->callback = callback;
        atomic_init(&r->ready, 0);
        Word tail = fl_field(items, 1);
        fl_drop(items);
        items = tail;
    }
    if (index < 0 || index >= x->count) goto done;
    x->held_index = (int)index;
    x->loop = fl_loop_new(Slots);
    if (!x->loop) goto done;
    int wake = fl_loop_wake_fd(x->loop);
    for (unsigned i = 0; i < x->count; i++) x->requests[i].wake = wake;
    x->held = fl_owner_new(wake, 1);
    x->regular = fl_owner_new(wake, 1);
    x->cpu = fl_group_new();
    if (!x->held || !x->regular || !x->cpu || serve(x)) goto done;
    Word replies = fl_make(0, 0, 0, NULL);
    for (unsigned i = x->count; i-- > 0;) {
        FlFrame *f = &x->peers[i].frame;
        Word item = f->data[0] ? fl_make(1, 0, 0, NULL) :
            fl_make(0, 1, 1, (Word[]){fl_literal((char *)f->data + 1, f->len - 1)});
        // Unlike List(Int), every cell owns both the reply and the tail.
        replies = fl_make(1, 2, 3, (Word[]){item, replies});
    }
    Word live = fl_owner_live(x->held) + fl_owner_live(x->regular);
    report = fl_make(0, 4, 1, (Word[]){replies, live, x->deferred, x->elapsed});
done:
    if (x) {
        // The wake descriptor and callback must outlive every producer,
        // including a late notification during error unwinding.
        if (x->cpu) {
            if (!report) fl_group_cancel(x->cpu);
            fl_group_join(x->cpu);
        }
        if (x->held) fl_owner_free(x->held);
        if (x->regular) fl_owner_free(x->regular);
        if (x->loop) fl_loop_free(x->loop);
        for (unsigned i = 0; i <= Listener; i++) if (x->peers[i].fd >= 0) close(x->peers[i].fd);
        free(x);
    }
    fl_drop(items);
    fl_drop(callback);
    return fl_make(!report, 1, report != 0, &report);
}
