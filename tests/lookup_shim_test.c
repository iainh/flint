// Standalone check of examples/lookup/c. From the repository root, with
// n=examples/lookup/c:
//   cc -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined -pthread
//      -I$n $n/connection.c $n/loopback.c src/reactor.c $n/lookup_shim.c
//      tests/lookup_shim_test.c -lsqlite3 -o /tmp/lookup_shim_test
// On Windows, drop the sanitizers and -pthread and link sqlite3 and ws2_32.
//
// Two plain threads stand in for the flint/actor native owners that
// examples/lookup/src/lookup.fl starts: each opens its connection, runs one
// request at a time, keeps one unread completion in its only slot and
// signals the wake descriptor. Stopping one calls the gate interrupt, as
// the scope does. tests/lookup.py runs the real owners.
#define _GNU_SOURCE
#include "../examples/lookup/c/platform.h"
#include "../examples/lookup/c/connection.h"
#include "../examples/lookup/c/lookup_shim.h"
#include "../examples/lookup/c/reactor.h"
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
#include <dirent.h>
#include <unistd.h>
#endif

static int failures;
#define CHECK(c) do { if (!(c)) { fprintf(stderr, "%s:%d: CHECK(%s)\n", __FILE__, __LINE__, #c); failures++; } } while (0)

// Sockets are kernel handles on Windows, so the handle count catches leaks.
static int open_fds(void) {
#ifdef _WIN32
    DWORD n = 0;
    GetProcessHandleCount(GetCurrentProcess(), &n);
    return (int)n;
#else
    DIR *d = opendir("/proc/self/fd");
    int n = 0;
    for (struct dirent *e; (e = readdir(d));) n += e->d_name[0] != '.';
    closedir(d);
    return n;
#endif
}

static double seconds(void) { return fl_now_ns() / 1e9; }

typedef struct {
    fl_mutex lock;
    fl_cond changed;
    fl_thread thread;
    int64_t gate;
    FlSocket wake;
    int queued, busy, stop, opened; // busy: a request or unread completion
    int64_t index, id, hold;
    atomic_int cancel;
    int done;
    int64_t status; // lookup_db_query's result
    char text[64];
    int64_t close_rc;
} Owner;

FL_THREAD_FN(owner_main) {
    Owner *o = data;
    int64_t db = lookup_db_open(o->gate);
    fl_mutex_lock(&o->lock);
    o->opened = db ? 1 : -1;
    fl_cond_signal(&o->changed);
    while (db) {
        while (!o->queued && !o->stop) fl_cond_wait(&o->changed, &o->lock);
        if (o->stop) break;
        o->queued = 0;
        int64_t id = o->id, hold = o->hold;
        fl_mutex_unlock(&o->lock);
        int64_t status = lookup_db_query(db, id, hold, (int64_t)(intptr_t)&o->cancel);
        char text[64] = {0};
        for (int64_t i = 0; status == 0 && i < lookup_db_text_len(db) && i < 63; i++)
            text[i] = (char)lookup_db_text_byte(db, i);
        fl_mutex_lock(&o->lock);
        o->status = status;
        memcpy(o->text, text, sizeof text);
        o->done = 1;
        fl_wake(o->wake);
    }
    fl_mutex_unlock(&o->lock);
    if (db) o->close_rc = lookup_db_close(db);
    return FL_THREAD_RETURN;
}

static int owner_start(Owner *o, int64_t gate, FlSocket wake) {
    memset(o, 0, sizeof *o);
    fl_mutex_init(&o->lock);
    fl_cond_init(&o->changed);
    o->gate = gate;
    o->wake = wake;
    if (fl_thread_start(&o->thread, owner_main, o)) abort();
    fl_mutex_lock(&o->lock);
    while (!o->opened) fl_cond_wait(&o->changed, &o->lock);
    int ok = o->opened == 1;
    fl_mutex_unlock(&o->lock);
    return ok;
}

// Capacity 1 counts the unread completion, as actor.try_submit_native does.
static int owner_submit(Owner *o, int64_t index, int64_t id, int64_t hold) {
    fl_mutex_lock(&o->lock);
    int ok = !o->busy;
    if (ok) {
        o->busy = o->queued = 1;
        o->index = index, o->id = id, o->hold = hold;
        atomic_store(&o->cancel, 0);
        fl_cond_signal(&o->changed);
    }
    fl_mutex_unlock(&o->lock);
    return ok;
}

// 1 with *status and *index filled when a completion was waiting.
static int owner_take(Owner *o, int64_t *index, int64_t *status, char *text) {
    fl_mutex_lock(&o->lock);
    int ok = o->done;
    if (ok) {
        *index = o->index, *status = o->status;
        if (text) memcpy(text, o->text, sizeof o->text);
        o->done = o->busy = 0;
    }
    fl_mutex_unlock(&o->lock);
    return ok;
}

// The scope's shutdown: stop admission, interrupt gate(), join.
static int64_t owner_stop(Owner *o) {
    fl_mutex_lock(&o->lock);
    o->stop = 1;
    fl_cond_signal(&o->changed);
    fl_mutex_unlock(&o->lock);
    ((void (*)(void *))(intptr_t)lookup_gate_interrupt())((void *)(intptr_t)o->gate);
    fl_thread_join(o->thread);
    fl_cond_destroy(&o->changed);
    fl_mutex_destroy(&o->lock);
    return o->close_rc;
}

// Stand-in for task.map with FLINT_WORKERS=1: one worker thread converts
// while the held owner thread may still be blocked inside gate().
typedef struct { int64_t *items; int n, offset; } Batch;
FL_THREAD_FN(convert) {
    Batch *b = data;
    for (int i = 0; i < b->n; i++) b->items[i] += b->offset;
    return FL_THREAD_RETURN;
}
static void map_on_worker(int64_t *items, int n, int offset) {
    fl_thread worker;
    Batch b = {items, n, offset};
    if (fl_thread_start(&worker, convert, &b)) abort();
    fl_thread_join(worker);
}

enum { Opened = 1, Received, Held, Converted, Finished };

static int burst(int64_t h, Owner *held, Owner *regular) {
    int held_done = 0;
    for (;;) {
        int64_t index, status;
        char text[64];
        if (!held_done && owner_take(held, &index, &status, NULL)) {
            if (status != 1 || !lookup_reply_cancelled(h)) return 0;
            held_done = 1;
        }
        for (;;) {
            int64_t next;
            while ((next = lookup_next(h)) >= 0) {
                if (!owner_submit(regular, next, lookup_id(h, next), 0)) {
                    lookup_defer(h);
                    break;
                }
                if (!lookup_submitted(h)) return 0;
            }
            if (next == -2) return 0;
            if (!owner_take(regular, &index, &status, text)) break;
            if (status != 0 || !lookup_reply_begin(h, index)) return 0;
            for (const char *c = text; *c; c++)
                if (!lookup_reply_push(h, (unsigned char)*c)) return 0;
            if (!lookup_reply_end(h)) return 0;
        }
        if (!lookup_release_when_ready(h)) return 0;
        int64_t done = lookup_done(h);
        if (done == 1) return 1;
        if (done < 0 || !lookup_drive(h)) return 0;
    }
}

// lookup.fl's call sequence. Returns the handle on success and 0 after
// freeing it on failure; *reached names the last step that succeeded.
// stop_early stops both owners right after the held one enters gate().
static int64_t exchange(const int64_t *keys, int n, int64_t cancel, int offset, int *reached, int stop_early) {
    *reached = 0;
    int64_t h = lookup_begin(cancel);
    if (!h) return 0;
    for (int i = 0; i < n; i++)
        if (!lookup_push_key(h, keys[i])) goto fail;
    if (!lookup_open(h)) goto fail;
    *reached = Opened;
    Owner held, regular;
    FlSocket wake = (FlSocket)lookup_wake(h);
    int started = owner_start(&held, lookup_gate(h, 0), wake);
    started = owner_start(&regular, lookup_gate(h, 1), wake) && started;
    int ok = started && lookup_receive_all(h);
    if (ok) {
        *reached = Received;
        int64_t id = lookup_key(h, cancel);
        map_on_worker(&id, 1, offset);
        ok = owner_submit(&held, cancel, id, 1);
        int64_t rc = 0, index, status;
        while (ok && !(rc = lookup_drive_held(h))) ok = !owner_take(&held, &index, &status, NULL);
        ok = ok && rc == 1 && lookup_cancelled(h);
    }
    if (ok) {
        *reached = Held;
        atomic_store(&held.cancel, 1);
        if (stop_early) ok = 0;
    }
    if (ok) {
        int64_t rest[64];
        int m = 0;
        for (int i = 0; i < n; i++) if (i != cancel) rest[m++] = lookup_key(h, i);
        map_on_worker(rest, m, offset);
        for (int i = 0, j = 0; ok && i < n; i++)
            if (i != cancel) ok = lookup_set_converted_id(h, i, rest[j++]);
        if (ok) *reached = Converted;
        ok = ok && burst(h, &held, &regular) && lookup_finish(h);
    }
    // Leaving the scope on success or failure stops both owners.
    int64_t a = owner_stop(&held), b = owner_stop(&regular);
    CHECK(a == 0 && b == 0);
    if (!ok) goto fail;
    *reached = Finished;
    return h;
fail:
    lookup_free(h);
    return 0;
}

static int reply_is(int64_t h, int64_t i, const char *want) {
    int64_t len = lookup_reply_len(h, i);
    if (lookup_reply_is_cancelled(h, i) != 0 || len != (int64_t)strlen(want)) return 0;
    for (int64_t k = 0; k < len; k++)
        if (lookup_reply_byte(h, i, k) != (unsigned char)want[k]) return 0;
    return lookup_reply_byte(h, i, len) == -1;
}

static void self_test(void) {
    int64_t keys[10] = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9};
    int reached;
    int64_t h = exchange(keys, 10, 0, 1, &reached, 0);
    CHECK(h && reached == Finished);
    if (!h) return;
    CHECK(lookup_reply_count(h) == 10);
    CHECK(lookup_reply_is_cancelled(h, 0) == 1);
    for (int i = 1; i < 10; i++) {
        char want[16];
        snprintf(want, sizeof want, "user-%d", i + 1);
        CHECK(reply_is(h, i, want));
    }
    CHECK(lookup_reply_len(h, 0) == 0 && lookup_reply_byte(h, 0, 0) == -1);
    CHECK(lookup_live(h) == 0);
    CHECK(lookup_deferred(h) > 0);
    CHECK(lookup_elapsed(h) > 0);
    lookup_free(h);
    CHECK(lookup_reply_count(h) == -1 && lookup_live(h) == -1);
}

FL_THREAD_FN(parallel_self_test) {
    (void)data;
    self_test();
    return FL_THREAD_RETURN;
}

// The held request need not be the first, and ids need not follow keys.
static void alternate_cancel(void) {
    int reached;
    int64_t h = exchange((int64_t[]){4, 6, 1}, 3, 1, 2, &reached, 0);
    CHECK(h && reached == Finished);
    if (!h) return;
    CHECK(lookup_reply_count(h) == 3);
    CHECK(reply_is(h, 0, "user-6"));
    CHECK(lookup_reply_is_cancelled(h, 1) == 1);
    CHECK(reply_is(h, 2, "user-3"));
    CHECK(lookup_live(h) == 0 && lookup_elapsed(h) > 0 && lookup_deferred(h) >= 0);
    lookup_free(h);
}

// Each failure, including one with the held owner parked in gate(), must
// unwind well inside the 10 s stall guard.
static void rejected(const int64_t *keys, int n, int64_t cancel, int want_reached, int stop_early) {
    int reached;
    double start = seconds();
    CHECK(exchange(keys, n, cancel, 1, &reached, stop_early) == 0);
    CHECK(reached == want_reached);
    CHECK(seconds() - start < 2);
}

static void misuse(void) {
    CHECK(lookup_begin(-1) == 0 && lookup_begin(64) == 0);
    CHECK(!lookup_push_key(0, 1) && !lookup_receive_all(12345) && !lookup_finish(-7));
    CHECK(lookup_reply_count(0) == -1 && lookup_reply_byte(0, 0, 0) == -1);
    CHECK(lookup_wake(0) == -1 && lookup_gate(0, 0) == 0 && lookup_next(0) == -2);
    lookup_free(0);
    lookup_free(987654321);

    // More than 64 keys fails the session; later steps fail too.
    int64_t h = lookup_begin(0);
    for (int i = 0; i < 64; i++) CHECK(lookup_push_key(h, i));
    CHECK(!lookup_push_key(h, 64));
    CHECK(!lookup_open(h));
    lookup_free(h);

    // An empty request list, or cancel_index past it, cannot open.
    h = lookup_begin(0);
    CHECK(!lookup_open(h));
    lookup_free(h);
    h = lookup_begin(2);
    CHECK(lookup_push_key(h, 0) && lookup_push_key(h, 1) && !lookup_open(h));
    lookup_free(h);

    // Steps out of order fail, tear the session down and stay failed.
    h = lookup_begin(0);
    CHECK(lookup_push_key(h, 0) && lookup_push_key(h, 1));
    CHECK(!lookup_receive_all(h));
    CHECK(!lookup_open(h) && lookup_wake(h) == -1);
    lookup_free(h);

    // A gate index other than 0 or 1 is refused without failing the session.
    h = lookup_begin(0);
    CHECK(lookup_push_key(h, 0) && lookup_open(h));
    CHECK(lookup_gate(h, 2) == 0 && lookup_gate(h, -1) == 0 && lookup_gate(h, 1) != 0);
    CHECK(lookup_wake(h) >= 0);
    // Cancelling before the held lookup has entered gate() fails.
    CHECK(!lookup_cancelled(h) && lookup_wake(h) == -1);
    lookup_free(h);
}

int main(void) {
#ifdef _WIN32
    self_test();
#else
    alarm(60); // an owner stuck in gate() fails instead of hanging
#endif
    int fds = open_fds();
    for (int i = 0; i < 10; i++) self_test();
    CHECK(open_fds() == fds);

    fl_thread threads[4];
    for (int i = 0; i < 4; i++) CHECK(!fl_thread_start(&threads[i], parallel_self_test, NULL));
    for (int i = 0; i < 4; i++) fl_thread_join(threads[i]);
    CHECK(open_fds() == fds);

    for (int i = 0; i < 5; i++) alternate_cancel();
    CHECK(open_fds() == fds);

    rejected((int64_t[]){6, 99, 2}, 3, 1, Received, 0);  // held row missing
    rejected((int64_t[]){6, 0, 99}, 3, 0, Converted, 0); // regular row missing
    rejected((int64_t[]){6, 0, 1}, 3, 0, Held, 1);       // stopped inside gate()
    CHECK(lookup_statements_live() == 0);
    CHECK(open_fds() == fds);

    misuse();
    CHECK(open_fds() == fds);

    // Never freed: the atexit reaper frees the session without a hang.
    int64_t h = lookup_begin(0);
    CHECK(lookup_push_key(h, 0) && lookup_open(h));

    printf("%s (%d failures)\n", failures ? "FAIL" : "PASS", failures);
    return failures != 0;
}
