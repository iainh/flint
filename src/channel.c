#define _GNU_SOURCE
#include "rt.h"
#include "channel.h"
#include "reactor.h"
#include "timer_service.h"
#include "pal_thread.h"
#include "pool.h"
#include "task_failure.h"
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <time.h>

// proposals/concurrency-api.md phase 2, after Reppy's CML events
// (doi:10.1145/113445.113470) with one arbiter, as in Go's runtime/select.go
// before per-channel locking. One arbiter mutex serializes every probe,
// registration, commit and close, then the channel lock: arb -> channel,
// never the reverse, and no path skips the arbiter. So the interval from a
// probe to registration to sleep is atomic for every other operation.
//
// A plain send or receive is a selection with one branch. Every parked
// operation owns a reference-counted Waiter. A notifier commits it under
// the arbiter, unlinks all of its registrations, takes a reference and
// signals it only after unlocking. Payload drops and release hooks always
// run outside both locks (DESIGN §22).

// Monotonic nanoseconds, and timed waits on the same clock, so a change of
// wall-clock time cannot move a deadline. A timed wait may also end early
// on a signal or a spurious wake; every caller loops and rechecks.
#ifdef _WIN32
static int cond_init_monotonic(pal_cond *c) { return pal_cond_init(c); }
static void cond_wait_until(pal_cond *c, pal_mutex *m, int64_t deadline_ns) {
    int64_t left = deadline_ns - fl_loop_now();
    if (left <= 0) return;
    // Round up so the wait never ends before the deadline, staying below
    // INFINITE (0xFFFFFFFF).
    int64_t ms = left / 1000000 + (left % 1000000 != 0);
    SleepConditionVariableSRW(c, m, ms > 0x7FFFFFFF ? 0x7FFFFFFF : (DWORD)ms, 0);
}
#else
// POSIX pthread_condattr_setclock(3).
static int cond_init_monotonic(pal_cond *c) {
    pthread_condattr_t attr;
    if (pthread_condattr_init(&attr)) return -1;
    int failed = pthread_condattr_setclock(&attr, CLOCK_MONOTONIC) || pthread_cond_init(c, &attr);
    pthread_condattr_destroy(&attr);
    return failed ? -1 : 0;
}
static void cond_wait_until(pal_cond *c, pal_mutex *m, int64_t deadline_ns) {
    struct timespec at = {(time_t)(deadline_ns / 1000000000), (long)(deadline_ns % 1000000000)};
    pthread_cond_timedwait(c, m, &at);
}
#endif

void (*fl_chan_pause)(int point);
static void pause_at(int point) {
    void (*hook)(int) = fl_chan_pause;
    if (hook) hook(point);
}

static pal_mutex arb = PAL_MUTEX_INIT; // the proposal's select arbiter lock
static atomic_long serial;

typedef struct {
    Word value;
    unsigned char managed;
} Slot;

static void drop_slot(Slot s) {
    if (s.managed) fl_drop(s.value);
}

// Result and error boxes. Ok = 0, Error = 1; a fieldless variant is a box
// with no fields. Nil is the scalar 0.
static Word ok(Word value, int managed) { return fl_make(0, 1, managed ? 1 : 0, &value); }
static Word ok_nil(void) { return ok(0, 0); }
static Word error(Word e) { return fl_make(1, 1, 1, &e); }
static Word variant(Word tag) { return fl_make(tag, 0, 0, NULL); }
static Word variant1(Word tag, Word field, int managed) { return fl_make(tag, 1, managed ? 1 : 0, &field); }

typedef struct Chan Chan;
typedef struct Token Token;
typedef struct Reg Reg;
typedef struct Waiter Waiter;

// One parked branch, linked into its channel's or token's FIFO.
struct Reg {
    Reg *next, **prev;
    Waiter *w;
    Chan *ch;
    Token *token;
    Slot payload; // SEND only
    int index, kind;
    _Bool shared, linked;
};

enum { ARMED, COMMITTED, CANCELLED, ALL_CLOSED, TIMED_OUT };

struct Waiter {
    atomic_int refs;
    int state, chosen, open, timers;
    Slot value; // received by the committed branch, if it was a receive
    _Bool has_value;
    Waiter *wake_next;
    pal_cond cond; // waits on arb
    int nregs;
    Reg regs[];
};

typedef struct {
    Reg *head, **tail;
} Queue;

struct Chan {
    pal_mutex lock;
    atomic_int endpoints; // the Sender and Receiver objects
    Word id, capacity, max_waiters, waiters;
    Slot *ring;
    Word ring_size, head, count;
    _Bool send_closed, recv_closed;
    Queue senders, receivers;
};

struct Token {
    Word id;
    _Bool cancelled;
    Queue waiters;
};

static void queue_init(Queue *q) {
    q->head = NULL;
    q->tail = &q->head;
}

static void enqueue(Queue *q, Reg *r) {
    r->next = NULL;
    r->prev = q->tail;
    *q->tail = r;
    q->tail = &r->next;
    r->linked = 1;
}

static void unlink_reg(Queue *q, Reg *r) {
    *r->prev = r->next;
    if (r->next) r->next->prev = r->prev;
    else q->tail = r->prev;
    r->linked = 0;
}

static void waiter_unref(Waiter *w) {
    if (atomic_fetch_sub_explicit(&w->refs, 1, memory_order_acq_rel) != 1) return;
    pal_cond_destroy(&w->cond);
    free(w);
}

enum { RECV, SEND, AFTER, TOKEN };

// Under arb. Remove every registration the waiter still has.
static void unlink_all(Waiter *w) {
    for (int i = 0; i < w->nregs; i++) {
        Reg *r = &w->regs[i];
        if (!r->linked) continue;
        if (r->kind == TOKEN) {
            unlink_reg(&r->token->waiters, r);
            continue;
        }
        pal_mutex_lock(&r->ch->lock);
        unlink_reg(r->kind == SEND ? &r->ch->senders : &r->ch->receivers, r);
        r->ch->waiters--;
        pal_mutex_unlock(&r->ch->lock);
    }
}

// Under arb: the single terminal transition of an armed waiter. The
// caller signals it after unlocking, through the wake list.
static void commit(Waiter *w, int state, int chosen, Waiter **wake) {
    w->state = state;
    w->chosen = chosen;
    unlink_all(w);
    atomic_fetch_add_explicit(&w->refs, 1, memory_order_relaxed);
    w->wake_next = *wake;
    *wake = w;
}

// Outside every lock. The reference keeps a waiter that already retired
// through a timeout or cancellation alive until the signal returns.
static void wake_all(Waiter *wake) {
    while (wake) {
        Waiter *w = wake;
        wake = w->wake_next;
        pause_at(FL_PAUSE_NOTIFY);
        pal_cond_signal(&w->cond);
        waiter_unref(w);
    }
}

// Ambient cancellation has no notifier. Poll at most every 10 ms and
// wake at the inherited deadline even when the local wait is unbounded.
static int64_t next_wake(int64_t deadline, int64_t outer, int parked) {
    if (parked != 2) return deadline;
    int64_t slice = fl_task_timer_deadline(10);
    if (outer && outer < deadline) deadline = outer;
    return slice < deadline ? slice : deadline;
}

static int cancelled(int64_t outer) {
    if (outer) {
        int64_t now = fl_loop_now();
        if (now >= outer) fl_group_expire_deadlines(now);
    }
    return fl_group_current_cancelled();
}

// ---- Channels ----------------------------------------------------------

static void chan_unref(Chan *ch) {
    if (atomic_fetch_sub_explicit(&ch->endpoints, 1, memory_order_acq_rel) != 1) return;
    pal_mutex_destroy(&ch->lock);
    free(ch->ring);
    free(ch);
}

static int ring_push(Chan *ch, Slot s) {
    if (ch->count == ch->ring_size) {
        // Grow towards capacity so a large bound costs nothing up front.
        Word size = ch->ring_size ? ch->ring_size * 2 : 4;
        if (size > ch->capacity) size = ch->capacity;
        Slot *ring = malloc((size_t)size * sizeof *ring);
        if (!ring) fl_trap("runtime", 0, 0, "out of memory");
        for (Word i = 0; i < ch->count; i++) ring[i] = ch->ring[(ch->head + i) % ch->ring_size];
        free(ch->ring);
        ch->ring = ring;
        ch->ring_size = size;
        ch->head = 0;
    }
    ch->ring[(ch->head + ch->count) % ch->ring_size] = s;
    ch->count++;
    return 1;
}

static Slot ring_pop(Chan *ch) {
    Slot s = ch->ring[ch->head];
    ch->head = (ch->head + 1) % ch->ring_size;
    ch->count--;
    return s;
}

static Slot take_payload(Reg *r) {
    Slot s = r->payload;
    if (r->shared && s.managed) fl_copy(s.value);
    return s;
}

// Under arb and ch->lock: whether a branch can still complete, given the
// closed flags. A receive stays open while buffered items remain.
static int branch_open(Chan *ch, int kind) {
    if (kind == SEND) return !ch->send_closed && !ch->recv_closed;
    return !ch->recv_closed && (ch->count > 0 || !ch->send_closed);
}

// Under arb and ch->lock. Complete branch index of self (NULL at entry),
// committing any peer it pairs with. A peer on a queue is always armed:
// commit unlinks every registration of the waiter it finishes.
typedef struct {
    int index;
    Slot value;
    _Bool has_value;
} Done;

static int try_receive(Chan *ch, Done *out, Waiter **wake) {
    if (ch->recv_closed) return 0;
    Reg *peer = ch->senders.head;
    if (ch->count > 0) {
        out->value = ring_pop(ch);
        out->has_value = 1;
        if (peer) {
            // A full buffer had parked senders: admit the oldest.
            pause_at(FL_PAUSE_VALIDATED);
            ring_push(ch, take_payload(peer));
            pal_mutex_unlock(&ch->lock);
            commit(peer->w, COMMITTED, peer->index, wake);
            pal_mutex_lock(&ch->lock);
        }
        return 1;
    }
    if (!peer) return 0;
    // Unbuffered rendezvous: both records are armed; transfer once.
    pause_at(FL_PAUSE_VALIDATED);
    out->value = take_payload(peer);
    out->has_value = 1;
    pal_mutex_unlock(&ch->lock);
    commit(peer->w, COMMITTED, peer->index, wake);
    pal_mutex_lock(&ch->lock);
    return 1;
}

static int try_send(Chan *ch, Slot payload, _Bool shared, Waiter **wake) {
    if (ch->send_closed || ch->recv_closed) return 0;
    Reg *peer = ch->receivers.head;
    Slot s = payload;
    if (peer) {
        // Receivers park only on an empty buffer: hand the value over.
        pause_at(FL_PAUSE_VALIDATED);
        if (shared && s.managed) fl_copy(s.value);
        Waiter *w = peer->w;
        w->value = s;
        w->has_value = 1;
        pal_mutex_unlock(&ch->lock);
        commit(w, COMMITTED, peer->index, wake);
        pal_mutex_lock(&ch->lock);
        return 1;
    }
    if (ch->count >= ch->capacity) return 0;
    if (shared && s.managed) fl_copy(s.value);
    return ring_push(ch, s);
}

// Close one side for every alias. Parked operations that can no longer
// complete lose a branch; a waiter with no open branch and no timer or
// token branch commits AllClosed. The receive side takes buffered items.
static void close_side(Chan *ch, int receive_side) {
    Waiter *wake = NULL;
    Slot *dropped = NULL;
    Word ndropped = 0;
    pal_mutex_lock(&arb);
    pal_mutex_lock(&ch->lock);
    if (receive_side) {
        if (!ch->recv_closed && ch->count) {
            dropped = malloc((size_t)ch->count * sizeof *dropped);
            if (!dropped) fl_trap("runtime", 0, 0, "out of memory");
            while (ch->count) dropped[ndropped++] = ring_pop(ch);
        }
        ch->recv_closed = 1;
    } else ch->send_closed = 1;
    Queue *queues[2] = {&ch->senders, &ch->receivers};
    for (int q = 0; q < 2; q++) {
        Reg *r = queues[q]->head;
        while (r) {
            Reg *next = r->next;
            if (!branch_open(ch, r->kind)) {
                unlink_reg(queues[q], r);
                ch->waiters--;
                Waiter *w = r->w;
                if (--w->open == 0 && w->timers == 0) {
                    pal_mutex_unlock(&ch->lock);
                    commit(w, ALL_CLOSED, -1, &wake);
                    pal_mutex_lock(&ch->lock);
                    next = queues[q]->head; // commit may unlink neighbours
                }
            }
            r = next;
        }
    }
    pal_mutex_unlock(&ch->lock);
    pal_mutex_unlock(&arb);
    for (Word i = 0; i < ndropped; i++) drop_slot(dropped[i]);
    free(dropped);
    wake_all(wake);
}

static void sender_release(void *data) {
    close_side(data, 0);
    chan_unref(data);
}

static void receiver_release(void *data) {
    close_side(data, 1);
    chan_unref(data);
}

enum { INVALID_CAPACITY, INVALID_WAITER_LIMIT };

Word fl_chan_bounded(Word capacity, Word max_waiters) {
    if (capacity < 0) return error(variant1(INVALID_CAPACITY, capacity, 0));
    if (max_waiters < 0 || (capacity == 0 && max_waiters == 0)) return error(variant1(INVALID_WAITER_LIMIT, max_waiters, 0));
    Chan *ch = calloc(1, sizeof *ch);
    if (!ch || pal_mutex_init(&ch->lock)) fl_trap("runtime", 0, 0, "out of memory");
    atomic_init(&ch->endpoints, 2);
    ch->id = atomic_fetch_add(&serial, 1) + 1;
    ch->capacity = capacity;
    ch->max_waiters = max_waiters;
    queue_init(&ch->senders);
    queue_init(&ch->receivers);
    Word pair[2] = {fl_external_new(ch->id, sender_release, ch), fl_external_new(ch->id, receiver_release, ch)};
    return ok(fl_make(0, 2, 3, pair), 1);
}

static Chan *chan_of(Word endpoint) { return fl_external_data(endpoint); }

Word fl_chan_close_sender(Word tx) {
    close_side(chan_of(tx), 0);
    fl_drop(tx);
    return 0;
}

Word fl_chan_close_receiver(Word rx) {
    close_side(chan_of(rx), 1);
    fl_drop(rx);
    return 0;
}

// ---- Synchronization ---------------------------------------------------

typedef struct {
    int kind;
    Chan *ch;
    Token *token;
    Slot payload;
    _Bool shared;
    int64_t deadline; // AFTER: absolute
} Branch;

enum { R_COMMIT, R_ALL_CLOSED, R_TIMED_OUT, R_WAITERS_FULL, R_CAPACITY_FULL, R_CANCELLED, R_COMMITTED_CANCELLED };

static _Thread_local uint64_t seed;
static int start_index(int n) {
    if (n < 2) return 0;
    // xorshift64: a pseudo-random probe order, so no branch starves.
    if (!seed) seed = (uint64_t)(uintptr_t)&seed ^ (uint64_t)fl_loop_now() ^ 0x9E3779B97F4A7C15u;
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return (int)(seed % (uint64_t)n);
}

// Under arb. Try one branch at entry.
static int probe(Branch *b, int i, Done *out, Waiter **wake) {
    if (b->kind == TOKEN) {
        if (!b->token->cancelled) return 0;
        out->index = i;
        return 1;
    }
    if (b->kind == AFTER) return 0;
    pal_mutex_lock(&b->ch->lock);
    int done = b->kind == RECV ? try_receive(b->ch, out, wake) : try_send(b->ch, b->payload, b->shared, wake);
    pal_mutex_unlock(&b->ch->lock);
    if (done) out->index = i;
    return done;
}

// The peer may cancel this job between validation and notification. The
// committed transfer stands even if this caller never needed to park.
static int finish_wait(int result, int64_t outer, Done *out) {
    if (!cancelled(outer)) return result;
    if (out->has_value) drop_slot(out->value);
    return result == R_COMMIT ? R_COMMITTED_CANCELLED : R_CANCELLED;
}

// DESIGN §17: run one synchronization. within_ms < 0 waits without a
// local deadline; 0 never parks. The caller validated the branches.
// R_COMMIT fills out. R_CANCELLED means ambient cancellation before any
// transfer: the caller releases its inputs and leaves through
// fl_task_abandon. R_COMMITTED_CANCELLED means cancellation landed after
// the commit: a sent value is gone, a received one was dropped here once,
// and the caller leaves the same way.
static int synchronize(Branch *b, int n, Word within_ms, Done *out) {
    // Only operations that can park observe cancellation: try_send and
    // try_receive are @no_suspend and always return a value.
    int64_t outer = within_ms == 0 ? 0 : fl_group_current_deadline();
    if (within_ms != 0 && cancelled(outer)) return R_CANCELLED;
    int64_t wait_deadline = within_ms < 0 ? INT64_MAX : fl_task_timer_deadline(within_ms);
    Waiter *wake = NULL;
    int result = -1;
    out->has_value = 0;
    pal_mutex_lock(&arb);
    int first = start_index(n), open = 0, timers = 0, after_now = -1;
    for (int k = 0; k < n; k++) {
        int i = (first + k) % n;
        if (probe(&b[i], i, out, &wake)) {
            result = R_COMMIT;
            break;
        }
    }
    if (result < 0) {
        for (int i = 0; i < n; i++) {
            if (b[i].kind == AFTER || b[i].kind == TOKEN) {
                timers++;
                if (b[i].kind == AFTER && after_now < 0 && b[i].deadline <= fl_loop_now()) after_now = i;
                continue;
            }
            pal_mutex_lock(&b[i].ch->lock);
            open += branch_open(b[i].ch, b[i].kind);
            pal_mutex_unlock(&b[i].ch->lock);
        }
        if (open == 0 && timers == 0) result = R_ALL_CLOSED;
        else if (after_now >= 0) {
            out->index = after_now;
            result = R_COMMIT;
        } else if (within_ms == 0) result = R_TIMED_OUT;
    }
    if (result >= 0) {
        pal_mutex_unlock(&arb);
        wake_all(wake);
        return within_ms == 0 ? result : finish_wait(result, outer, out);
    }
    pause_at(FL_PAUSE_PROBED);
    // Reserve every channel's waiter slots before registering any branch.
    for (int i = 0; i < n; i++) {
        if (b[i].kind != RECV && b[i].kind != SEND) continue;
        Chan *ch = b[i].ch;
        Word needed = 0;
        int repeat = 0;
        for (int j = 0; j < n; j++) {
            if (b[j].kind != RECV && b[j].kind != SEND) continue;
            if (b[j].ch != ch) continue;
            if (j < i) repeat = 1;
            pal_mutex_lock(&ch->lock);
            needed += branch_open(ch, b[j].kind);
            pal_mutex_unlock(&ch->lock);
        }
        if (repeat || !needed) continue;
        pal_mutex_lock(&ch->lock);
        int full = ch->waiters + needed > ch->max_waiters;
        pal_mutex_unlock(&ch->lock);
        if (full) {
            pal_mutex_unlock(&arb);
            return R_WAITERS_FULL;
        }
    }
    int parked = fl_group_park_begin();
    if (!parked) {
        pal_mutex_unlock(&arb);
        return R_CAPACITY_FULL;
    }
    Waiter *w = calloc(1, sizeof *w + (size_t)n * sizeof(Reg));
    if (!w || cond_init_monotonic(&w->cond)) fl_trap("runtime", 0, 0, "out of memory");
    atomic_init(&w->refs, 1);
    w->state = ARMED;
    w->open = open;
    w->timers = timers;
    w->nregs = n;
    int64_t deadline = wait_deadline;
    int timer_branch = -1;
    for (int i = 0; i < n; i++) {
        Reg *r = &w->regs[i];
        *r = (Reg){.w = w, .ch = b[i].ch, .token = b[i].token, .payload = b[i].payload, .index = i, .kind = b[i].kind, .shared = b[i].shared};
        if (b[i].kind == AFTER) {
            // An explicit after branch wins a tie with wait_within.
            if (b[i].deadline <= deadline) {
                deadline = b[i].deadline;
                timer_branch = i;
            }
        } else if (b[i].kind == TOKEN) enqueue(&b[i].token->waiters, r);
        else {
            pal_mutex_lock(&b[i].ch->lock);
            if (branch_open(b[i].ch, b[i].kind)) {
                enqueue(b[i].kind == SEND ? &b[i].ch->senders : &b[i].ch->receivers, r);
                b[i].ch->waiters++;
            }
            pal_mutex_unlock(&b[i].ch->lock);
        }
    }
    // Remembered wake: the state only changes under arb, which this loop
    // holds except inside the wait itself.
    while (w->state == ARMED) {
        int64_t until = next_wake(deadline, outer, parked);
        if (until == INT64_MAX) pal_cond_wait(&w->cond, &arb);
        else cond_wait_until(&w->cond, &arb, until);
        if (w->state != ARMED) break;
        if (cancelled(outer)) {
            w->state = CANCELLED;
            unlink_all(w);
            break;
        }
        if (deadline != INT64_MAX && fl_loop_now() >= deadline) {
            // Like a timer callback: retake the arbiter and commit only if
            // nothing else won in between.
            pal_mutex_unlock(&arb);
            pause_at(FL_PAUSE_TIMER);
            pal_mutex_lock(&arb);
            if (w->state == ARMED) {
                w->state = timer_branch >= 0 ? COMMITTED : TIMED_OUT;
                w->chosen = timer_branch;
                unlink_all(w);
            }
        }
    }
    int state = w->state;
    out->index = w->chosen;
    out->value = w->value;
    out->has_value = w->has_value;
    pal_mutex_unlock(&arb);
    if (parked == 2) fl_group_park_end();
    waiter_unref(w);
    switch (state) {
    case COMMITTED: result = R_COMMIT; break;
    case ALL_CLOSED: result = R_ALL_CLOSED; break;
    case TIMED_OUT: result = R_TIMED_OUT; break;
    default: return R_CANCELLED;
    }
    return finish_wait(result, outer, out);
}

// ---- Sending and receiving ---------------------------------------------

enum { SEND_CLOSED, SEND_WAITERS_FULL, SEND_WAIT_CAPACITY_FULL };
enum { TIMED_WAITERS_FULL, TIMED_CLOSED, TIMED_TIMEOUT, TIMED_WAIT_CAPACITY_FULL, TIMED_INVALID_TIMEOUT };
enum { TRY_SEND_FULL, TRY_SEND_CLOSED };
enum { RECEIVE_CLOSED, RECEIVE_WAITERS_FULL, RECEIVE_WAIT_CAPACITY_FULL };
enum { TRY_RECEIVE_EMPTY, TRY_RECEIVE_CLOSED };

// mode: 0 send, 1 send_within, 2 try_send.
static Word send_value(Word tx, Word ms, Word value, int managed, int mode) {
    Branch b = {.kind = SEND, .ch = chan_of(tx), .payload = {value, (unsigned char)managed}};
    Done done;
    if (mode == 1 && ms < 0) {
        fl_drop(tx);
        return fl_task_call_ok(error(fl_make2(TIMED_INVALID_TIMEOUT, managed, value, ms)), 1);
    }
    int r = synchronize(&b, 1, mode == 0 ? -1 : mode == 1 ? ms : 0, &done);
    fl_drop(tx);
    if (r == R_COMMIT) return mode == 2 ? ok_nil() : fl_task_call_ok(ok_nil(), 1);
    if (r == R_CANCELLED) drop_slot(b.payload);
    if (r == R_CANCELLED || r == R_COMMITTED_CANCELLED) return fl_task_abandon();
    Word tag;
    if (mode == 2) tag = r == R_ALL_CLOSED ? TRY_SEND_CLOSED : TRY_SEND_FULL;
    else if (mode == 1) tag = r == R_ALL_CLOSED ? TIMED_CLOSED : r == R_WAITERS_FULL ? TIMED_WAITERS_FULL
                            : r == R_CAPACITY_FULL ? TIMED_WAIT_CAPACITY_FULL : TIMED_TIMEOUT;
    else tag = r == R_ALL_CLOSED ? SEND_CLOSED : r == R_WAITERS_FULL ? SEND_WAITERS_FULL : SEND_WAIT_CAPACITY_FULL;
    Word result = error(variant1(tag, value, managed));
    return mode == 2 ? result : fl_task_call_ok(result, 1);
}

Word fl_chan_send_value_s(Word tx, Word value) { return send_value(tx, -1, value, 0, 0); }
Word fl_chan_send_value_m(Word tx, Word value) { return send_value(tx, -1, value, 1, 0); }
Word fl_chan_send_within_value_s(Word tx, Word ms, Word value) { return send_value(tx, ms, value, 0, 1); }
Word fl_chan_send_within_value_m(Word tx, Word ms, Word value) { return send_value(tx, ms, value, 1, 1); }
Word fl_chan_try_send_value_s(Word tx, Word value) { return send_value(tx, 0, value, 0, 2); }
Word fl_chan_try_send_value_m(Word tx, Word value) { return send_value(tx, 0, value, 1, 2); }

static Word receive(Word rx, int blocking) {
    Branch b = {.kind = RECV, .ch = chan_of(rx)};
    Done done;
    int r = synchronize(&b, 1, blocking ? -1 : 0, &done);
    fl_drop(rx);
    if (r == R_COMMIT) {
        Word result = ok(done.value.value, done.value.managed);
        return blocking ? fl_task_call_ok(result, 1) : result;
    }
    if (r == R_CANCELLED || r == R_COMMITTED_CANCELLED) return fl_task_abandon();
    if (!blocking) return error(variant(r == R_ALL_CLOSED ? TRY_RECEIVE_CLOSED : TRY_RECEIVE_EMPTY));
    Word tag = r == R_ALL_CLOSED ? RECEIVE_CLOSED : r == R_WAITERS_FULL ? RECEIVE_WAITERS_FULL : RECEIVE_WAIT_CAPACITY_FULL;
    return fl_task_call_ok(error(variant(tag)), 1);
}

Word fl_chan_receive(Word rx) { return receive(rx, 1); }
Word fl_chan_try_receive(Word rx) { return receive(rx, 0); }

// ---- Reply cells -------------------------------------------------------

// The shared FlReplyCell table in proposals/concurrency-api.md. Every
// transition runs under cell->lock; payload drops and wakes run after it.
enum { PENDING, ANSWERED, ABANDONED };
enum { UNCLAIMED, WAITING, CONSUMED, CLAIM_CANCELLED };
enum { WOKE_VALUE, WOKE_ABANDONED, WOKE_CANCELLED };

typedef struct {
    atomic_int refs;
    _Bool done;
    int status;
    Slot value;
    pal_cond cond; // waits on cell->lock
} ReplyWaiter;

typedef struct {
    pal_mutex lock;
    atomic_int endpoints;
    Word id;
    int producer, consumer;
    Slot value; // while ANSWERED and UNCLAIMED
    ReplyWaiter *waiter; // while WAITING; holds one reference
} Cell;

static void reply_waiter_unref(ReplyWaiter *w) {
    if (atomic_fetch_sub_explicit(&w->refs, 1, memory_order_acq_rel) != 1) return;
    pal_cond_destroy(&w->cond);
    free(w);
}

// Outside cell->lock. The detached reference outlives a waiter that
// retired by timeout or cancellation while this notifier was paused.
static void reply_wake(ReplyWaiter *w) {
    if (!w) return;
    pause_at(FL_PAUSE_NOTIFY);
    pal_cond_signal(&w->cond);
    reply_waiter_unref(w);
}

// Under cell->lock: finish the parked consumer and hand its reference out.
static ReplyWaiter *settle(Cell *c, int status, Slot value) {
    ReplyWaiter *w = c->waiter;
    c->waiter = NULL;
    c->consumer = CONSUMED;
    w->status = status;
    w->value = value;
    w->done = 1;
    return w;
}

static void cell_unref(Cell *c) {
    if (atomic_fetch_sub_explicit(&c->endpoints, 1, memory_order_acq_rel) != 1) return;
    pal_mutex_destroy(&c->lock);
    free(c);
}

static Cell *cell_of(Word endpoint) { return fl_external_data(endpoint); }

// abandon and the last Reply drop share one row.
static void abandon_cell(Cell *c) {
    ReplyWaiter *w = NULL;
    pal_mutex_lock(&c->lock);
    if (c->producer == PENDING) {
        c->producer = ABANDONED;
        if (c->consumer == WAITING) w = settle(c, WOKE_ABANDONED, (Slot){0});
    }
    pal_mutex_unlock(&c->lock);
    reply_wake(w);
}

// cancel_awaiter and the last Awaiter drop share one row.
static void cancel_cell(Cell *c) {
    ReplyWaiter *w = NULL;
    Slot dropped = {0};
    pal_mutex_lock(&c->lock);
    if (c->consumer == UNCLAIMED) {
        if (c->producer == ANSWERED) {
            dropped = c->value;
            c->value = (Slot){0};
        }
        c->consumer = CLAIM_CANCELLED;
    } else if (c->consumer == WAITING) {
        w = settle(c, WOKE_CANCELLED, (Slot){0});
        c->consumer = CLAIM_CANCELLED;
    }
    pal_mutex_unlock(&c->lock);
    drop_slot(dropped);
    reply_wake(w);
}

static void reply_release(void *data) {
    abandon_cell(data);
    cell_unref(data);
}

static void awaiter_release(void *data) {
    cancel_cell(data);
    cell_unref(data);
}

Word fl_chan_oneshot(void) {
    Cell *c = calloc(1, sizeof *c);
    if (!c || pal_mutex_init(&c->lock)) fl_trap("runtime", 0, 0, "out of memory");
    atomic_init(&c->endpoints, 2);
    c->id = atomic_fetch_add(&serial, 1) + 1;
    Word pair[2] = {fl_external_new(c->id, reply_release, c), fl_external_new(c->id, awaiter_release, c)};
    return fl_make(0, 2, 3, pair);
}

enum { ALREADY_SETTLED, REPLY_RECEIVER_GONE };

static Word respond(Word reply, Word value, int managed) {
    Cell *c = cell_of(reply);
    ReplyWaiter *w = NULL;
    int refused = -1;
    Slot v = {value, (unsigned char)managed};
    pal_mutex_lock(&c->lock);
    if (c->producer != PENDING) refused = ALREADY_SETTLED;
    else if (c->consumer == CLAIM_CANCELLED) {
        c->producer = ABANDONED;
        refused = REPLY_RECEIVER_GONE;
    } else {
        c->producer = ANSWERED;
        if (c->consumer == WAITING) w = settle(c, WOKE_VALUE, v);
        else c->value = v;
    }
    pal_mutex_unlock(&c->lock);
    reply_wake(w);
    fl_drop(reply);
    return refused < 0 ? ok_nil() : error(variant1(refused, value, managed));
}

Word fl_chan_respond_value_s(Word reply, Word value) { return respond(reply, value, 0); }
Word fl_chan_respond_value_m(Word reply, Word value) { return respond(reply, value, 1); }

Word fl_chan_abandon(Word reply) {
    abandon_cell(cell_of(reply));
    fl_drop(reply);
    return 0;
}

Word fl_chan_cancel_awaiter(Word wait) {
    cancel_cell(cell_of(wait));
    fl_drop(wait);
    return 0;
}

enum { REPLY_TIMED_OUT, REPLY_ABANDONED, REPLY_CANCELLED, REPLY_ALREADY_AWAITED, REPLY_INVALID_TIMEOUT, REPLY_WAIT_CAPACITY_FULL };

// Under cell->lock: the rows that need no parking. -1 means park.
static int claim(Cell *c, Slot *value) {
    switch (c->consumer) {
    case WAITING: case CONSUMED: return REPLY_ALREADY_AWAITED;
    case CLAIM_CANCELLED: return REPLY_CANCELLED;
    }
    if (c->producer == ANSWERED) {
        *value = c->value;
        c->value = (Slot){0};
        c->consumer = CONSUMED;
        return -2;
    }
    if (c->producer == ABANDONED) {
        c->consumer = CONSUMED;
        return REPLY_ABANDONED;
    }
    return -1;
}

Word fl_chan_await_reply(Word wait, Word ms) {
    Cell *c = cell_of(wait);
    if (ms < 0) {
        fl_drop(wait);
        return fl_task_call_ok(error(variant1(REPLY_INVALID_TIMEOUT, ms, 0)), 1);
    }
    int64_t deadline = fl_task_timer_deadline(ms), outer = fl_group_current_deadline();
    Slot value = {0};
    int outcome, parked = 0;
    ReplyWaiter *w = NULL;
    _Bool stopped = 0;
    pal_mutex_lock(&c->lock);
    outcome = claim(c, &value);
    if (outcome == -1 && ms == 0) {
        // Retire the claim for good: a late respond sees ReceiverGone.
        c->consumer = CLAIM_CANCELLED;
        outcome = REPLY_TIMED_OUT;
    } else if (outcome == -1 && cancelled(outer)) {
        c->consumer = CLAIM_CANCELLED;
        stopped = 1;
    } else if (outcome == -1 && !(parked = fl_group_park_begin())) {
        outcome = REPLY_WAIT_CAPACITY_FULL; // still UNCLAIMED
    } else if (outcome == -1) {
        w = calloc(1, sizeof *w);
        if (!w || cond_init_monotonic(&w->cond)) fl_trap("runtime", 0, 0, "out of memory");
        atomic_init(&w->refs, 2); // this call and the cell
        c->waiter = w;
        c->consumer = WAITING;
        while (!w->done) {
            int64_t until = next_wake(deadline, outer, parked);
            cond_wait_until(&w->cond, &c->lock, until);
            if (w->done) break;
            if (cancelled(outer)) stopped = 1;
            else if (fl_loop_now() < deadline) continue;
            // Timeout or ambient cancel retires the claim permanently.
            c->waiter = NULL;
            c->consumer = CLAIM_CANCELLED;
            reply_waiter_unref(w); // the cell's reference; ours remains
            break;
        }
        if (w->done) {
            // A value that arrived with ambient cancellation is dropped below.
            outcome = w->status == WOKE_VALUE ? -2 : w->status == WOKE_ABANDONED ? REPLY_ABANDONED : REPLY_CANCELLED;
            value = w->value;
        } else outcome = REPLY_TIMED_OUT;
    }
    pal_mutex_unlock(&c->lock);
    if (parked == 2) fl_group_park_end();
    if (w) reply_waiter_unref(w);
    fl_drop(wait);
    if (stopped || cancelled(outer)) {
        if (outcome == -2) drop_slot(value);
        return fl_task_abandon();
    }
    return fl_task_call_ok(outcome == -2 ? ok(value.value, value.managed) : error(variant(outcome)), 1);
}

int fl_chan_try_take(Word awaiter, Word *value, Word *managed) {
    Cell *c = cell_of(awaiter);
    Slot v = {0};
    int r;
    pal_mutex_lock(&c->lock);
    switch (c->consumer) {
    case WAITING: case CONSUMED: r = FL_TAKE_ALREADY_TAKEN; break;
    case CLAIM_CANCELLED: r = FL_TAKE_CANCELLED; break;
    default:
        r = c->producer == PENDING ? FL_TAKE_PENDING : FL_TAKE_ABANDONED;
        if (c->producer != PENDING) c->consumer = CONSUMED;
        if (c->producer == ANSWERED) {
            v = c->value;
            c->value = (Slot){0};
            r = FL_TAKE_OK;
        }
    }
    pal_mutex_unlock(&c->lock);
    *value = v.value;
    *managed = v.managed;
    return r;
}

// ---- Selection ---------------------------------------------------------

// src/select.fl erases endpoints to Port and payloads to Packed, a box of
// one field whose mask records the payload's layout.
Word fl_chan_port_receiver(Word rx) { return rx; }
Word fl_chan_port_sender(Word tx) { return tx; }
Word fl_chan_pack_value_s(Word value) { return fl_make(0, 1, 0, &value); }
Word fl_chan_pack_value_m(Word value) { return fl_make(0, 1, 1, &value); }
Word fl_chan_unpack(Word packed) { return fl_take_field(packed, 0); }

static void token_release(void *data) { free(data); }

Word fl_chan_new_token(void) {
    Token *t = calloc(1, sizeof *t);
    if (!t) fl_trap("runtime", 0, 0, "out of memory");
    t->id = atomic_fetch_add(&serial, 1) + 1;
    queue_init(&t->waiters);
    return fl_external_new(t->id, token_release, t);
}

Word fl_chan_cancel_token(Word token) {
    Token *t = fl_external_data(token);
    Waiter *wake = NULL;
    pal_mutex_lock(&arb);
    t->cancelled = 1;
    while (t->waiters.head) {
        Reg *r = t->waiters.head;
        commit(r->w, COMMITTED, r->index, &wake); // unlinks r
    }
    pal_mutex_unlock(&arb);
    wake_all(wake);
    fl_drop(token);
    return 0;
}

// src/select.fl Spec: OnReceive(Port), OnSend(Port, Packed), After(Int),
// OnToken(CancelToken), in that tag order.
enum { EMPTY_SELECTION, ALL_CLOSED_ERROR, SELECT_TIMED_OUT, SELECT_INVALID_TIMEOUT, SELECT_SELF_RENDEZVOUS, SELECT_WAITERS_FULL, SELECT_WAIT_CAPACITY_FULL };

Word fl_chan_select(Word specs, Word ms, Word timed) {
    int n = 0;
    for (Word l = specs; fl_tag(l); l = fl_field_borrow(l, 1)) n++;
    Word failure = -1, detail = 0;
    Branch *b = calloc(n ? (size_t)n : 1, sizeof *b);
    if (!b) fl_trap("runtime", 0, 0, "out of memory");
    int i = 0;
    for (Word l = specs; fl_tag(l); l = fl_field_borrow(l, 1), i++) {
        Word spec = fl_field_borrow(l, 0);
        Word tag = fl_tag(spec);
        b[i].kind = tag == 0 ? RECV : tag == 1 ? SEND : tag == 2 ? AFTER : TOKEN;
        if (tag == 0 || tag == 1) b[i].ch = chan_of(fl_field_borrow(spec, 0));
        if (tag == 1) {
            // The Event owns the payload; each commit sends a copy.
            Word packed = fl_field_borrow(spec, 1);
            b[i].payload = (Slot){fl_field_borrow(packed, 0), (unsigned char)fl_field_owned(packed, 0)};
            b[i].shared = 1;
        }
        if (tag == 2) {
            Word after = fl_field_borrow(spec, 0);
            if (after < 0 && failure < 0) {
                failure = SELECT_INVALID_TIMEOUT;
                detail = after;
            }
            b[i].deadline = fl_task_timer_deadline(after);
        }
        if (tag == 3) b[i].token = fl_external_data(fl_field_borrow(spec, 0));
    }
    if (!n) failure = EMPTY_SELECTION;
    else if (timed && ms < 0 && failure < 0) {
        failure = SELECT_INVALID_TIMEOUT;
        detail = ms;
    }
    for (int x = 0; x < n && failure < 0; x++) {
        for (int y = 0; y < n; y++) {
            if (b[x].kind == SEND && b[y].kind == RECV && b[x].ch == b[y].ch && b[x].ch->capacity == 0) failure = SELECT_SELF_RENDEZVOUS;
        }
    }
    Done done = {0};
    int r = failure < 0 ? synchronize(b, n, timed ? ms : -1, &done) : -1;
    free(b);
    fl_drop(specs);
    if (r == R_CANCELLED || r == R_COMMITTED_CANCELLED) return fl_task_abandon();
    if (r == R_COMMIT) {
        Word packed = fl_make(0, 1, done.has_value && done.value.managed ? 1 : 0, (Word[]){done.has_value ? done.value.value : 0});
        return fl_task_call_ok(ok(fl_make2(0, 2, done.index, packed), 1), 1);
    }
    if (failure == SELECT_INVALID_TIMEOUT) return fl_task_call_ok(error(variant1(failure, detail, 0)), 1);
    if (failure < 0) failure = r == R_ALL_CLOSED ? ALL_CLOSED_ERROR : r == R_TIMED_OUT ? SELECT_TIMED_OUT
                              : r == R_WAITERS_FULL ? SELECT_WAITERS_FULL : SELECT_WAIT_CAPACITY_FULL;
    return fl_task_call_ok(error(variant(failure)), 1);
}
