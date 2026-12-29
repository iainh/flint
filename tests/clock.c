// Link with the generated clock library, -Ibuild -Iexamples/clock -pthread -lsqlite3.
#define _POSIX_C_SOURCE 200809L
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <pthread.h>
#include <sqlite3.h>
#include <stdint.h>
#include <unistd.h>
#include "clock.h"
#include "clock_sqlite.h"

struct binding {
    clock_runtime *runtime;
    clock_context *context;
};

static void *foreign_thread(void *arg) {
    struct binding *b = arg;
    int64_t out = -1;
    assert(clock_hour(b->runtime, b->context, &out) == clock_wrong_thread && out == -1);
    assert(clock_context_drop(b->runtime, b->context) == clock_wrong_thread);
    return NULL;
}

// DESIGN: A C callback enters the runtime that registered it. Refusal
// neither initializes the result nor consumes the owner's context.
static void refusals(void) {
    clock_runtime *a = clock_runtime_new(1), *b = clock_runtime_new(1);
    assert(a && b && a != b);
    assert(clock_runtime_free(a) != 0); // Even an empty runtime must close first.
    struct binding binding = { .runtime = a };
    assert(clock_fixed(a, 9, &binding.context) == 0 && binding.context);
    int64_t out = -1;
    assert(clock_hour(b, binding.context, &out) == clock_wrong_runtime && out == -1);
    assert(clock_context_drop(b, binding.context) == clock_wrong_runtime);
    pthread_t thread;
    assert(pthread_create(&thread, NULL, foreign_thread, &binding) == 0);
    assert(pthread_join(thread, NULL) == 0);
    assert(clock_hour(a, binding.context, &out) == 0 && out == 9);

    clock_runtime_close(a);
    out = -1;
    assert(clock_hour(a, binding.context, &out) == clock_closing && out == -1);
    clock_context *sentinel = binding.context;
    assert(clock_fixed(a, 17, &sentinel) == clock_closing && sentinel == binding.context);
    assert(clock_context_drop(a, binding.context) == 0);
    clock_runtime_close(b);
    assert(clock_runtime_free(a) == 0 && clock_runtime_free(b) == 0);
}

struct owner {
    clock_runtime *runtime;
    int64_t hour;
    int close_during_step;
    unsigned destroyed;
};

static pthread_barrier_t gate;

static void rendezvous(void) {
    int rc = pthread_barrier_wait(&gate);
    assert(rc == 0 || rc == PTHREAD_BARRIER_SERIAL_THREAD);
}

static void before_entry(void *arg) {
    pthread_t *owner = arg;
    assert(pthread_equal(*owner, pthread_self()));
    rendezvous(); // Both adapters are inside sqlite3_step, before admission.
    rendezvous(); // Neither may enter until the host releases this round.
}

static void *run_owner(void *arg) {
    struct owner *o = arg;
    pthread_t self = pthread_self();
    sqlite3 *db;
    assert(sqlite3_open(":memory:", &db) == SQLITE_OK);
    assert(register_hour(db, o->runtime, o->hour, 0, &o->destroyed, before_entry, &self) == SQLITE_OK);
    for (int round = 0; round < 2; ++round) {
        sqlite3_stmt *stmt;
        assert(sqlite3_prepare_v2(db, "SELECT hour()", -1, &stmt, NULL) == SQLITE_OK);
        if (round == 1 && o->close_during_step) {
            assert(sqlite3_step(stmt) == SQLITE_ABORT);
            // https://sqlite.org/c3ref/finalize.html repeats the last step error.
            assert(sqlite3_finalize(stmt) == SQLITE_ABORT);
        } else {
            assert(sqlite3_step(stmt) == SQLITE_ROW);
            assert(sqlite3_column_int64(stmt, 0) == o->hour);
            assert(sqlite3_step(stmt) == SQLITE_DONE);
            assert(sqlite3_finalize(stmt) == SQLITE_OK);
        }
    }

    // Only this owner dispatches. After the final step returns, no adapter
    // can still be approaching entry, but SQLite still owns the registration.
    if (!o->close_during_step) clock_runtime_close(o->runtime);
    assert(clock_runtime_active(o->runtime) == 0 && o->destroyed == 0);
    assert(clock_runtime_free(o->runtime) != 0);
    // https://sqlite.org/c3ref/create_function.html: close invokes xDestroy.
    assert(sqlite3_close(db) == SQLITE_OK && o->destroyed == 1);
    return NULL;
}

int main(void) {
    alarm(15); // Bound a broken rendezvous, never order the threads by time.
    refusals();
    struct owner a = { .runtime = clock_runtime_new(1), .hour = 9, .close_during_step = 1 };
    struct owner b = { .runtime = clock_runtime_new(1), .hour = 17 };
    assert(a.runtime && b.runtime && a.runtime != b.runtime);
    assert(pthread_barrier_init(&gate, NULL, 3) == 0);
    pthread_t first, second;
    assert(pthread_create(&first, NULL, run_owner, &a) == 0);
    assert(pthread_create(&second, NULL, run_owner, &b) == 0);
    rendezvous();
    rendezvous(); // Control: both registrations must work concurrently.

    // ROADMAP 0.9: zero admitted calls does not mean foreign dispatch has
    // stopped. Close only A during the last dispatch; B must still return 17.
    rendezvous();
    assert(clock_runtime_active(a.runtime) == 0 && clock_runtime_active(b.runtime) == 0);
    clock_runtime_close(a.runtime);
    assert(clock_runtime_active(a.runtime) == 0 && a.destroyed == 0);
    rendezvous();
    assert(pthread_join(first, NULL) == 0 && pthread_join(second, NULL) == 0);
    assert(pthread_barrier_destroy(&gate) == 0);
    assert(a.destroyed == 1 && b.destroyed == 1);
    assert(clock_runtime_free(a.runtime) == 0 && clock_runtime_free(b.runtime) == 0);
    alarm(0);
    return 0;
}
