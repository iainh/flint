#define _GNU_SOURCE
#include "lookup_shim.h"
#include "loopback.h"
#include "owner.h"
#include "reactor.h"
#include <endian.h>
#include <errno.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

// DESIGN §18: progress lives in operation records, not one native stack per
// socket. Only the driver touches descriptors and advances protocol state.
// The driver runs only inside a step call; Flint converts keys in between.
enum { Limit = 64, Listener = Limit * 2, Timeout, Cancel, Slots };
typedef struct {
    int fd;
    enum { Connecting, Sending, Reading, Receiving, Waiting, Replying, Done } state;
    FlFrame frame;
} Peer;

typedef struct {
    unsigned server;
    int64_t key, id;
    int ready; // converted id present
} Request;

typedef struct {
    FlLoop *loop;
    FlOwner *held, *regular;
    Peer peers[Listener + 1];
    Request requests[Limit];
    unsigned count, accepted, received, finished, next;
    int held_index, timer_set, released;
    int64_t cancelled_at, elapsed, deferred, live;
    enum { Collecting, Received, Held, Finished, Failed } stage;
} Exchange;

static int64_t now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

// Owners write to the loop's wake descriptor until joined, so free them
// first. Freeing an owner opens gate() and joins its SQLite thread. Client
// frames stay intact: finished replies are read from them afterwards.
static void teardown(Exchange *x) {
    if (x->held) fl_owner_free(x->held);
    if (x->regular) fl_owner_free(x->regular);
    if (x->loop) fl_loop_free(x->loop);
    x->held = x->regular = NULL;
    x->loop = NULL;
    for (unsigned i = 0; i <= Listener; i++) {
        if (x->peers[i].fd >= 0) close(x->peers[i].fd);
        x->peers[i].fd = -1;
    }
}

static _Bool fail(Exchange *x) {
    teardown(x);
    x->stage = Failed;
    return 0;
}

static int receive_request(Exchange *x, unsigned slot) {
    Peer *p = &x->peers[slot];
    unsigned token = p->frame.data[0];
    if (p->frame.len != 9 || token >= x->count) return -1;
    Request *r = &x->requests[token];
    uint64_t key;
    memcpy(&key, p->frame.data + 1, sizeof key);
    if (r->server) return -1;
    r->key = (int64_t)be64toh(key);
    r->server = slot;
    p->state = Waiting;
    // Wait for every request before choosing the barrier participant. TCP
    // accept order and readiness order need not match client input order.
    x->received++;
    return 0;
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

// Block for one event. Every timer other than Cancel is the 10 s stall
// guard armed by receive_all. Returns 1 when Cancel fired.
static int drive(Exchange *x) {
    FlEvent event;
    if (fl_loop_wait(x->loop, &event)) return -1;
    if (event.events == FL_TIMER) return event.slot == Cancel ? 1 : -1;
    if (event.events != FL_WAKE && socket_ready(x, event.slot)) return -1;
    return 0;
}

// Runs after cancellation and once every remaining id is present.
static int advance(Exchange *x) {
    FlReply result;
    if (fl_owner_take(x->held, &result) && reply(x, result, 1)) return -1;

    // DESIGN §18: the queue includes completions. On refusal keep the
    // request here, collect a reserved reply, then retry without blocking.
    // Even a very fast database must encounter backpressure: the first
    // unread completion still owns the only slot.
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

// Handles are generation * Sessions + index + 1. A step marks its session
// busy so lookup_free from another thread defers destruction to it.
enum { Sessions = 64 };
static pthread_mutex_t table_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_once_t reaper_once = PTHREAD_ONCE_INIT;
static struct { Exchange *x; int64_t generation; int busy, doomed; } table[Sessions];
static int64_t generation;

static void destroy(Exchange *x) {
    teardown(x);
    free(x);
}

// An abandoned session can leave an owner thread inside gate(). Tear down
// every idle session at exit; a busy one belongs to its running step.
static void reap(void) {
    Exchange *dead[Sessions];
    unsigned n = 0;
    pthread_mutex_lock(&table_lock);
    for (unsigned i = 0; i < Sessions; i++) {
        if (!table[i].x || table[i].busy) continue;
        dead[n++] = table[i].x;
        table[i].x = NULL;
    }
    pthread_mutex_unlock(&table_lock);
    while (n) destroy(dead[--n]);
}

static void register_reaper(void) { atexit(reap); }

static int find(int64_t handle) {
    if (handle <= 0) return -1;
    int i = (int)((handle - 1) % Sessions);
    if (!table[i].x || table[i].generation != (handle - 1) / Sessions || table[i].doomed) return -1;
    return i;
}

static Exchange *acquire(int64_t handle, int *index) {
    pthread_mutex_lock(&table_lock);
    int i = find(handle);
    Exchange *x = i >= 0 && !table[i].busy ? table[i].x : NULL;
    if (x) table[i].busy = 1;
    pthread_mutex_unlock(&table_lock);
    *index = i;
    return x;
}

static _Bool release(int index, _Bool ok) {
    pthread_mutex_lock(&table_lock);
    Exchange *x = table[index].doomed ? table[index].x : NULL;
    table[index].busy = 0;
    if (x) table[index].x = NULL;
    pthread_mutex_unlock(&table_lock);
    if (x) destroy(x);
    return ok && !x;
}

int64_t lookup_begin(int64_t cancel_index) {
    if (cancel_index < 0 || cancel_index >= Limit) return 0;
    pthread_once(&reaper_once, register_reaper);
    Exchange *x = calloc(1, sizeof *x);
    if (!x) return 0;
    for (unsigned i = 0; i <= Listener; i++) x->peers[i].fd = -1;
    x->held_index = (int)cancel_index;
    x->stage = Collecting;
    int64_t handle = 0;
    pthread_mutex_lock(&table_lock);
    for (unsigned i = 0; i < Sessions; i++) {
        if (table[i].x) continue;
        table[i].x = x;
        table[i].generation = ++generation;
        table[i].busy = table[i].doomed = 0;
        handle = generation * Sessions + i + 1;
        break;
    }
    pthread_mutex_unlock(&table_lock);
    if (!handle) free(x);
    return handle;
}

_Bool lookup_push_key(int64_t handle, int64_t key) {
    int i;
    Exchange *x = acquire(handle, &i);
    if (!x) return 0;
    _Bool ok = x->stage == Collecting && x->count < Limit;
    if (ok) x->requests[x->count++].key = key;
    else fail(x);
    return release(i, ok);
}

static _Bool receive_all(Exchange *x) {
    if (x->stage != Collecting || (unsigned)x->held_index >= x->count) return fail(x);
    x->loop = fl_loop_new(Slots);
    if (!x->loop) return fail(x);
    int wake = fl_loop_wake_fd(x->loop);
    x->held = fl_owner_new(wake, 1);
    x->regular = fl_owner_new(wake, 1);
    if (!x->held || !x->regular) return fail(x);
    uint16_t port;
    int fd = x->peers[Listener].fd = fl_listen(&port);
    if (fd < 0 || fl_loop_arm(x->loop, Listener, fd, EPOLLIN) || fl_loop_timer(x->loop, Timeout, 10000))
        return fail(x);
    for (unsigned i = 0; i < x->count; i++) {
        Peer *p = &x->peers[i];
        p->fd = fl_connect(port);
        if (p->fd < 0 || fl_loop_arm(x->loop, i, p->fd, EPOLLOUT)) return fail(x);
        p->frame.len = 9;
        p->frame.data[0] = i;
        uint64_t key = htobe64((uint64_t)x->requests[i].key);
        memcpy(p->frame.data + 1, &key, sizeof key);
    }
    while (x->received < x->count)
        if (drive(x)) return fail(x);
    x->stage = Received;
    return 1;
}

_Bool lookup_receive_all(int64_t handle) {
    int i;
    Exchange *x = acquire(handle, &i);
    return x ? release(i, receive_all(x)) : 0;
}

int64_t lookup_key(int64_t handle, int64_t index) {
    pthread_mutex_lock(&table_lock);
    int i = find(handle);
    Exchange *x = i >= 0 ? table[i].x : NULL;
    int64_t key = x && x->stage != Collecting && x->stage != Failed && index >= 0 && index < x->count ?
        x->requests[index].key : 0;
    pthread_mutex_unlock(&table_lock);
    return key;
}

static _Bool submit_held(Exchange *x, int64_t id) {
    if (x->stage != Received) return fail(x);
    Request *first = &x->requests[x->held_index];
    first->id = id;
    first->ready = 1;
    if (fl_owner_submit(x->held, x->held_index, id, 1) != 1) return fail(x);
    for (;;) {
        if (!x->timer_set && fl_owner_entered(x->held)) {
            x->timer_set = 1;
            if (fl_loop_timer(x->loop, Cancel, 1)) return fail(x);
        }
        // A missing row or failed prepare may finish without entering
        // gate(). Before release any held reply is a failure: report it now
        // instead of waiting for a timer that cannot be armed.
        FlReply result;
        if (fl_owner_take(x->held, &result)) {
            free(result.text);
            return fail(x);
        }
        int rc = drive(x);
        if (rc < 0) return fail(x);
        if (rc) break;
    }
    // The owner thread now sits inside sqlite3_step. Every remaining
    // conversion starts after this returns, on Flint's own workers.
    x->cancelled_at = now_ns();
    fl_owner_cancel(x->held, x->held_index);
    x->stage = Held;
    return 1;
}

_Bool lookup_submit_held_and_cancel(int64_t handle, int64_t converted_held_id) {
    int i;
    Exchange *x = acquire(handle, &i);
    return x ? release(i, submit_held(x, converted_held_id)) : 0;
}

_Bool lookup_set_converted_id(int64_t handle, int64_t index, int64_t id) {
    int i;
    Exchange *x = acquire(handle, &i);
    if (!x) return 0;
    _Bool ok = x->stage == Held && index >= 0 && index < x->count &&
        index != x->held_index && !x->requests[index].ready;
    if (ok) {
        x->requests[index].id = id;
        x->requests[index].ready = 1;
    } else fail(x);
    return release(i, ok);
}

static _Bool finish(Exchange *x) {
    if (x->stage != Held) return fail(x);
    // Start the burst together, once every converted id is present.
    for (unsigned i = 0; i < x->count; i++)
        if (!x->requests[i].ready) return fail(x);
    for (;;) {
        if (advance(x)) return fail(x);
        if (x->finished == x->count) break;
        if (drive(x)) return fail(x); // Cancel already fired: any timer fails
    }
    x->live = fl_owner_live(x->held) + fl_owner_live(x->regular);
    teardown(x);
    x->stage = Finished;
    return 1;
}

_Bool lookup_finish(int64_t handle) {
    int i;
    Exchange *x = acquire(handle, &i);
    return x ? release(i, finish(x)) : 0;
}

// Readout holds the table lock, so it never races lookup_free.
static Exchange *finished(int64_t handle) {
    pthread_mutex_lock(&table_lock);
    int i = find(handle);
    Exchange *x = i >= 0 && !table[i].busy ? table[i].x : NULL;
    return x && x->stage == Finished ? x : NULL;
}

static FlFrame *reply_frame(int64_t handle, int64_t index) {
    Exchange *x = finished(handle);
    return x && index >= 0 && index < x->count ? &x->peers[index].frame : NULL;
}

int64_t lookup_reply_count(int64_t handle) {
    Exchange *x = finished(handle);
    int64_t n = x ? (int64_t)x->count : -1;
    pthread_mutex_unlock(&table_lock);
    return n;
}

int64_t lookup_reply_is_cancelled(int64_t handle, int64_t index) {
    FlFrame *f = reply_frame(handle, index);
    int64_t cancelled = f ? f->data[0] != 0 : -1;
    pthread_mutex_unlock(&table_lock);
    return cancelled;
}

int64_t lookup_reply_len(int64_t handle, int64_t index) {
    FlFrame *f = reply_frame(handle, index);
    int64_t len = f ? (f->data[0] ? 0 : (int64_t)f->len - 1) : -1;
    pthread_mutex_unlock(&table_lock);
    return len;
}

int32_t lookup_reply_byte(int64_t handle, int64_t index, int64_t offset) {
    FlFrame *f = reply_frame(handle, index);
    int32_t byte = f && !f->data[0] && offset >= 0 && offset < (int64_t)f->len - 1 ?
        f->data[1 + offset] : -1;
    pthread_mutex_unlock(&table_lock);
    return byte;
}

int64_t lookup_live(int64_t handle) {
    Exchange *x = finished(handle);
    int64_t n = x ? x->live : -1;
    pthread_mutex_unlock(&table_lock);
    return n;
}

int64_t lookup_deferred(int64_t handle) {
    Exchange *x = finished(handle);
    int64_t n = x ? x->deferred : -1;
    pthread_mutex_unlock(&table_lock);
    return n;
}

int64_t lookup_elapsed(int64_t handle) {
    Exchange *x = finished(handle);
    int64_t n = x ? x->elapsed : -1;
    pthread_mutex_unlock(&table_lock);
    return n;
}

void lookup_free(int64_t handle) {
    pthread_mutex_lock(&table_lock);
    int i = find(handle);
    Exchange *x = NULL;
    if (i >= 0 && table[i].busy) table[i].doomed = 1;
    else if (i >= 0) {
        x = table[i].x;
        table[i].x = NULL;
    }
    pthread_mutex_unlock(&table_lock);
    if (x) destroy(x);
}
