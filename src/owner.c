#define _POSIX_C_SOURCE 200809L
#include "owner.h"
#include <errno.h>
#include <pthread.h>
#include <sqlite3.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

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
    pthread_t thread;
    pthread_mutex_t lock;
    pthread_cond_t changed;
    int wake_fd, ready, stopping, entered;
    atomic_int live;
    size_t head, used, done, capacity;
    Slot *slots;
};

static Slot *slot(FlOwner *o, size_t offset) {
    return &o->slots[(o->head + offset) % o->capacity];
}

static void wake(FlOwner *o) {
    // eventfd(2): EAGAIN means the counter is already readable.
    uint64_t one = 1;
    while (write(o->wake_fd, &one, sizeof one) < 0 && errno == EINTR) {}
}

static void gate(sqlite3_context *ctx, int argc, sqlite3_value **argv) {
    (void)argc;
    (void)argv;
    FlOwner *o = sqlite3_user_data(ctx);
    pthread_mutex_lock(&o->lock);
    o->entered = 1;
    wake(o);
    while (o->entered && !o->stopping) pthread_cond_wait(&o->changed, &o->lock);
    o->entered = 0;
    pthread_mutex_unlock(&o->lock);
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
        if (name) text = strdup((const char *)name);
    }
    sqlite3_progress_handler(db, 0, NULL, NULL);
    if (sqlite3_finalize(stmt) != SQLITE_OK) {
        free(text);
        text = NULL;
    }
    o->live = 0;
    return text;
}

static void *run(void *data) {
    FlOwner *o = data;
    sqlite3 *db = NULL;
    const char *seed = "CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT NOT NULL);"
        "WITH RECURSIVE ids(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM ids WHERE i<10) "
        "INSERT INTO users SELECT i, 'user-' || i FROM ids";
    int ok = sqlite3_open(":memory:", &db) == SQLITE_OK &&
        sqlite3_exec(db, seed, NULL, NULL, NULL) == SQLITE_OK &&
        sqlite3_create_function(db, "gate", 0, SQLITE_UTF8, o, gate, NULL, NULL) == SQLITE_OK;
    pthread_mutex_lock(&o->lock);
    o->ready = ok ? 1 : -1;
    pthread_cond_signal(&o->changed);
    while (ok) {
        while (o->done == o->used && !o->stopping) pthread_cond_wait(&o->changed, &o->lock);
        if (o->done == o->used) break;
        Slot *job = slot(o, o->done);
        pthread_mutex_unlock(&o->lock);
        char *text = lookup(o, db, job);
        pthread_mutex_lock(&o->lock);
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
    pthread_mutex_unlock(&o->lock);
    sqlite3_close(db);
    return NULL;
}

FlOwner *fl_owner_new(int wake_fd, unsigned capacity) {
    if (wake_fd < 0 || !capacity || !sqlite3_threadsafe()) return NULL;
    FlOwner *o = calloc(1, sizeof *o);
    if (!o) return NULL;
    o->wake_fd = wake_fd;
    o->capacity = capacity;
    atomic_init(&o->live, 0);
    o->slots = calloc(capacity, sizeof(Slot));
    if (!o->slots || pthread_mutex_init(&o->lock, NULL)) goto fail;
    if (pthread_cond_init(&o->changed, NULL)) goto mutex;
    if (pthread_create(&o->thread, NULL, run, o)) goto cond;
    pthread_mutex_lock(&o->lock);
    while (!o->ready) pthread_cond_wait(&o->changed, &o->lock);
    pthread_mutex_unlock(&o->lock);
    if (o->ready == 1) return o;
    pthread_join(o->thread, NULL);
cond:
    pthread_cond_destroy(&o->changed);
mutex:
    pthread_mutex_destroy(&o->lock);
fail:
    free(o->slots);
    free(o);
    return NULL;
}

void fl_owner_free(FlOwner *o) {
    if (!o) return;
    pthread_mutex_lock(&o->lock);
    o->stopping = 1;
    for (size_t i = o->done; i < o->used; ++i) slot(o, i)->cancelled = 1;
    pthread_cond_signal(&o->changed);
    pthread_mutex_unlock(&o->lock);
    pthread_join(o->thread, NULL);
    for (size_t i = 0; i < o->done; ++i) free(slot(o, i)->reply.text);
    pthread_cond_destroy(&o->changed);
    pthread_mutex_destroy(&o->lock);
    free(o->slots);
    free(o);
}

int fl_owner_submit(FlOwner *o, unsigned token, int64_t id, int hold) {
    pthread_mutex_lock(&o->lock);
    int accepted = o->stopping ? -1 : o->used < o->capacity;
    if (accepted == 1) {
        Slot *job = slot(o, o->used++);
        job->reply = (FlReply){ .token = token };
        job->id = id;
        job->hold = hold;
        atomic_init(&job->cancelled, 0);
        pthread_cond_signal(&o->changed);
    }
    pthread_mutex_unlock(&o->lock);
    return accepted;
}

int fl_owner_take(FlOwner *o, FlReply *out) {
    pthread_mutex_lock(&o->lock);
    int available = o->done != 0;
    if (available) {
        *out = slot(o, 0)->reply;
        o->head = (o->head + 1) % o->capacity;
        --o->used;
        --o->done;
    }
    pthread_mutex_unlock(&o->lock);
    return available;
}

void fl_owner_cancel(FlOwner *o, unsigned token) {
    pthread_mutex_lock(&o->lock);
    for (size_t i = o->done; i < o->used; ++i) {
        Slot *job = slot(o, i);
        if (job->reply.token == token) job->cancelled = 1;
    }
    pthread_mutex_unlock(&o->lock);
}

int fl_owner_entered(FlOwner *o) {
    pthread_mutex_lock(&o->lock);
    int entered = o->entered;
    pthread_mutex_unlock(&o->lock);
    return entered;
}

void fl_owner_release(FlOwner *o) {
    pthread_mutex_lock(&o->lock);
    o->entered = 0;
    pthread_cond_signal(&o->changed);
    pthread_mutex_unlock(&o->lock);
}

int fl_owner_live(FlOwner *o) {
    return o->live;
}
