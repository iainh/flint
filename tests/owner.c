// cc -std=c11 -pthread -DFLINT_SQL_OWNER tests/owner.c tests/sqlite.c examples/directory/c/sqlite_shim.c examples/lookup/c/connection.c src/reactor.c -lsqlite3 -ldl -o test-owner
#define _DEFAULT_SOURCE
#include "../examples/directory/c/sqlite_shim.h"
#include "../examples/lookup/c/connection.h"
#include "../examples/lookup/c/gate.h"
#include <sqlite3.h>
#include <stdatomic.h>
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <unistd.h>

extern _Thread_local const char *sqlite_owner_faults;
extern _Thread_local int sqlite_expect_busy;
static pthread_barrier_t opened;

static void input(const char *text) {
    sql_in_reset();
    while (*text) assert(sql_in_push(*text++));
}

static void *close_probe(void *faults) {
    input(":memory:");
    assert(sql_open() == SQL_OK);
    int64_t db = sql_last_handle();
    input("SELECT 7");
    assert(sql_prepare(db) == SQL_OK);
    int64_t stmt = sql_last_handle();
    // Both owners must have set their fault policy before either closes.
    sqlite_owner_faults = faults;
    int rc = pthread_barrier_wait(&opened);
    assert(rc == 0 || rc == PTHREAD_BARRIER_SERIAL_THREAD);
    if (!faults) {
        sqlite_expect_busy = 1;
        assert(sql_close(db) == SQL_CLEANUP_FAILED);
        assert(!sqlite_expect_busy);
        assert(sql_query_string(stmt) == SQL_OK);
        assert(sql_out_len() == 1 && sql_out_byte(0) == '7');
    }
    assert(sql_finalize(stmt) == SQL_OK);
    assert(sql_close(db) == (faults ? SQL_CLEANUP_FAILED : SQL_OK));
    return NULL;
}

// eventfd(2) coalesces writes. Count notifications, not poll returns.
static void wait_for(int fd, uint64_t remaining) {
    struct pollfd p = { .fd = fd, .events = POLLIN };
    while (remaining) {
        assert(poll(&p, 1, 5000) == 1);
        uint64_t count;
        assert(read(fd, &count, sizeof count) == sizeof count);
        assert(count <= remaining);
        remaining -= count;
    }
}

// Each connection belongs to the thread that opened it, as a flint/actor
// native owner's setup does. tests/sqlite.c asserts that affinity.
typedef struct {
    int64_t gate, db;
    atomic_int cancel;
    int64_t status;
    const char *faults;
    int busy;
    int64_t close_rc;
} Owner;

static pthread_barrier_t both, done;

static void wait_both(void) {
    int rc = pthread_barrier_wait(&both);
    assert(rc == 0 || rc == PTHREAD_BARRIER_SERIAL_THREAD);
}

static char *text(int64_t db) {
    int64_t n = lookup_db_text_len(db);
    char *s = malloc((size_t)n + 1);
    for (int64_t i = 0; i < n; i++) s[i] = (char)lookup_db_text_byte(db, i);
    s[n] = 0;
    assert(lookup_db_text_byte(db, n) == -1);
    return s;
}

// The held owner parks inside gate(). Cancellation alone never lets it
// return; the interrupt the scope calls at shutdown does.
static void *held(void *arg) {
    Owner *o = arg;
    o->db = lookup_db_open(o->gate);
    assert(o->db);
    wait_both();
    o->status = lookup_db_query(o->db, 1, 1, (int64_t)(intptr_t)&o->cancel);
    // Connection is a struct whose first member is its sqlite3 handle.
    // Leave a live statement so the first close is a genuine SQLITE_BUSY.
    sqlite3_stmt *stmt;
    assert(sqlite3_prepare_v2(*(sqlite3 **)(intptr_t)o->db, "SELECT 1", -1, &stmt, NULL) == SQLITE_OK);
    sqlite_expect_busy = 1;
    o->close_rc = lookup_db_close(o->db);
    assert(!sqlite_expect_busy);
    return NULL;
}

// Meanwhile the other connection answers, misses and cancels requests.
static void *regular(void *arg) {
    Owner *o = arg;
    o->db = lookup_db_open(o->gate);
    assert(o->db);
    wait_both();
    for (int id = 2; id <= 10; id++) {
        assert(lookup_db_query(o->db, id, 0, (int64_t)(intptr_t)&o->cancel) == 0);
        char expected[16], *got = text(o->db);
        snprintf(expected, sizeof expected, "user-%d", id);
        assert(!strcmp(got, expected));
        free(got);
    }
    // Truncating this missing id to 32 bits would find user 1.
    assert(lookup_db_query(o->db, INT64_C(4294967297), 0, (int64_t)(intptr_t)&o->cancel) == -1);
    atomic_store(&o->cancel, 1);
    assert(lookup_db_query(o->db, 3, 0, (int64_t)(intptr_t)&o->cancel) == 1);
    int rc = pthread_barrier_wait(&done);
    assert(rc == 0 || rc == PTHREAD_BARRIER_SERIAL_THREAD);
    sqlite_owner_faults = "close";
    o->close_rc = lookup_db_close(o->db);
    return NULL;
}

int main(void) {
    alarm(15);
    pthread_t busy, failed;
    assert(!pthread_barrier_init(&opened, NULL, 2));
    assert(!pthread_create(&busy, NULL, close_probe, NULL));
    assert(!pthread_create(&failed, NULL, close_probe, "close"));
    assert(!pthread_join(busy, NULL) && !pthread_join(failed, NULL));
    assert(!pthread_barrier_destroy(&opened));

    int fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    assert(fd >= 0);
    LookupGate *gates[2] = {lookup_gate_new(fd), lookup_gate_new(fd)};
    Owner a = {.gate = (int64_t)(intptr_t)gates[0]}, b = {.gate = (int64_t)(intptr_t)gates[1]};
    void (*interrupt)(void *) = (void (*)(void *))(intptr_t)lookup_gate_interrupt();
    assert(!pthread_barrier_init(&both, NULL, 3) && !pthread_barrier_init(&done, NULL, 2));
    pthread_t ta, tb;
    assert(!pthread_create(&ta, NULL, held, &a) && !pthread_create(&tb, NULL, regular, &b));
    wait_both();
    wait_for(fd, 1);
    assert(lookup_gate_entered(a.gate) && lookup_gate_live(a.gate) == 1 && lookup_statements_live() >= 1);
    atomic_store(&a.cancel, 1);
    usleep(20000);
    assert(lookup_gate_entered(a.gate) && lookup_gate_live(a.gate) == 1);
    // ROADMAP 0.8: the other connection finishes with the first still in C.
    int rc = pthread_barrier_wait(&done);
    assert(rc == 0 || rc == PTHREAD_BARRIER_SERIAL_THREAD);
    assert(lookup_gate_entered(a.gate));
    interrupt(gates[0]);
    assert(!pthread_join(ta, NULL) && !pthread_join(tb, NULL));
    assert(a.status == 1 && !lookup_gate_live(a.gate) && !lookup_gate_entered(a.gate));
    assert(!lookup_statements_live());
    // A genuine SQLITE_BUSY is finalized and retried; an injected failure
    // reaches the caller as SQLite's numeric code.
    assert(a.close_rc == SQLITE_OK && b.close_rc == SQLITE_IOERR);
    assert(!pthread_barrier_destroy(&both) && !pthread_barrier_destroy(&done));
    lookup_gate_free(gates[0]);
    lookup_gate_free(gates[1]);
    assert(close(fd) == 0);
}
