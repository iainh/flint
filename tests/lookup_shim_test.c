// Standalone check of examples/lookup/c. From the repository root, with
// n=examples/lookup/c:
//   cc -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined -pthread
//      -I$n $n/owner.c $n/loopback.c $n/reactor.c $n/lookup_shim.c
//      tests/lookup_shim_test.c -lsqlite3 -o /tmp/lookup_shim_test
// On Windows, drop the sanitizers and -pthread and link sqlite3 and ws2_32.
#define _GNU_SOURCE
#include "../examples/lookup/c/platform.h"
#include "../examples/lookup/c/lookup_shim.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
#include <dirent.h>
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

// Stand-in for task.map with FLINT_WORKERS=1: one worker thread converts
// while the SQLite owner thread may still be blocked inside gate().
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

enum { Received = 1, Submitted, Converted, Finished };

// The Flint module's call sequence. Returns the handle on success and 0
// after freeing it on failure; *reached names the last step that succeeded.
static int64_t exchange(const int64_t *keys, int n, int64_t cancel, int offset, int *reached) {
    *reached = 0;
    int64_t h = lookup_begin(cancel);
    if (!h) return 0;
    for (int i = 0; i < n; i++)
        if (!lookup_push_key(h, keys[i])) goto fail;
    if (!lookup_receive_all(h)) goto fail;
    *reached = Received;
    int64_t held = lookup_key(h, cancel);
    map_on_worker(&held, 1, offset);
    if (!lookup_submit_held_and_cancel(h, held)) goto fail;
    *reached = Submitted;
    int64_t rest[64];
    int m = 0;
    for (int i = 0; i < n; i++) if (i != cancel) rest[m++] = lookup_key(h, i);
    map_on_worker(rest, m, offset);
    for (int i = 0, j = 0; i < n; i++)
        if (i != cancel && !lookup_set_converted_id(h, i, rest[j++])) goto fail;
    *reached = Converted;
    if (!lookup_finish(h)) goto fail;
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
    int64_t h = exchange(keys, 10, 0, 1, &reached);
    CHECK(h && reached == Finished);
    if (!h) return;
    int ok = 0, cancelled = 0;
    CHECK(lookup_reply_count(h) == 10);
    for (int i = 0; i < 10; i++) {
        char want[16];
        snprintf(want, sizeof want, "user-%d", i + 1);
        if (lookup_reply_is_cancelled(h, i) == 1) cancelled += i == 0;
        else ok += reply_is(h, i, want);
    }
    CHECK(ok == 9 && cancelled == 1);
    CHECK(lookup_reply_len(h, 0) == 0 && lookup_reply_byte(h, 0, 0) == -1);
    CHECK(lookup_live(h) == 0);
    CHECK(lookup_deferred(h) > 0);
    CHECK(lookup_elapsed(h) > 0);
    lookup_free(h);
    CHECK(lookup_reply_count(h) == -1 && lookup_live(h) == -1);
}

FL_THREAD_FN(parallel_self_test) {
    (void)data;
    for (int i = 0; i < 5; i++) self_test();
    return FL_THREAD_RETURN;
}

static void alternate_cancel(void) {
    int reached;
    int64_t h = exchange((int64_t[]){6, 0, 2}, 3, 1, 1, &reached);
    CHECK(h && reached == Finished);
    if (!h) return;
    CHECK(lookup_reply_count(h) == 3);
    CHECK(reply_is(h, 0, "user-7"));
    CHECK(lookup_reply_is_cancelled(h, 1) == 1);
    CHECK(reply_is(h, 2, "user-3"));
    CHECK(lookup_live(h) == 0 && lookup_elapsed(h) > 0 && lookup_deferred(h) >= 0);
    lookup_free(h);
}

// Each failure must unwind well inside the 10 s stall guard.
static void rejected(const int64_t *keys, int n, int want_reached) {
    int reached;
    double start = seconds();
    CHECK(exchange(keys, n, 1, 1, &reached) == 0);
    CHECK(reached == want_reached);
    CHECK(seconds() - start < 2);
}

static void abandon_inside_gate(void) {
    int64_t h = lookup_begin(0);
    for (int i = 0; i < 3; i++) CHECK(lookup_push_key(h, i));
    CHECK(lookup_receive_all(h));
    CHECK(lookup_submit_held_and_cancel(h, lookup_key(h, 0) + 1));
    double start = seconds();
    lookup_free(h); // opens gate() and joins both owner threads
    CHECK(seconds() - start < 2);
    CHECK(!lookup_finish(h) && lookup_key(h, 0) == 0);
}

static void misuse(void) {
    CHECK(lookup_begin(-1) == 0 && lookup_begin(64) == 0);
    CHECK(!lookup_push_key(0, 1) && !lookup_receive_all(12345) && !lookup_finish(-7));
    CHECK(lookup_reply_count(0) == -1 && lookup_reply_byte(0, 0, 0) == -1);
    lookup_free(0);
    lookup_free(987654321);

    // More than 64 keys fails the session; later steps fail too.
    int64_t h = lookup_begin(0);
    for (int i = 0; i < 64; i++) CHECK(lookup_push_key(h, i));
    CHECK(!lookup_push_key(h, 64));
    CHECK(!lookup_receive_all(h));
    lookup_free(h);

    // Empty request lists are rejected.
    h = lookup_begin(0);
    CHECK(!lookup_receive_all(h));
    lookup_free(h);

    // Steps out of order fail and tear the session down.
    h = lookup_begin(0);
    CHECK(lookup_push_key(h, 0) && lookup_push_key(h, 1));
    CHECK(!lookup_finish(h));
    CHECK(!lookup_receive_all(h));
    lookup_free(h);

    // The held index, a duplicate id or an id out of range fails.
    for (int bad = 0; bad < 3; bad++) {
        h = lookup_begin(0);
        for (int i = 0; i < 3; i++) CHECK(lookup_push_key(h, i));
        CHECK(lookup_receive_all(h));
        CHECK(lookup_submit_held_and_cancel(h, 1));
        if (bad == 0) CHECK(!lookup_set_converted_id(h, 0, 1));
        if (bad == 1) {
            CHECK(lookup_set_converted_id(h, 1, 2));
            CHECK(!lookup_set_converted_id(h, 1, 2));
        }
        if (bad == 2) CHECK(!lookup_set_converted_id(h, 3, 4));
        CHECK(!lookup_finish(h));
        lookup_free(h);
    }

    // Finishing before every id is present fails without stalling.
    h = lookup_begin(0);
    for (int i = 0; i < 3; i++) CHECK(lookup_push_key(h, i));
    CHECK(lookup_receive_all(h));
    CHECK(lookup_submit_held_and_cancel(h, 1));
    CHECK(lookup_set_converted_id(h, 1, 2));
    CHECK(!lookup_finish(h));
    lookup_free(h);
}

static void parallel(void) {
    fl_thread threads[4];
    for (int i = 0; i < 4; i++) CHECK(!fl_thread_start(&threads[i], parallel_self_test, NULL));
    for (int i = 0; i < 4; i++) fl_thread_join(threads[i]);
}

#ifdef _WIN32
// Windows counts handles the system opens on first use of threads and
// Winsock, and its thread pool grows and shrinks on its own. Take the
// baseline after warming both up and allow a little drift: a leaked
// exchange leaves several sockets per request, far more than the slack.
enum { Slack = 16 };
#define SAME_FDS() do { int now = open_fds(); if (now > fds + Slack || now < fds - Slack) \
    fprintf(stderr, "handles: %d, baseline %d\n", now, fds); CHECK(now <= fds + Slack && now >= fds - Slack); } while (0)
#else
#define SAME_FDS() CHECK(open_fds() == fds)
#endif

int main(void) {
#ifdef _WIN32
    self_test();
    parallel();
#endif
    int fds = open_fds();
    for (int i = 0; i < 10; i++) self_test();
    SAME_FDS();

    parallel();
    SAME_FDS();

    for (int i = 0; i < 5; i++) alternate_cancel();
    SAME_FDS();

    rejected((int64_t[]){6, 99, 2}, 3, Received); // held row missing
    rejected((int64_t[]){6, 0, 99}, 3, Converted); // regular row missing
    rejected((int64_t[]){6}, 1, 0);                // cancel_index >= count
    SAME_FDS();

    abandon_inside_gate();
    misuse();
    SAME_FDS();

    // Never freed: the atexit reaper must open gate() so exit does not hang.
    int64_t h = lookup_begin(0);
    CHECK(lookup_push_key(h, 0) && lookup_receive_all(h));
    CHECK(lookup_submit_held_and_cancel(h, 1));

    printf("%s (%d failures)\n", failures ? "FAIL" : "PASS", failures);
    return failures != 0;
}
