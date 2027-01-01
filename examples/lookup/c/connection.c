#define _POSIX_C_SOURCE 200809L
#include "connection.h"
#include "gate.h"
#include "reactor.h"
#include <sqlite3.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct LookupGate {
    fl_mutex lock;
    fl_cond changed;
    FlSocket wake;
    int entered, stopping;
    atomic_int live;
};

typedef struct {
    sqlite3 *db;
    LookupGate *gate;
    char *text;
    size_t len;
} Connection;

static atomic_long statements;

LookupGate *lookup_gate_new(FlSocket wake) {
    LookupGate *g = calloc(1, sizeof *g);
    if (!g) return NULL;
    fl_mutex_init(&g->lock);
    fl_cond_init(&g->changed);
    g->wake = wake;
    atomic_init(&g->live, 0);
    return g;
}

void lookup_gate_free(LookupGate *g) {
    if (!g) return;
    fl_cond_destroy(&g->changed);
    fl_mutex_destroy(&g->lock);
    free(g);
}

// flint/actor calls this at most once, from the thread stopping the owner.
static void interrupt(void *data) {
    LookupGate *g = data;
    fl_mutex_lock(&g->lock);
    g->stopping = 1;
    fl_cond_signal(&g->changed); // only the owner thread waits
    fl_mutex_unlock(&g->lock);
}

int64_t lookup_gate_interrupt(void) { return (int64_t)(intptr_t)interrupt; }

int64_t lookup_gate_entered(int64_t gate) {
    LookupGate *g = (LookupGate *)(intptr_t)gate;
    fl_mutex_lock(&g->lock);
    int entered = g->entered;
    fl_mutex_unlock(&g->lock);
    return entered;
}

void lookup_gate_release(int64_t gate) {
    LookupGate *g = (LookupGate *)(intptr_t)gate;
    fl_mutex_lock(&g->lock);
    g->entered = 0;
    fl_cond_signal(&g->changed);
    fl_mutex_unlock(&g->lock);
}

int64_t lookup_gate_live(int64_t gate) { return atomic_load(&((LookupGate *)(intptr_t)gate)->live); }

int64_t lookup_statements_live(void) { return atomic_load(&statements); }

static void gate_function(sqlite3_context *ctx, int argc, sqlite3_value **argv) {
    (void)argc;
    (void)argv;
    LookupGate *g = sqlite3_user_data(ctx);
    fl_mutex_lock(&g->lock);
    g->entered = 1;
    fl_wake(g->wake);
    while (g->entered && !g->stopping) fl_cond_wait(&g->changed, &g->lock);
    g->entered = 0;
    fl_mutex_unlock(&g->lock);
    sqlite3_result_int(ctx, 1);
}

int64_t lookup_db_open(int64_t gate) {
    Connection *c = calloc(1, sizeof *c);
    if (!c) return 0;
    c->gate = (LookupGate *)(intptr_t)gate;
    const char *seed = "CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT NOT NULL);"
        "WITH RECURSIVE ids(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM ids WHERE i<10) "
        "INSERT INTO users SELECT i, 'user-' || i FROM ids";
    int opened = sqlite3_open(":memory:", &c->db) == SQLITE_OK;
    if (opened && sqlite3_exec(c->db, seed, NULL, NULL, NULL) == SQLITE_OK &&
        sqlite3_create_function(c->db, "gate", 0, SQLITE_UTF8, c->gate, gate_function, NULL, NULL) == SQLITE_OK)
        return (int64_t)(intptr_t)c;
    // sqlite.org/c3ref/open.html: release the handle even when open fails.
    sqlite3_close(c->db);
    free(c);
    return 0;
}

// DESIGN §17, sqlite.org/c3ref/progress_handler.html: a request can
// interrupt the VM but cannot make an active C callback return.
static int cancelled(void *flag) { return atomic_load((atomic_int *)flag) != 0; }

int64_t lookup_db_query(int64_t db, int64_t id, int64_t hold, int64_t cancel) {
    Connection *c = (Connection *)(intptr_t)db;
    atomic_int *flag = (atomic_int *)(intptr_t)cancel;
    free(c->text);
    c->text = NULL;
    c->len = 0;
    if (atomic_load(flag)) return 1;
    sqlite3_stmt *stmt = NULL;
    const char *sql = "SELECT name FROM users WHERE id = ?1 AND CASE WHEN ?2 THEN gate() ELSE 1 END";
    if (sqlite3_prepare_v2(c->db, sql, -1, &stmt, NULL) != SQLITE_OK) return -1;
    atomic_store(&c->gate->live, 1);
    atomic_fetch_add(&statements, 1);
    sqlite3_progress_handler(c->db, 1, cancelled, flag);
    int found = sqlite3_bind_int64(stmt, 1, id) == SQLITE_OK && sqlite3_bind_int(stmt, 2, hold != 0) == SQLITE_OK &&
        sqlite3_step(stmt) == SQLITE_ROW;
    if (found) {
        // sqlite.org/c3ref/column_blob.html: finalize invalidates the row.
        const unsigned char *name = sqlite3_column_text(stmt, 0);
        if (name && (c->text = malloc(strlen((const char *)name) + 1))) {
            c->len = strlen((const char *)name);
            memcpy(c->text, name, c->len + 1);
        }
    }
    sqlite3_progress_handler(c->db, 0, NULL, NULL);
    int finalized = sqlite3_finalize(stmt) == SQLITE_OK;
    atomic_fetch_sub(&statements, 1);
    atomic_store(&c->gate->live, 0);
    if (atomic_load(flag)) return 1;
    return found && finalized && c->text ? 0 : -1;
}

int64_t lookup_db_text_len(int64_t db) { return (int64_t)((Connection *)(intptr_t)db)->len; }

int32_t lookup_db_text_byte(int64_t db, int64_t index) {
    Connection *c = (Connection *)(intptr_t)db;
    return index >= 0 && (size_t)index < c->len ? (unsigned char)c->text[index] : -1;
}

int64_t lookup_db_close(int64_t db) {
    Connection *c = (Connection *)(intptr_t)db;
    int rc = sqlite3_close(c->db);
    if (rc == SQLITE_BUSY) {
        // Keep the live handle: finalize what still depends on it, then retry.
        for (sqlite3_stmt *s; (s = sqlite3_next_stmt(c->db, NULL));) sqlite3_finalize(s);
        rc = sqlite3_close(c->db);
    }
    free(c->text);
    free(c);
    return rc;
}
