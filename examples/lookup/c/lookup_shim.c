#define _GNU_SOURCE
#include "lookup_shim.h"
#include "connection.h"
#include "gate.h"
#include "loopback.h"
#include "reactor.h"
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
#include <sys/socket.h>
#endif

// DESIGN §18: progress lives in operation records, not one native stack per
// socket. Only the driver touches descriptors and advances protocol state.
// The driver runs only inside a step call. Between steps Flint converts
// keys and exchanges requests with two flint/actor native owners, one per
// SQLite connection, which signal the loop's wake descriptor.
enum { Limit = 64, Listener = Limit * 2, Timeout, Cancel, Slots };
typedef struct {
    FlSocket fd;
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
    LookupGate *gates[2]; // held, regular
    Peer peers[Listener + 1];
    Request requests[Limit];
    unsigned count, accepted, received, finished, next;
    int held_index, timer_set, released, bursting, inject_gate;
    int64_t cancelled_at, elapsed, deferred, live;
    Peer *reply; // the frame lookup_reply_push is filling
    enum { Collecting, Opened, Received, Held, Finished, Failed } stage;
} Exchange;

// Owners signal the wake descriptor and wait on the gates until their
// scope joins them, so a failed step only closes sockets. The loop and
// gates go with the session in lookup_free. Client frames stay intact:
// finished replies are read from them afterwards.
static void close_sockets(Exchange *x) {
    for (unsigned i = 0; i <= Listener; i++) {
        if (x->peers[i].fd != FL_NO_SOCKET) fl_close_socket(x->peers[i].fd);
        x->peers[i].fd = FL_NO_SOCKET;
    }
}

static void teardown(Exchange *x) {
    close_sockets(x);
    if (x->loop) fl_loop_free(x->loop);
    x->loop = NULL;
    for (int i = 0; i < 2; i++) lookup_gate_free(x->gates[i]);
    x->gates[0] = x->gates[1] = NULL;
}

static _Bool fail(Exchange *x) {
    close_sockets(x);
    x->stage = Failed;
    return 0;
}

static int64_t held_gate(Exchange *x) { return (int64_t)(intptr_t)x->gates[0]; }

static int receive_request(Exchange *x, unsigned slot) {
    Peer *p = &x->peers[slot];
    unsigned token = p->frame.data[0];
    if (p->frame.len != 9 || token >= x->count) return -1;
    Request *r = &x->requests[token];
    if (r->server) return -1;
    r->key = (int64_t)fl_load_be64(p->frame.data + 1);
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
            FlSocket fd = fl_accept(p->fd);
            if (fd == FL_NO_SOCKET) {
                if (errno == EINTR) continue;
                if (errno != EAGAIN) return -1;
                return fl_loop_arm(x->loop, slot, p->fd, FL_IN);
            }
            unsigned server = Limit + x->accepted++;
            x->peers[server] = (Peer){.fd = fd, .state = Receiving};
            if (fl_loop_arm(x->loop, server, fd, FL_IN)) return -1;
        }
        return 0;
    }
    if (p->state == Connecting) {
        int err;
#ifdef _WIN32
        int len = sizeof err;
        if (getsockopt(p->fd, SOL_SOCKET, SO_ERROR, (char *)&err, &len) || err) return -1;
#else
        socklen_t len = sizeof err;
        if (getsockopt(p->fd, SOL_SOCKET, SO_ERROR, &err, &len) || err) return -1;
#endif
        p->state = Sending;
    }
    if (p->state == Sending || p->state == Replying) {
        int rc = fl_frame_send(p->fd, &p->frame);
        if (rc < 0) return -1;
        if (!rc) return fl_loop_arm(x->loop, slot, p->fd, FL_OUT);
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
    if (!rc) return fl_loop_arm(x->loop, slot, p->fd, FL_IN);
    if (p->state == Receiving) return receive_request(x, slot);
    int held = (int)slot == x->held_index;
    if (!p->frame.len || p->frame.data[0] != held || (held && !x->released)) return -1;
    p->state = Done;
    x->finished++;
    return 0;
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

// Handles are generation * Sessions + index + 1. A step marks its session
// busy so lookup_free from another thread defers destruction to it.
enum { Sessions = 64 };
static fl_mutex table_lock = FL_MUTEX_INIT;
static fl_once reaper_once = FL_ONCE_INIT;
static struct { Exchange *x; int64_t generation; int busy, doomed; } table[Sessions];
static int64_t generation;

static void destroy(Exchange *x) {
    teardown(x);
    free(x);
}

// Sessions still open at exit lost their owners with their scopes. Tear
// down every idle one; a busy one belongs to its running step.
static void reap(void) {
    Exchange *dead[Sessions];
    unsigned n = 0;
    fl_mutex_lock(&table_lock);
    for (unsigned i = 0; i < Sessions; i++) {
        if (!table[i].x || table[i].busy) continue;
        dead[n++] = table[i].x;
        table[i].x = NULL;
    }
    fl_mutex_unlock(&table_lock);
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
    fl_mutex_lock(&table_lock);
    int i = find(handle);
    Exchange *x = i >= 0 && !table[i].busy ? table[i].x : NULL;
    if (x) table[i].busy = 1;
    fl_mutex_unlock(&table_lock);
    *index = i;
    return x;
}

static _Bool release(int index, _Bool ok) {
    fl_mutex_lock(&table_lock);
    Exchange *x = table[index].doomed ? table[index].x : NULL;
    table[index].busy = 0;
    if (x) table[index].x = NULL;
    fl_mutex_unlock(&table_lock);
    if (x) destroy(x);
    return ok && !x;
}


int64_t lookup_begin(int64_t cancel_index) {
    if (cancel_index < 0 || cancel_index >= Limit) return 0;
    fl_call_once(&reaper_once, register_reaper);
    fl_sockets_init();
    Exchange *x = calloc(1, sizeof *x);
    if (!x) return 0;
    for (unsigned i = 0; i <= Listener; i++) x->peers[i].fd = FL_NO_SOCKET;
    x->held_index = (int)cancel_index;
    x->stage = Collecting;
    // tests/lookup.py: fail the driver right after the held lookup enters gate().
    const char *inject = getenv("LOOKUP_INJECT");
    x->inject_gate = inject && !strcmp(inject, "gate");
    int64_t handle = 0;
    fl_mutex_lock(&table_lock);
    for (unsigned i = 0; i < Sessions; i++) {
        if (table[i].x) continue;
        table[i].x = x;
        table[i].generation = ++generation;
        table[i].busy = table[i].doomed = 0;
        handle = generation * Sessions + i + 1;
        break;
    }
    fl_mutex_unlock(&table_lock);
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

static _Bool open_loop(Exchange *x) {
    if (x->stage != Collecting || (unsigned)x->held_index >= x->count) return fail(x);
    x->loop = fl_loop_new(Slots);
    if (!x->loop) return fail(x);
    for (int i = 0; i < 2; i++)
        if (!(x->gates[i] = lookup_gate_new(fl_loop_wake_fd(x->loop)))) return fail(x);
    x->stage = Opened;
    return 1;
}

_Bool lookup_open(int64_t handle) {
    int i;
    Exchange *x = acquire(handle, &i);
    return x ? release(i, open_loop(x)) : 0;
}

// The descriptor and gates stay valid until lookup_free, which Flint
// calls only after the scope has joined both owners.
int64_t lookup_wake(int64_t handle) {
    int i;
    Exchange *x = acquire(handle, &i);
    if (!x) return -1;
    int64_t fd = x->stage == Opened ? (int64_t)fl_loop_wake_fd(x->loop) : -1;
    release(i, 1);
    return fd;
}

int64_t lookup_gate(int64_t handle, int64_t which) {
    int i;
    Exchange *x = acquire(handle, &i);
    if (!x) return 0;
    int64_t gate = x->stage == Opened && (which == 0 || which == 1) ? (int64_t)(intptr_t)x->gates[which] : 0;
    release(i, 1);
    return gate;
}

static _Bool receive_all(Exchange *x) {
    if (x->stage != Opened) return fail(x);
    uint16_t port;
    FlSocket fd = x->peers[Listener].fd = fl_listen(&port);
    if (fd == FL_NO_SOCKET || fl_loop_arm(x->loop, Listener, fd, FL_IN) || fl_loop_timer(x->loop, Timeout, 10000))
        return fail(x);
    for (unsigned i = 0; i < x->count; i++) {
        Peer *p = &x->peers[i];
        p->fd = fl_connect(port);
        if (p->fd == FL_NO_SOCKET || fl_loop_arm(x->loop, i, p->fd, FL_OUT)) return fail(x);
        p->frame.len = 9;
        p->frame.data[0] = i;
        fl_store_be64(p->frame.data + 1, (uint64_t)x->requests[i].key);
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
    fl_mutex_lock(&table_lock);
    int i = find(handle);
    Exchange *x = i >= 0 ? table[i].x : NULL;
    int64_t key = x && x->stage >= Received && x->stage != Failed && index >= 0 && index < x->count ?
        x->requests[index].key : 0;
    fl_mutex_unlock(&table_lock);
    return key;
}

// Arm the 1 ms Cancel timer once the owner sits inside gate(). Flint checks
// for an early held completion, such as a missing row, between calls.
static int64_t drive_held(Exchange *x) {
    if (x->stage != Received) return (fail(x), -1);
    if (!x->timer_set && lookup_gate_entered(held_gate(x))) {
        x->timer_set = 1;
        if (x->inject_gate || fl_loop_timer(x->loop, Cancel, 1)) return (fail(x), -1);
    }
    int rc = drive(x);
    return rc < 0 ? (fail(x), -1) : rc;
}

int64_t lookup_drive_held(int64_t handle) {
    int i;
    Exchange *x = acquire(handle, &i);
    if (!x) return -1;
    int64_t rc = drive_held(x);
    return release(i, rc >= 0) ? rc : -1;
}

// The owner thread now sits inside sqlite3_step. Every remaining
// conversion starts after this returns, on Flint's own workers.
_Bool lookup_cancelled(int64_t handle) {
    int i;
    Exchange *x = acquire(handle, &i);
    if (!x) return 0;
    _Bool ok = x->stage == Received && x->timer_set;
    if (ok) {
        x->cancelled_at = fl_now_ns();
        x->requests[x->held_index].ready = 1;
        x->stage = Held;
    } else fail(x);
    return release(i, ok);
}

_Bool lookup_set_converted_id(int64_t handle, int64_t index, int64_t id) {
    int i;
    Exchange *x = acquire(handle, &i);
    if (!x) return 0;
    _Bool ok = x->stage == Held && !x->bursting && index >= 0 && index < x->count &&
        index != x->held_index && !x->requests[index].ready;
    if (ok) {
        x->requests[index].id = id;
        x->requests[index].ready = 1;
    } else fail(x);
    return release(i, ok);
}

// DESIGN §18: the owner's capacity includes unread completions. On
// refusal Flint keeps the request, counts a deferral, collects a reserved
// reply and retries. Even a very fast database meets backpressure: the
// first unread completion still owns the only slot. -1 when none is left.
static int64_t next_request(Exchange *x) {
    if (x->stage != Held) return (fail(x), -2);
    if (!x->bursting) {
        // Start the burst together, once every converted id is present.
        for (unsigned i = 0; i < x->count; i++)
            if (!x->requests[i].ready) return (fail(x), -2);
        x->bursting = 1;
    }
    while (x->next < x->count && (int)x->next == x->held_index) x->next++;
    return x->next < x->count ? (int64_t)x->next : -1;
}

int64_t lookup_next(int64_t handle) {
    int i;
    Exchange *x = acquire(handle, &i);
    if (!x) return -2;
    int64_t next = next_request(x);
    return release(i, next > -2) ? next : -2;
}

int64_t lookup_id(int64_t handle, int64_t index) {
    fl_mutex_lock(&table_lock);
    int i = find(handle);
    Exchange *x = i >= 0 ? table[i].x : NULL;
    int64_t id = x && x->stage == Held && index >= 0 && index < x->count ? x->requests[index].id : 0;
    fl_mutex_unlock(&table_lock);
    return id;
}

_Bool lookup_submitted(int64_t handle) {
    int i;
    Exchange *x = acquire(handle, &i);
    if (!x) return 0;
    _Bool ok = x->stage == Held && x->bursting && x->next < x->count;
    if (ok) x->next++;
    else fail(x);
    return release(i, ok);
}

void lookup_defer(int64_t handle) {
    int i;
    Exchange *x = acquire(handle, &i);
    if (!x) return;
    x->deferred++;
    release(i, 1);
}

// A cancellation request is not a completion. The held client gets its
// reply only after the gate opened and its statement was finalized.
static _Bool reply_cancelled(Exchange *x) {
    if (x->stage != Held || !x->released || lookup_gate_live(held_gate(x))) return fail(x);
    x->elapsed = fl_now_ns() - x->cancelled_at;
    unsigned slot = x->requests[x->held_index].server;
    Peer *p = &x->peers[slot];
    if (p->state != Waiting) return fail(x);
    p->frame = (FlFrame){.len = 1};
    p->frame.data[0] = 1;
    p->state = Replying;
    return socket_ready(x, slot) ? fail(x) : 1;
}

_Bool lookup_reply_cancelled(int64_t handle) {
    int i;
    Exchange *x = acquire(handle, &i);
    return x ? release(i, reply_cancelled(x)) : 0;
}

static _Bool reply_begin(Exchange *x, int64_t index) {
    if (x->stage != Held || index < 0 || index >= x->count || index == x->held_index) return fail(x);
    Peer *p = &x->peers[x->requests[index].server];
    if (p->state != Waiting) return fail(x);
    p->frame = (FlFrame){.len = 1};
    x->reply = p;
    return 1;
}

_Bool lookup_reply_begin(int64_t handle, int64_t index) {
    int i;
    Exchange *x = acquire(handle, &i);
    return x ? release(i, reply_begin(x, index)) : 0;
}

_Bool lookup_reply_push(int64_t handle, int64_t byte) {
    int i;
    Exchange *x = acquire(handle, &i);
    if (!x) return 0;
    Peer *p = x->reply;
    _Bool ok = p && byte >= 0 && byte < 256 && p->frame.len < sizeof p->frame.data;
    if (ok) p->frame.data[p->frame.len++] = (unsigned char)byte;
    else fail(x);
    return release(i, ok);
}

static _Bool reply_end(Exchange *x) {
    Peer *p = x->reply;
    x->reply = NULL;
    if (!p || p->frame.len < 2) return fail(x);
    p->state = Replying;
    return socket_ready(x, (unsigned)(p - x->peers)) ? fail(x) : 1;
}

_Bool lookup_reply_end(int64_t handle) {
    int i;
    Exchange *x = acquire(handle, &i);
    return x ? release(i, reply_end(x)) : 0;
}

// Keep the held statement live until the other clients have actually
// received their replies, then let gate() return.
static _Bool release_when_ready(Exchange *x) {
    if (x->stage != Held) return fail(x);
    if (!x->released && x->finished == x->count - 1) {
        if (lookup_gate_live(held_gate(x)) != 1) return fail(x);
        x->released = 1;
        lookup_gate_release(held_gate(x));
    }
    return 1;
}

_Bool lookup_release_when_ready(int64_t handle) {
    int i;
    Exchange *x = acquire(handle, &i);
    return x ? release(i, release_when_ready(x)) : 0;
}

int64_t lookup_done(int64_t handle) {
    int i;
    Exchange *x = acquire(handle, &i);
    if (!x) return -1;
    int64_t done = x->stage == Held ? x->finished == x->count : -1;
    release(i, 1);
    return done;
}

// After Cancel has fired, any timer is the stall guard and fails.
_Bool lookup_drive(int64_t handle) {
    int i;
    Exchange *x = acquire(handle, &i);
    if (!x) return 0;
    _Bool ok = x->stage == Held && drive(x) == 0;
    if (!ok) fail(x);
    return release(i, ok);
}

static _Bool finish(Exchange *x) {
    if (x->stage != Held || x->finished != x->count) return fail(x);
    x->live = lookup_gate_live((int64_t)(intptr_t)x->gates[0]) + lookup_gate_live((int64_t)(intptr_t)x->gates[1]);
    close_sockets(x);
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
    fl_mutex_lock(&table_lock);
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
    fl_mutex_unlock(&table_lock);
    return n;
}

int64_t lookup_reply_is_cancelled(int64_t handle, int64_t index) {
    FlFrame *f = reply_frame(handle, index);
    int64_t cancelled = f ? f->data[0] != 0 : -1;
    fl_mutex_unlock(&table_lock);
    return cancelled;
}

int64_t lookup_reply_len(int64_t handle, int64_t index) {
    FlFrame *f = reply_frame(handle, index);
    int64_t len = f ? (f->data[0] ? 0 : (int64_t)f->len - 1) : -1;
    fl_mutex_unlock(&table_lock);
    return len;
}

int32_t lookup_reply_byte(int64_t handle, int64_t index, int64_t offset) {
    FlFrame *f = reply_frame(handle, index);
    int32_t byte = f && !f->data[0] && offset >= 0 && offset < (int64_t)f->len - 1 ?
        f->data[1 + offset] : -1;
    fl_mutex_unlock(&table_lock);
    return byte;
}

int64_t lookup_live(int64_t handle) {
    Exchange *x = finished(handle);
    int64_t n = x ? x->live : -1;
    fl_mutex_unlock(&table_lock);
    return n;
}

int64_t lookup_deferred(int64_t handle) {
    Exchange *x = finished(handle);
    int64_t n = x ? x->deferred : -1;
    fl_mutex_unlock(&table_lock);
    return n;
}

int64_t lookup_elapsed(int64_t handle) {
    Exchange *x = finished(handle);
    int64_t n = x ? x->elapsed : -1;
    fl_mutex_unlock(&table_lock);
    return n;
}

void lookup_free(int64_t handle) {
    fl_mutex_lock(&table_lock);
    int i = find(handle);
    Exchange *x = NULL;
    if (i >= 0 && table[i].busy) table[i].doomed = 1;
    else if (i >= 0) {
        x = table[i].x;
        table[i].x = NULL;
    }
    fl_mutex_unlock(&table_lock);
    if (x) destroy(x);
}
