// proposals/concurrency-api.md phase 2 release checks for src/channel.c.
// Each race is forced with fl_chan_pause: one thread stops at a named
// point while another runs the competing operation, and the result must be
// the one the protocol promises. Run under ASan and TSan as well.
#define _GNU_SOURCE
#include "rt.h"
#include "channel.h"
#include "pool.h"
#include "task_failure.h"
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int failures;
#define CHECK(cond)                                                          \
    do {                                                                     \
        if (!(cond)) {                                                       \
            fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #cond); \
            failures++;                                                      \
        }                                                                    \
    } while (0)

static void sleep_ms(int ms) { nanosleep(&(struct timespec){ms / 1000, (ms % 1000) * 1000000L}, NULL); }

// Managed payloads are external objects, so every release is counted.
static atomic_int released;
static void count_release(void *data) {
    (void)data;
    atomic_fetch_add(&released, 1);
}
static Word payload(Word id) { return fl_external_new(id, count_release, NULL); }
static Word id_of(Word value) { return fl_field_borrow(value, 0); }

static int is_ok(Word r) { return fl_tag(r) == 0; }
static Word err_tag(Word r) { return fl_tag(fl_field_borrow(r, 0)); }
// Error(variant(x)): the payload handed back.
static Word err_field(Word r) { return fl_field_borrow(fl_field_borrow(r, 0), 0); }

typedef struct { Word tx, rx; } Pair;
static Pair bounded(Word capacity, Word max_waiters) {
    Word r = fl_chan_bounded(capacity, max_waiters);
    Word pair = fl_field_borrow(r, 0);
    Pair p = {fl_copy(fl_field_borrow(pair, 0)), fl_copy(fl_field_borrow(pair, 1))};
    fl_drop(r);
    return p;
}

// ---- Pause gate ----------------------------------------------------------

static pthread_mutex_t gate_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t gate_cond = PTHREAD_COND_INITIALIZER;
static int gate_paused, gate_released;
static _Thread_local int pause_point = -1;
static _Thread_local int pause_hold_ms;
static atomic_int probed;
static FlGroup *cancel_at_pause;

static void hook(int point) {
    if (point == FL_PAUSE_PROBED) atomic_fetch_add(&probed, 1);
    if (point != pause_point) return;
    pause_point = -1;
    if (cancel_at_pause) {
        fl_group_cancel(cancel_at_pause);
        cancel_at_pause = NULL;
    }
    if (pause_hold_ms) {
        // Stall in place, for races against a timer on another thread.
        sleep_ms(pause_hold_ms);
        return;
    }
    pthread_mutex_lock(&gate_lock);
    gate_paused = 1;
    pthread_cond_broadcast(&gate_cond);
    while (!gate_released) pthread_cond_wait(&gate_cond, &gate_lock);
    gate_released = gate_paused = 0;
    pthread_mutex_unlock(&gate_lock);
}

static void await_pause(void) {
    pthread_mutex_lock(&gate_lock);
    while (!gate_paused) pthread_cond_wait(&gate_cond, &gate_lock);
    pthread_mutex_unlock(&gate_lock);
}

static void release_pause(void) {
    pthread_mutex_lock(&gate_lock);
    gate_released = 1;
    pthread_cond_broadcast(&gate_cond);
    pthread_mutex_unlock(&gate_lock);
}

typedef struct {
    Word (*op)(void *);
    void *arg;
    int point, hold_ms;
    Word result;
    atomic_int done;
    pthread_t thread;
} Job;

static void *job_main(void *p) {
    Job *j = p;
    pause_point = j->point;
    pause_hold_ms = j->hold_ms;
    j->result = j->op(j->arg);
    atomic_store(&j->done, 1);
    return NULL;
}

static void spawn(Job *j, Word (*op)(void *), void *arg, int point, int hold_ms) {
    *j = (Job){.op = op, .arg = arg, .point = point, .hold_ms = hold_ms};
    pthread_create(&j->thread, NULL, job_main, j);
}

static Word join(Job *j) {
    pthread_join(j->thread, NULL);
    return j->result;
}

typedef struct { Word endpoint, value, ms; } Args;
static Word op_receive(void *a) { return fl_chan_receive(fl_copy(((Args *)a)->endpoint)); }
static Word op_send(void *a) { return fl_chan_send_value_m(fl_copy(((Args *)a)->endpoint), ((Args *)a)->value); }
static Word op_send_within(void *a) {
    Args *x = a;
    return fl_chan_send_within_value_m(fl_copy(x->endpoint), x->ms, x->value);
}
static Word op_close_sender(void *a) { return fl_chan_close_sender(fl_copy(((Args *)a)->endpoint)); }
static Word op_await(void *a) { return fl_chan_await_reply(fl_copy(((Args *)a)->endpoint), ((Args *)a)->ms); }

// ---- Channels --------------------------------------------------------------

static void test_limits(void) {
    Word r = fl_chan_bounded(-1, 4);
    CHECK(!is_ok(r) && err_tag(r) == 0 && err_field(r) == -1); // InvalidCapacity(-1)
    fl_drop(r);
    r = fl_chan_bounded(0, 0);
    CHECK(!is_ok(r) && err_tag(r) == 1 && err_field(r) == 0); // InvalidWaiterLimit(0)
    fl_drop(r);
    r = fl_chan_bounded(1, -2);
    CHECK(!is_ok(r) && err_tag(r) == 1 && err_field(r) == -2);
    fl_drop(r);

    // capacity > 0 with no waiters: blocking waits refuse, try_* works.
    Pair p = bounded(1, 0);
    r = fl_chan_receive(fl_copy(p.rx));
    CHECK(!is_ok(r) && err_tag(r) == 1); // ReceiveWaitersFull
    fl_drop(r);
    r = fl_chan_send_value_s(fl_copy(p.tx), 5);
    CHECK(is_ok(r));
    fl_drop(r);
    r = fl_chan_send_value_s(fl_copy(p.tx), 6);
    CHECK(!is_ok(r) && err_tag(r) == 1 && err_field(r) == 6); // SendWaitersFull(6)
    fl_drop(r);
    r = fl_chan_try_receive(fl_copy(p.rx));
    CHECK(is_ok(r) && fl_field_borrow(r, 0) == 5);
    fl_drop(r);
    fl_drop(p.tx);
    fl_drop(p.rx);
}

static void test_fifo_and_close(void) {
    int before = atomic_load(&released);
    Pair p = bounded(3, 8);
    for (Word i = 1; i <= 3; i++) {
        Word r = fl_chan_try_send_value_m(fl_copy(p.tx), payload(i));
        CHECK(is_ok(r));
        fl_drop(r);
    }
    Word r = fl_chan_try_send_value_m(fl_copy(p.tx), payload(4));
    CHECK(!is_ok(r) && err_tag(r) == 0 && id_of(err_field(r)) == 4); // TrySendFull(4)
    fl_drop(r);
    r = fl_chan_receive(fl_copy(p.rx));
    CHECK(is_ok(r) && id_of(fl_field_borrow(r, 0)) == 1);
    fl_drop(r);
    // Dropping the last Sender closes sending after the buffer drains.
    fl_drop(p.tx);
    r = fl_chan_receive(fl_copy(p.rx));
    CHECK(is_ok(r) && id_of(fl_field_borrow(r, 0)) == 2);
    fl_drop(r);
    // Dropping the last Receiver releases what is still buffered.
    CHECK(atomic_load(&released) == before + 3);
    fl_drop(p.rx);
    CHECK(atomic_load(&released) == before + 4);

    // close_receiver wakes a parked sender with its value.
    p = bounded(0, 4);
    Args a = {p.tx, payload(9), 0};
    Job j;
    spawn(&j, op_send, &a, -1, 0);
    while (atomic_load(&probed) == 0) sleep_ms(1);
    sleep_ms(5);
    fl_chan_close_receiver(fl_copy(p.rx));
    r = join(&j);
    CHECK(!is_ok(r) && err_tag(r) == 0 && id_of(err_field(r)) == 9); // SendClosed(value)
    fl_drop(r);
    fl_drop(p.tx);
    fl_drop(p.rx);
    atomic_store(&probed, 0);
}

// Pause the receiver after its probe, before it registers, then race an
// ordinary send and an ordinary close against it. The arbiter holds both
// out, so neither is lost.
static void test_probe_to_registration(void) {
    for (int closing = 0; closing < 2; closing++) {
        Pair p = bounded(0, 4);
        Args ra = {p.rx, 0, 0}, sa = {p.tx, payload(21), 0};
        Job receiver, other;
        spawn(&receiver, op_receive, &ra, FL_PAUSE_PROBED, 0);
        await_pause();
        spawn(&other, closing ? op_close_sender : op_send, &sa, -1, 0);
        sleep_ms(20);
        CHECK(!atomic_load(&other.done)); // blocked on the arbiter
        release_pause();
        Word got = join(&receiver), sent = join(&other);
        if (closing) {
            CHECK(!is_ok(got) && err_tag(got) == 0); // ReceiveClosed
            fl_drop(sa.value);
        } else {
            CHECK(is_ok(got) && id_of(fl_field_borrow(got, 0)) == 21);
            CHECK(is_ok(sent));
            fl_drop(sent);
        }
        fl_drop(got);
        fl_drop(p.tx);
        fl_drop(p.rx);
    }
}

// A rendezvous commit pauses between validating its parked peer and
// committing it, past the peer's deadline. The peer's timer must see the
// commit and report success, not a timeout.
static void test_validation_to_commit(void) {
    Pair p = bounded(0, 4);
    Args sa = {p.tx, payload(31), 30};
    Job sender;
    atomic_store(&probed, 0);
    spawn(&sender, op_send_within, &sa, -1, 0);
    while (atomic_load(&probed) == 0) sleep_ms(1);
    sleep_ms(5);
    pause_point = FL_PAUSE_VALIDATED;
    pause_hold_ms = 80;
    Word got = fl_chan_receive(fl_copy(p.rx));
    pause_hold_ms = 0;
    Word sent = join(&sender);
    CHECK(is_ok(got) && id_of(fl_field_borrow(got, 0)) == 31);
    CHECK(is_ok(sent));
    fl_drop(got);
    fl_drop(sent);
    fl_drop(p.tx);
    fl_drop(p.rx);
}

// A timed-out waiter pauses before retaking the arbiter. The channel wins
// meanwhile; the waiter must see the commit, and nothing may deadlock.
static void test_timer_drain(void) {
    Pair p = bounded(0, 4);
    Args sa = {p.tx, payload(41), 10};
    Job sender;
    spawn(&sender, op_send_within, &sa, FL_PAUSE_TIMER, 0);
    await_pause();
    Word got = fl_chan_receive(fl_copy(p.rx));
    release_pause();
    Word sent = join(&sender);
    CHECK(is_ok(got) && id_of(fl_field_borrow(got, 0)) == 41);
    CHECK(is_ok(sent));
    fl_drop(got);
    fl_drop(sent);
    // Without a peer the same pause ends in TimedSendTimeout with the value.
    sa.value = payload(42);
    spawn(&sender, op_send_within, &sa, FL_PAUSE_TIMER, 0);
    await_pause();
    release_pause();
    sent = join(&sender);
    CHECK(!is_ok(sent) && err_tag(sent) == 2 && id_of(err_field(sent)) == 42);
    fl_drop(sent);
    fl_drop(p.tx);
    fl_drop(p.rx);
}

// The notifier pauses after unlocking, holding a waiter reference, while
// the waiter times out, sees the commit and retires. The late signal must
// land on live memory (ASan) and the waiter must report the value.
static void test_notifier_vs_retire(void) {
    Pair p = bounded(0, 4);
    Args ra = {p.rx, 0, 0};
    Job receiver;
    atomic_store(&probed, 0);
    spawn(&receiver, op_receive, &ra, -1, 0);
    while (atomic_load(&probed) == 0) sleep_ms(1);
    sleep_ms(5);
    pause_point = FL_PAUSE_NOTIFY;
    pause_hold_ms = 30;
    Word sent = fl_chan_send_value_m(fl_copy(p.tx), payload(51));
    pause_hold_ms = 0;
    Word got = join(&receiver);
    CHECK(is_ok(sent) && is_ok(got) && id_of(fl_field_borrow(got, 0)) == 51);
    fl_drop(sent);
    fl_drop(got);
    fl_drop(p.tx);
    fl_drop(p.rx);

    // Reply cells: the waiter times out during the notifier's pause, but
    // respond committed first, so it takes the value.
    Word cell = fl_chan_oneshot();
    Word reply = fl_copy(fl_field_borrow(cell, 0)), wait = fl_copy(fl_field_borrow(cell, 1));
    fl_drop(cell);
    Args aa = {wait, 0, 20};
    Job waiter;
    spawn(&waiter, op_await, &aa, -1, 0);
    sleep_ms(5);
    pause_point = FL_PAUSE_NOTIFY;
    pause_hold_ms = 60;
    Word answered = fl_chan_respond_value_s(fl_copy(reply), 7);
    pause_hold_ms = 0;
    got = join(&waiter);
    CHECK(is_ok(answered) && is_ok(got) && fl_field_borrow(got, 0) == 7);
    fl_drop(answered);
    fl_drop(got);
    fl_drop(reply);
    fl_drop(wait);
}

// ---- Reply cells -----------------------------------------------------------

typedef struct { Word reply, wait; } Cell;
static Cell oneshot(void) {
    Word c = fl_chan_oneshot();
    Cell out = {fl_copy(fl_field_borrow(c, 0)), fl_copy(fl_field_borrow(c, 1))};
    fl_drop(c);
    return out;
}
static Word await_tag(Word wait, Word ms) {
    Word r = fl_chan_await_reply(fl_copy(wait), ms);
    Word tag = is_ok(r) ? -1 : err_tag(r);
    fl_drop(r);
    return tag;
}
static Word respond_tag(Word reply, Word value) {
    Word r = fl_chan_respond_value_m(fl_copy(reply), value);
    Word tag = is_ok(r) ? -1 : err_tag(r);
    fl_drop(r);
    return tag;
}
enum { TIMED_OUT, ABANDONED, CANCELLED, ALREADY_AWAITED, INVALID_TIMEOUT, WAIT_CAPACITY_FULL };
enum { ALREADY_SETTLED, RECEIVER_GONE };

static void test_reply_table(void) {
    int before = atomic_load(&released);
    Word value, managed;
    // respond (Pending, Unclaimed), then await and try_take.
    Cell c = oneshot();
    CHECK(fl_chan_try_take(c.wait, &value, &managed) == FL_TAKE_PENDING);
    CHECK(respond_tag(c.reply, payload(1)) == -1);
    CHECK(respond_tag(c.reply, payload(2)) == ALREADY_SETTLED);
    CHECK(fl_chan_try_take(c.wait, &value, &managed) == FL_TAKE_OK && managed && id_of(value) == 1);
    fl_drop(value);
    CHECK(fl_chan_try_take(c.wait, &value, &managed) == FL_TAKE_ALREADY_TAKEN);
    CHECK(await_tag(c.wait, 0) == ALREADY_AWAITED);
    fl_drop(c.reply);
    fl_drop(c.wait);
    CHECK(atomic_load(&released) == before + 2);

    // Negative timeout and zero timeout: the second retires the claim.
    c = oneshot();
    CHECK(await_tag(c.wait, -3) == INVALID_TIMEOUT);
    CHECK(await_tag(c.wait, 0) == TIMED_OUT);
    CHECK(await_tag(c.wait, 5) == CANCELLED);
    CHECK(fl_chan_try_take(c.wait, &value, &managed) == FL_TAKE_CANCELLED);
    CHECK(respond_tag(c.reply, payload(3)) == RECEIVER_GONE);
    CHECK(respond_tag(c.reply, payload(4)) == ALREADY_SETTLED); // producer now Abandoned
    fl_drop(c.reply);
    fl_drop(c.wait);

    // A timeout while parked also retires the claim permanently.
    c = oneshot();
    CHECK(await_tag(c.wait, 5) == TIMED_OUT);
    CHECK(respond_tag(c.reply, payload(5)) == RECEIVER_GONE);
    fl_drop(c.reply);
    fl_drop(c.wait);

    // cancel_awaiter disposes an uncollected answer once.
    c = oneshot();
    int answered = atomic_load(&released);
    CHECK(respond_tag(c.reply, payload(6)) == -1);
    fl_chan_cancel_awaiter(fl_copy(c.wait));
    CHECK(atomic_load(&released) == answered + 1);
    CHECK(await_tag(c.wait, 0) == CANCELLED);
    fl_drop(c.reply);
    fl_drop(c.wait);

    // Abandon, and the last Reply drop, while Unclaimed.
    c = oneshot();
    fl_chan_abandon(fl_copy(c.reply));
    CHECK(fl_chan_try_take(c.wait, &value, &managed) == FL_TAKE_ABANDONED);
    CHECK(await_tag(c.wait, 0) == ALREADY_AWAITED);
    fl_drop(c.reply);
    fl_drop(c.wait);
    c = oneshot();
    fl_drop(c.reply);
    CHECK(await_tag(c.wait, 0) == ABANDONED);
    fl_drop(c.wait);

    // Parked waiter: try_take cannot steal from it; abandon, cancel and
    // the last producer drop wake it with their own errors.
    for (int how = 0; how < 4; how++) {
        c = oneshot();
        Args a = {c.wait, 0, 10000};
        Job waiter;
        spawn(&waiter, op_await, &a, -1, 0);
        sleep_ms(20);
        CHECK(fl_chan_try_take(c.wait, &value, &managed) == FL_TAKE_ALREADY_TAKEN);
        CHECK(await_tag(c.wait, 0) == ALREADY_AWAITED);
        Word expect = -1;
        if (how == 0) fl_chan_abandon(fl_copy(c.reply)), expect = ABANDONED;
        if (how == 1) fl_drop(c.reply), c.reply = 0, expect = ABANDONED;
        if (how == 2) fl_chan_cancel_awaiter(fl_copy(c.wait)), expect = CANCELLED;
        if (how == 3) CHECK(respond_tag(c.reply, payload(7)) == -1);
        Word got = join(&waiter);
        if (expect < 0) {
            CHECK(is_ok(got) && id_of(fl_field_borrow(got, 0)) == 7);
        } else CHECK(!is_ok(got) && err_tag(got) == expect);
        fl_drop(got);
        if (c.reply) fl_drop(c.reply);
        fl_drop(c.wait);
    }
    // The last Awaiter drop cancels a later respond.
    c = oneshot();
    fl_drop(c.wait);
    CHECK(respond_tag(c.reply, payload(8)) == RECEIVER_GONE);
    fl_drop(c.reply);
}

// ---- Pool jobs: cancellation and replacement workers ----------------------

typedef struct {
    Word tx;
    int abandoned;
    Word result;
} PoolSend;

static void pool_send(void *p) {
    PoolSend *s = p;
    s->result = fl_chan_send_value_m(fl_copy(s->tx), payload(61));
    s->abandoned = (int)fl_task_abandoned();
    if (s->abandoned) s->result = 0;
}

// Cancellation after a committed rendezvous: the transfer stands, the
// sender leaves abnormally without a second release of its value.
static void test_cancel_after_commit(void) {
    Pair p = bounded(0, 4);
    PoolSend s = {.tx = p.tx};
    FlGroup *g = fl_group_new();
    atomic_store(&probed, 0);
    CHECK(fl_group_start(g, pool_send, &s));
    while (atomic_load(&probed) == 0) sleep_ms(1);
    sleep_ms(5);
    pause_point = FL_PAUSE_VALIDATED;
    pause_hold_ms = 30;
    cancel_at_pause = g; // lands while the receiver holds the commit
    int before = atomic_load(&released);
    Word got = fl_chan_receive(fl_copy(p.rx));
    pause_hold_ms = 0;
    fl_group_join(g);
    CHECK(is_ok(got) && id_of(fl_field_borrow(got, 0)) == 61);
    CHECK(s.abandoned && atomic_load(&released) == before);
    fl_drop(got);
    fl_drop(p.tx);
    fl_drop(p.rx);
}

typedef struct {
    Word endpoint;
    int abandoned;
} PoolRecv;

static void pool_receive(void *p) {
    PoolRecv *r = p;
    Word got = fl_chan_receive(fl_copy(r->endpoint));
    r->abandoned = (int)fl_task_abandoned();
    if (!r->abandoned) fl_drop(got);
}

static void test_cancel_parked(void) {
    Pair p = bounded(0, 4);
    PoolRecv r = {.endpoint = p.rx};
    FlGroup *g = fl_group_new();
    atomic_store(&probed, 0);
    CHECK(fl_group_start(g, pool_receive, &r));
    while (atomic_load(&probed) == 0) sleep_ms(1);
    sleep_ms(5);
    fl_group_cancel(g);
    fl_group_join(g);
    CHECK(r.abandoned);
    // The cancelled registration is gone: a try_send finds no receiver.
    Word t = fl_chan_try_send_value_s(fl_copy(p.tx), 1);
    CHECK(!is_ok(t) && err_tag(t) == 0); // TrySendFull
    fl_drop(t);
    fl_drop(p.tx);
    fl_drop(p.rx);
}

// DESIGN §18: more parked producers than the pool has stacks. Every one
// must park at once before the consumer takes anything, which needs a
// replacement thread per parked worker.
enum { Producers = 32 };
typedef struct {
    Word tx;
    Word id;
    Word result;
    atomic_int done;
} Producer;

static void produce(void *p) {
    Producer *x = p;
    x->result = fl_chan_send_value_m(fl_copy(x->tx), payload(x->id));
    atomic_store_explicit(&x->done, 1, memory_order_release);
}

static void test_more_waiters_than_stacks(void) {
    Pair p = bounded(0, Producers);
    Producer ps[Producers];
    FlGroup *g = fl_group_new();
    atomic_store(&probed, 0);
    for (int i = 0; i < Producers; i++) {
        ps[i] = (Producer){.tx = p.tx, .id = 100 + i};
        CHECK(fl_group_start(g, produce, &ps[i]));
    }
    for (int spins = 0; atomic_load(&probed) < Producers && spins < 5000; spins++) sleep_ms(1);
    CHECK(atomic_load(&probed) == Producers);
    long seen = 0;
    for (int i = 0; i < Producers; i++) {
        Word got = fl_chan_receive(fl_copy(p.rx));
        CHECK(is_ok(got));
        if (is_ok(got)) seen += id_of(fl_field_borrow(got, 0));
        fl_drop(got);
    }
    fl_group_join(g);
    long expect = 0;
    for (int i = 0; i < Producers; i++) {
        expect += 100 + i;
        CHECK(is_ok(ps[i].result));
        fl_drop(ps[i].result);
    }
    CHECK(seen == expect);
    fl_drop(p.tx);
    fl_drop(p.rx);
}

// Runs in a child with FLINT_MAX_WAIT_THREADS=2: the third parked worker
// is refused before it registers, and its value comes back.
typedef struct {
    Word endpoint;
    Word result;
} Refused;

static void await_refused(void *p) {
    Refused *r = p;
    r->result = fl_chan_await_reply(fl_copy(r->endpoint), 10000);
}

static int capacity_child(void) {
    Pair p = bounded(0, 8);
    Producer ps[4];
    FlGroup *g = fl_group_new();
    for (int i = 0; i < 4; i++) {
        ps[i] = (Producer){.tx = p.tx, .id = 200 + i};
        CHECK(fl_group_start(g, produce, &ps[i]));
    }
    for (int spins = 0; atomic_load(&probed) < 4 && spins < 5000; spins++) sleep_ms(1);
    sleep_ms(20);
    int refused = 0;
    for (int i = 0; i < 4; i++) {
        // Either parked (not done yet) or SendWaitCapacityFull(value).
        if (atomic_load_explicit(&ps[i].done, memory_order_acquire) && !is_ok(ps[i].result) && err_tag(ps[i].result) == 2) refused++;
    }
    CHECK(refused == 2);
    for (int i = 0; i < 2; i++) {
        Word got = fl_chan_receive(fl_copy(p.rx));
        CHECK(is_ok(got));
        fl_drop(got);
    }
    fl_group_join(g);
    for (int i = 0; i < 4; i++) fl_drop(ps[i].result);

    // await_reply refused before registration keeps the claim Unclaimed.
    Cell c = oneshot();
    Pair hold = bounded(0, 8);
    Producer parked[2] = {{.tx = hold.tx, .id = 1}, {.tx = hold.tx, .id = 2}};
    g = fl_group_new();
    atomic_store(&probed, 0);
    for (int i = 0; i < 2; i++) CHECK(fl_group_start(g, produce, &parked[i]));
    for (int spins = 0; atomic_load(&probed) < 2 && spins < 5000; spins++) sleep_ms(1);
    sleep_ms(20);
    Refused r = {.endpoint = c.wait};
    FlGroup *h = fl_group_new();
    CHECK(fl_group_start(h, await_refused, &r));
    fl_group_join(h);
    CHECK(!is_ok(r.result) && err_tag(r.result) == WAIT_CAPACITY_FULL);
    fl_drop(r.result);
    CHECK(respond_tag(c.reply, payload(9)) == -1);
    CHECK(await_tag(c.wait, 0) == -1);
    for (int i = 0; i < 2; i++) {
        Word got = fl_chan_receive(fl_copy(hold.rx));
        fl_drop(got);
    }
    fl_group_join(g);
    for (int i = 0; i < 2; i++) fl_drop(parked[i].result);
    fl_drop(c.reply);
    fl_drop(c.wait);
    fl_drop(hold.tx);
    fl_drop(hold.rx);
    fl_drop(p.tx);
    fl_drop(p.rx);
    return failures != 0;
}

#define RUN(test)                                \
    do {                                         \
        if (getenv("CHANNEL_TRACE")) fprintf(stderr, "%s\n", #test); \
        test();                                  \
    } while (0)

int main(int argc, char **argv) {
    // A lost wakeup would hang; fail instead, in the parent and the child.
    alarm(120);
    fl_chan_pause = hook;
    if (argc > 1 && !strcmp(argv[1], "--capacity")) return capacity_child();
    // Fork before any pool thread exists, so the child reads its own limit.
    pid_t child = fork();
    if (child == 0) {
        setenv("FLINT_MAX_WAIT_THREADS", "2", 1);
        execl("/proc/self/exe", argv[0], "--capacity", (char *)NULL);
        _exit(127);
    }
    RUN(test_limits);
    RUN(test_fifo_and_close);
    RUN(test_probe_to_registration);
    RUN(test_validation_to_commit);
    RUN(test_timer_drain);
    RUN(test_notifier_vs_retire);
    RUN(test_reply_table);
    RUN(test_cancel_after_commit);
    RUN(test_cancel_parked);
    RUN(test_more_waiters_than_stacks);
    int status = 0;
    waitpid(child, &status, 0);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    if (failures) fprintf(stderr, "%d channel check(s) failed\n", failures);
    return failures != 0;
}
