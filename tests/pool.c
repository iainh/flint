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

// DESIGN §18: only a pool job lends a permit before parking elsewhere.
static void park(void *ctx) {
    int *result = ctx;
    *result = fl_group_park_begin();
    if (*result == 2) fl_group_park_end();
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
    refusal(n);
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
