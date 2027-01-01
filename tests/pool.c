// cc -std=c11 -pthread tests/pool.c src/pool.c -o test-pool
// clang --target=x86_64-pc-windows-msvc tests/pool.c src/pool.c -o test-pool.exe
#define _POSIX_C_SOURCE 200809L
#include "../src/pool.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <stdatomic.h>
#include <stdlib.h>
#ifndef _WIN32
#include <sys/wait.h>
#endif
#include "compat.h"

static void increment(void *ctx) {
    ++*(int *)ctx;
}

static compat_barrier barrier;
static _Thread_local int in_parent;

// DESIGN §18: every permit is occupied. Neither the older sibling nor an
// unrelated queued parent may run on this stack during the targeted wait.
static void parent(void *ctx) {
    assert(!in_parent);
    in_parent = 1;
    compat_barrier_wait(&barrier);
    FlGroup *g = fl_group_new();
    int first = 0, second = 0, third = 0;
    assert(g && fl_group_start(g, increment, &first));
    assert(fl_group_start(g, increment, &second));
    fl_group_wait(g, &second);
    assert(!first && second == 1);
    assert(fl_group_start(g, increment, &third));
    assert(fl_group_join(g));
    assert(first == 1 && third == 1);
    compat_barrier_wait(&barrier);
    in_parent = 0;
    increment(ctx);
}

static atomic_int entered, helped, released;

static void grandchild(void *ctx) {
    assert(in_parent);
    increment(ctx);
    helped = 1;
}

static void blocked(void *ctx) {
    FlGroup *g = fl_group_new();
    int result = 0;
    assert(g && fl_group_start(g, grandchild, &result));
    entered = 1;
    while (!released) sched_yield();
    assert(fl_group_join(g) && result == 1);
    increment(ctx);
}

static void release(void *ctx) {
    assert(!in_parent);
    released = 1;
    increment(ctx);
}

// Both permits are taken. The parent must help the claimed child's subtree,
// then lend its permit so the spare stack can run the independent release.
static void lend(void *ctx) {
    in_parent = 1;
    FlGroup *g = fl_group_new();
    int child = 0;
    assert(g && fl_group_start(g, blocked, &child));
    while (!entered) sched_yield();
    fl_group_wait(g, &child);
    assert(child == 1 && fl_group_join(g));
    in_parent = 0;
    increment(ctx);
}

static void skipped(void *ctx) {
    (void)ctx;
    abort();
}

typedef struct {
    const int *input;
    int cleanup;
} Borrow;

static void borrow(void *ctx) {
    Borrow *b = ctx;
    FlGroup *nested = fl_group_new();
    assert(nested);
    compat_barrier_wait(&barrier);
    while (!fl_group_cancelled(nested)) sched_yield();
    assert(!fl_group_join(nested));
    b->cleanup += *b->input;
}

// ROADMAP 0.7: exhaust actual admission capacity only after every borrower
// has entered. No queued callback may run, including the refused attempt.
static void refusal(int n) {
    int *input = malloc(sizeof *input);
    assert(input);
    *input = 19;
    Borrow b[2];
    FlGroup *g = fl_group_new();
    assert(g && !compat_barrier_init(&barrier, n + 1));
    for (int i = 0; i < n; i++) {
        b[i] = (Borrow){ .input = input };
        assert(fl_group_start(g, borrow, &b[i]));
    }
    compat_barrier_wait(&barrier);
    static char contexts[65537];
    size_t i = 0;
    while (i < sizeof contexts && fl_group_start(g, skipped, &contexts[i])) i++;
    assert(i > 0 && i < sizeof contexts && fl_group_cancelled(g));
    fl_group_wait(g, &contexts[0]);
    assert(!fl_group_join(g));
    free(input);
    for (int j = 0; j < n; j++) assert(b[j].cleanup == 19);
    compat_barrier_destroy(&barrier);
}

// Cancelling one child reaches its own nested groups and outer-cancels
// their joins, but leaves its sibling and the parent group alone.
static atomic_int loser_status, winner_ran;

static void loser(void *ctx) {
    (void)ctx;
    while (!fl_group_current_cancelled()) fl_group_yield();
    FlGroup *nested = fl_group_new();
    assert(nested && fl_group_cancelled(nested));
    atomic_store(&loser_status, fl_group_join_status(nested));
}

static void winner(void *ctx) {
    FlGroup *g = ctx;
    assert(!fl_group_current_cancelled());
    fl_group_cancel_child(g, &loser_status);
    atomic_store(&winner_ran, 1);
}

// DESIGN §17: the current job sees the earliest deadline of its ancestors.
static void deadlines(void *ctx) {
    int64_t *seen = ctx;
    seen[0] = fl_group_current_deadline();
    FlGroup *inner = fl_group_new();
    assert(inner);
    fl_group_set_deadline(inner, seen[1]);
    assert(fl_group_start(inner, increment, &seen[2]));
    assert(fl_group_join(inner));
}

static void inherited(void *ctx) {
    int64_t *seen = ctx;
    seen[3] = fl_group_current_deadline();
}

static void sole_child(void) {
    FlGroup *g = fl_group_new();
    assert(g);
    assert(fl_group_start(g, loser, &loser_status));
    assert(fl_group_start(g, winner, g));
    assert(fl_group_join_status(g) == FL_GROUP_OK);
    assert(atomic_load(&winner_ran) && atomic_load(&loser_status) == FL_GROUP_OUTER_CANCELLED);
    assert(!fl_group_current_deadline());
    int64_t seen[4] = {0, 500, 0, 0};
    g = fl_group_new();
    fl_group_set_deadline(g, 900);
    assert(fl_group_start(g, deadlines, seen));
    assert(fl_group_join(g) && seen[0] == 900 && seen[2] == 1);
    FlGroup *outer = fl_group_new();
    fl_group_set_deadline(outer, 300);
    assert(fl_group_start(outer, inherited, seen));
    assert(fl_group_join(outer) && seen[3] == 300);
}

// DESIGN §18: only a pool job lends a permit before parking elsewhere.
static void park(void *ctx) {
    int *result = ctx;
    *result = fl_group_park_begin();
    if (*result == 2) fl_group_park_end();
}

// Every permit belongs to a job that yields until the parked job resumes.
static atomic_int yielders, resumed;

static void yield_until_resumed(void *ctx) {
    yielders++;
    while (!resumed) fl_group_yield();
    increment(ctx);
}

static void resume_among_yielders(void *ctx) {
    assert(fl_group_park_begin() == 2);
    while (yielders < fl_workers()) sched_yield();
    fl_group_park_end();
    resumed = 1;
    increment(ctx);
}

// The first job yields to one that polls for its result. The rest also
// poll, for a job queued behind them all. Each needs a stack of its own.
static atomic_int first_done, last_done;

static void yield_once(void *ctx) {
    fl_group_yield();
    first_done = 1;
    increment(ctx);
}

static void poll_both(void *ctx) {
    while (!first_done || !last_done) fl_group_yield();
    increment(ctx);
}

static void finish_last(void *ctx) {
    last_done = 1;
    increment(ctx);
}

static void test(int n) {
    alarm(30);
    assert(!setenv("FLINT_WORKERS", n == 1 ? "1" : "2", 1));
    assert(fl_workers() == n);
    assert(!compat_barrier_init(&barrier, n));
    FlGroup *g = fl_group_new();
    int results[512] = {0};
    for (int i = 0; i < 512; i++) assert(g && fl_group_start(g, parent, &results[i]));
    assert(fl_group_join(g));
    for (int i = 0; i < 512; i++) assert(results[i] == 1);
    compat_barrier_destroy(&barrier);
    if (n == 2) {
        g = fl_group_new();
        int a = 0, b = 0;
        assert(g && fl_group_start(g, lend, &a));
        while (!helped) sched_yield();
        assert(fl_group_start(g, release, &b));
        while (!released) sched_yield();
        assert(fl_group_join(g) && a == 1 && b == 1);
    }
    assert(fl_group_park_begin() == 1);
    int parked = 0;
    g = fl_group_new();
    assert(g && fl_group_start(g, park, &parked));
    assert(fl_group_join(g) && parked == 2);
    int woke = 0, yielded[2] = {0};
    g = fl_group_new();
    assert(g && fl_group_start(g, resume_among_yielders, &woke));
    for (int i = 0; i < n; i++) assert(fl_group_start(g, yield_until_resumed, &yielded[i]));
    assert(fl_group_join(g) && woke == 1);
    for (int i = 0; i < n; i++) assert(yielded[i] == 1);
    int polled[14] = {0};
    g = fl_group_new();
    assert(g && fl_group_start(g, yield_once, &polled[0]));
    for (int i = 1; i < 13; i++) assert(fl_group_start(g, poll_both, &polled[i]));
    assert(fl_group_start(g, finish_last, &polled[13]));
    assert(fl_group_join(g));
    for (int i = 0; i < 14; i++) assert(polled[i] == 1);
    refusal(n);
    sole_child();
}

int main(int argc, char **argv) {
    // Configure the process-wide pool independently before creating threads.
    // Windows has no fork, so it reruns this executable for each width.
    if (argc == 2) {
        test(atoi(argv[1]));
        return 0;
    }
    for (int n = 1; n <= 2; n++) {
#ifdef _WIN32
        assert(_spawnl(_P_WAIT, argv[0], argv[0], n == 1 ? "1" : "2", NULL) == 0);
#else
        pid_t pid = fork();
        assert(pid >= 0);
        if (!pid) {
            test(n);
            return 0;
        }
        int status;
        assert(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && !WEXITSTATUS(status));
#endif
    }
    return 0;
}
