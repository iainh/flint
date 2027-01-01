#define _POSIX_C_SOURCE 200809L
#include "owner.h"
#include "reactor.h"
#include <errno.h>
#include <sqlite3.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    FlReply reply;
    int64_t id;
    int hold;
    atomic_int cancelled;
} Slot;

// DESIGN §18: reserve completion space at admission. From head, the first
// done slots hold unread replies. The rest include the current job until
// its statement is finalized. Only the owner thread touches SQLite.
struct FlOwner {
    fl_thread thread;
    fl_mutex lock;
    fl_cond changed;
    FlSocket wake_fd;
    int ready, stopping, entered;
    atomic_int live;
    size_t head, used, done, capacity;
    Slot *slots;
};

static Slot *slot(FlOwner *o, size_t offset) {
    return &o->slots[(o->head + offset) % o->capacity];
}

static void wake(FlOwner *o) { fl_wake(o->wake_fd); }

static void gate(sqlite3_context *ctx, int argc, sqlite3_value **argv) {
    (void)argc;
    (void)argv;
    FlOwner *o = sqlite3_user_data(ctx);
    fl_mutex_lock(&o->lock);
    o->entered = 1;
    wake(o);
    while (o->entered && !o->stopping) fl_cond_wait(&o->changed, &o->lock);
    o->entered = 0;
    fl_mutex_unlock(&o->lock);
    sqlite3_result_int(ctx, 1);
}

static int cancelled(void *data) {
    return ((Slot *)data)->cancelled;
}

static char *lookup(FlOwner *o, sqlite3 *db, Slot *job) {
    if (job->cancelled) return NULL;
    sqlite3_stmt *stmt = NULL;
    const char *sql = "SELECT name FROM users WHERE id = ?1 AND CASE WHEN ?2 THEN gate() ELSE 1 END";
    if (sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) != SQLITE_OK) return NULL;
    o->live = 1;
    char *text = NULL;
    // DESIGN §17, sqlite.org/c3ref/progress_handler.html: a request can
    // interrupt the VM but cannot make an active C callback return.
    sqlite3_progress_handler(db, 1, cancelled, job);
    if (sqlite3_bind_int64(stmt, 1, job->id) == SQLITE_OK &&
        sqlite3_bind_int(stmt, 2, job->hold) == SQLITE_OK &&
        sqlite3_step(stmt) == SQLITE_ROW) {
        // sqlite.org/c3ref/column_blob.html: finalize invalidates the row.
        const unsigned char *name = sqlite3_column_text(stmt, 0);
        if (name) {
            size_t len = strlen((const char *)name) + 1;
            if ((text = malloc(len))) memcpy(text, name, len);
        }
    }
    sqlite3_progress_handler(db, 0, NULL, NULL);
    if (sqlite3_finalize(stmt) != SQLITE_OK) {
        free(text);
        text = NULL;
    }
    o->live = 0;
    return text;
}

FL_THREAD_FN(run) {
    FlOwner *o = data;
    sqlite3 *db = NULL;
    const char *seed = "CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT NOT NULL);"
        "WITH RECURSIVE ids(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM ids WHERE i<10) "
        "INSERT INTO users SELECT i, 'user-' || i FROM ids";
    int ok = sqlite3_open(":memory:", &db) == SQLITE_OK &&
        sqlite3_exec(db, seed, NULL, NULL, NULL) == SQLITE_OK &&
        sqlite3_create_function(db, "gate", 0, SQLITE_UTF8, o, gate, NULL, NULL) == SQLITE_OK;
    fl_mutex_lock(&o->lock);
    o->ready = ok ? 1 : -1;
    fl_cond_signal(&o->changed);
    while (ok) {
        while (o->done == o->used && !o->stopping) fl_cond_wait(&o->changed, &o->lock);
        if (o->done == o->used) break;
        Slot *job = slot(o, o->done);
        fl_mutex_unlock(&o->lock);
        char *text = lookup(o, db, job);
        fl_mutex_lock(&o->lock);
        if (job->cancelled) {
            free(text);
            job->reply.status = 1;
        } else {
            job->reply.text = text;
            job->reply.status = text ? 0 : -1;
        }
        ++o->done;
        wake(o);
    }
    fl_mutex_unlock(&o->lock);
    sqlite3_close(db);
    return FL_THREAD_RETURN;
}

FlOwner *fl_owner_new(FlSocket wake_fd, unsigned capacity) {
    if (wake_fd == FL_NO_SOCKET || !capacity || !sqlite3_threadsafe()) return NULL;
    FlOwner *o = calloc(1, sizeof *o);
    if (!o) return NULL;
    o->wake_fd = wake_fd;
    o->capacity = capacity;
    atomic_init(&o->live, 0);
    o->slots = calloc(capacity, sizeof(Slot));
    if (!o->slots) goto fail;
    fl_mutex_init(&o->lock);
    fl_cond_init(&o->changed);
    if (fl_thread_start(&o->thread, run, o)) goto cond;
    fl_mutex_lock(&o->lock);
    while (!o->ready) fl_cond_wait(&o->changed, &o->lock);
    fl_mutex_unlock(&o->lock);
    if (o->ready == 1) return o;
    fl_thread_join(o->thread);
cond:
    fl_cond_destroy(&o->changed);
    fl_mutex_destroy(&o->lock);
fail:
    free(o->slots);
    free(o);
    return NULL;
}

void fl_owner_free(FlOwner *o) {
    if (!o) return;
    fl_mutex_lock(&o->lock);
    o->stopping = 1;
    for (size_t i = o->done; i < o->used; ++i) slot(o, i)->cancelled = 1;
    fl_cond_signal(&o->changed);
    fl_mutex_unlock(&o->lock);
    fl_thread_join(o->thread);
    for (size_t i = 0; i < o->done; ++i) free(slot(o, i)->reply.text);
    fl_cond_destroy(&o->changed);
    fl_mutex_destroy(&o->lock);
    free(o->slots);
    free(o);
}

int fl_owner_submit(FlOwner *o, unsigned token, int64_t id, int hold) {
    fl_mutex_lock(&o->lock);
    int accepted = o->stopping ? -1 : o->used < o->capacity;
    if (accepted == 1) {
        Slot *job = slot(o, o->used++);
        job->reply = (FlReply){ .token = token };
        job->id = id;
        job->hold = hold;
        atomic_init(&job->cancelled, 0);
        fl_cond_signal(&o->changed);
    }
    fl_mutex_unlock(&o->lock);
    return accepted;
}

int fl_owner_take(FlOwner *o, FlReply *out) {
    fl_mutex_lock(&o->lock);
    int available = o->done != 0;
    if (available) {
        *out = slot(o, 0)->reply;
        o->head = (o->head + 1) % o->capacity;
        --o->used;
        --o->done;
    }
    fl_mutex_unlock(&o->lock);
    return available;
}

void fl_owner_cancel(FlOwner *o, unsigned token) {
    fl_mutex_lock(&o->lock);
    for (size_t i = o->done; i < o->used; ++i) {
        Slot *job = slot(o, i);
        if (job->reply.token == token) job->cancelled = 1;
    }
    fl_mutex_unlock(&o->lock);
}

int fl_owner_entered(FlOwner *o) {
    fl_mutex_lock(&o->lock);
    int entered = o->entered;
    fl_mutex_unlock(&o->lock);
    return entered;
}

void fl_owner_release(FlOwner *o) {
    fl_mutex_lock(&o->lock);
    o->entered = 0;
    fl_cond_signal(&o->changed);
    fl_mutex_unlock(&o->lock);
}

int fl_owner_live(FlOwner *o) {
    return o->live;
}
