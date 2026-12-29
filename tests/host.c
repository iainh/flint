// cc -std=c11 -pthread -DFLINT_NO_MAIN tests/host.c src/host.c src/runtime.c -o test-host
#define _POSIX_C_SOURCE 200809L
#include "../src/host.h"
#include "../src/rt.h"
#undef NDEBUG
#include <assert.h>
#include <pthread.h>
#include <stdlib.h>
#include <unistd.h>

static FlHost *a, *b;
static FlContext *nine, *seventeen, *worker;
static pthread_barrier_t gate;

static void meet(void) {
    int rc = pthread_barrier_wait(&gate);
    assert(rc == 0 || rc == PTHREAD_BARRIER_SERIAL_THREAD);
}

static Word make(Word n) { return fl_make(0, 1, 0, &n); }
static Word forbidden(Word n) { (void)n; abort(); }

static Word hour(Word box) {
    Word n = fl_field(box, 0);
    fl_drop(box);
    return n;
}

static Word second(Word box) {
    assert(fl_host_active(a) == 2);
    return hour(box);
}

static Word hold(Word box) {
    Word out;
    assert(fl_host_call(a, worker, &out, second) == 0 && out == 23);
    // The nested return must not release the outer frame's permit.
    meet();
    meet();
    assert(fl_host_call(a, worker, &out, forbidden) == 2 && out == 23);
    return hour(box);
}

static void *run(void *unused) {
    (void)unused;
    Word out = -1;
    assert(fl_host_call(a, nine, &out, forbidden) == 4 && out == -1);
    assert(fl_host_drop(a, nine) == 4);
    assert(fl_host_create(a, 23, &worker, make) == 0);
    assert(fl_host_call(a, worker, &out, hold) == 0 && out == 23);
    assert(fl_host_drop(a, worker) == 0);
    return NULL;
}

static Word nested(Word box) {
    Word out = -1;
    FlContext *ctx = nine;
    assert(fl_host_call(b, seventeen, &out, forbidden) == 3 && out == -1);
    assert(fl_host_create(b, 19, &ctx, forbidden) == 3 && ctx == nine);
    assert(fl_host_active(b) == 0);
    assert(fl_host_create(a, 11, &ctx, make) == 0);
    assert(fl_host_call(a, ctx, &out, second) == 0 && out == 11);
    assert(fl_host_drop(a, ctx) == 0);
    return hour(box);
}

static void *delayed_adapter(void *unused) {
    (void)unused;
    FlContext *ctx;
    assert(fl_host_create(a, 7, &ctx, make) == 0);
    // ROADMAP 0.9: pause after foreign dispatch, before runtime admission.
    meet();
    meet();
    Word out = -1;
    assert(fl_host_call(a, ctx, &out, forbidden) == 2 && out == -1);
    assert(fl_host_drop(a, ctx) == 0);
    return NULL;
}

static Word shutdown(Word n) {
    fl_host_close(b);
    assert(fl_host_active(b) == 1 && fl_host_free(b) == 1);
    return make(n);
}

int main(void) {
    alarm(15);
    assert(!fl_host_new(0));
    assert(pthread_barrier_init(&gate, NULL, 2) == 0);
    b = fl_host_new(1);
    assert(b && fl_host_free(b) == 1);
    assert(fl_host_create(b, 17, &seventeen, make) == 0);
    for (unsigned permits = 1; permits <= 2; permits++) {
        a = fl_host_new(permits);
        assert(a && fl_host_create(a, 9, &nine, make) == 0);
        Word out = -1;
        assert(fl_host_call(a, seventeen, &out, forbidden) == 3 && out == -1);
        assert(fl_host_drop(a, seventeen) == 3);
        assert(fl_host_call(a, nine, &out, nested) == 0 && out == 9);
        assert(fl_host_call(b, seventeen, &out, hour) == 0 && out == 17);

        pthread_t thread;
        assert(pthread_create(&thread, NULL, run, NULL) == 0);
        meet();
        assert(fl_host_active(a) == 1);
        FlContext *ctx = nine;
        if (permits == 1) {
            assert(fl_host_call(a, nine, &out, forbidden) == 1 && out == 17);
            assert(fl_host_create(a, 7, &ctx, forbidden) == 1 && ctx == nine);
        } else {
            assert(fl_host_call(a, nine, &out, second) == 0 && out == 9);
        }
        fl_host_close(a);
        assert(fl_host_active(a) == 1 && fl_host_free(a) == 1);
        assert(fl_host_create(a, 7, &ctx, forbidden) == 2 && ctx == nine);
        meet();
        assert(pthread_join(thread, NULL) == 0);
        assert(fl_host_active(a) == 0 && fl_host_free(a) == 1);
        assert(fl_host_drop(a, nine) == 0 && fl_host_free(a) == 0);
    }
    a = fl_host_new(1);
    pthread_t adapter;
    assert(a && pthread_create(&adapter, NULL, delayed_adapter, NULL) == 0);
    meet();
    assert(fl_host_active(a) == 0);
    fl_host_close(a);
    meet();
    assert(pthread_join(adapter, NULL) == 0);
    assert(fl_host_free(a) == 0);
    assert(pthread_barrier_destroy(&gate) == 0);
    assert(fl_host_drop(b, seventeen) == 0);
    // No existing registration protects b during this factory's shutdown.
    FlContext *last;
    assert(fl_host_create(b, 31, &last, shutdown) == 0);
    assert(fl_host_free(b) == 1);
    assert(fl_host_drop(b, last) == 0 && fl_host_free(b) == 0);
}
