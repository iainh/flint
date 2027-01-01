// cc -DFLINT_SQL_SHIM -shared -fPIC tests/sqlite.c -lsqlite3 -ldl -o faults.so
// FLINT_SQL_FAULT=step,finalize LD_PRELOAD=$PWD/faults.so ./directory
// The shim writes one line per provider operation to stderr. Ignore nested
// calls from SQLite itself (including statements inside the seed script).
#define _GNU_SOURCE
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <dlfcn.h>
#include <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define REAL(fn) ((__typeof__(&fn))dlsym(RTLD_NEXT, #fn))
static _Thread_local int nested;
static _Thread_local char message[64];

#ifdef FLINT_SQL_OWNER
// Each lookup owner opens one connection on its dedicated thread. A different
// thread sees its own slot, never the connection belonging to this one.
static _Thread_local sqlite3 *connection;
_Thread_local const char *sqlite_owner_faults;
_Thread_local int sqlite_expect_busy;
#endif

static void check_owner(sqlite3 *db) {
#ifdef FLINT_SQL_OWNER
    assert(db && db == connection);
#else
    (void)db;
    assert(gettid() == getpid());
#endif
}

static int inject(sqlite3 *db, const char *op) {
    check_owner(db);
#ifdef FLINT_SQL_OWNER
    const char *faults = sqlite_owner_faults;
#else
    const char *faults = getenv("FLINT_SQL_FAULT");
    fprintf(stderr, "sqlite: %s\n", op);
#endif
    message[0] = 0;
    const char *p = faults;
    while (p && *p) {
        size_t len = strcspn(p, ",");
        if (len == strlen(op) && !strncmp(p, op, len)) {
            snprintf(message, sizeof message, "injected %s", op);
            return 1;
        }
        p += len;
        if (*p) p++;
    }
    return 0;
}

const char *sqlite3_errmsg(sqlite3 *db) {
    if (!nested) check_owner(db);
    if (!nested && message[0]) return message;
    return REAL(sqlite3_errmsg)(db);
}

int sqlite3_open(const char *path, sqlite3 **db) {
    nested++;
    int rc = REAL(sqlite3_open)(path, db);
    nested--;
#ifdef FLINT_SQL_OWNER
    assert(!connection);
    connection = *db;
    if (!connection) return rc;
#endif
    if (inject(*db, "open")) {
        assert(rc == SQLITE_OK && *db);
        return SQLITE_CANTOPEN;
    }
    return rc;
}

int sqlite3_close(sqlite3 *db) {
    int fail = inject(db, "close"); // also invalidates a failed open's message
#ifndef FLINT_SQL_OWNER
    assert(db && !sqlite3_next_stmt(db, NULL));
#endif
    nested++;
    int rc = REAL(sqlite3_close)(db);
    nested--;
#ifdef FLINT_SQL_OWNER
    if (sqlite_expect_busy) {
        assert(rc == SQLITE_BUSY);
        sqlite_expect_busy = 0;
        return rc; // The owner must finalize outstanding statements and retry.
    }
    connection = NULL;
#endif
    assert(rc == SQLITE_OK);
    return fail ? SQLITE_IOERR : rc;
}

int sqlite3_exec(sqlite3 *db, const char *sql, sqlite3_callback cb, void *arg, char **err) {
    if (!nested && inject(db, "exec")) return SQLITE_ERROR;
    nested++;
    int rc = REAL(sqlite3_exec)(db, sql, cb, arg, err);
    nested--;
    return rc;
}

int sqlite3_prepare_v2(sqlite3 *db, const char *sql, int n, sqlite3_stmt **s, const char **tail) {
    if (!nested && inject(db, "prepare")) {
        *s = NULL;
        return SQLITE_ERROR;
    }
    nested++;
    int rc = REAL(sqlite3_prepare_v2)(db, sql, n, s, tail);
    nested--;
    return rc;
}

int sqlite3_bind_int64(sqlite3_stmt *s, int index, sqlite3_int64 id) {
    if (!nested && inject(sqlite3_db_handle(s), "bind")) return SQLITE_RANGE;
    return REAL(sqlite3_bind_int64)(s, index, id);
}

int sqlite3_step(sqlite3_stmt *s) {
    if (!nested && inject(sqlite3_db_handle(s), "step")) return SQLITE_ERROR;
    nested++;
    int rc = REAL(sqlite3_step)(s);
    nested--;
    return rc;
}

int sqlite3_finalize(sqlite3_stmt *s) {
    int fail = !nested && s && inject(sqlite3_db_handle(s), "finalize");
    nested++;
    int rc = REAL(sqlite3_finalize)(s);
    nested--;
    return fail ? SQLITE_IOERR : rc;
}

#ifdef FLINT_SQL_OWNER
int sqlite3_bind_int(sqlite3_stmt *s, int index, int value) {
    if (!nested) check_owner(sqlite3_db_handle(s));
    return REAL(sqlite3_bind_int)(s, index, value);
}

const unsigned char *sqlite3_column_text(sqlite3_stmt *s, int index) {
    if (!nested) check_owner(sqlite3_db_handle(s));
    return REAL(sqlite3_column_text)(s, index);
}

void sqlite3_progress_handler(sqlite3 *db, int n, int (*callback)(void *), void *data) {
    if (!nested) check_owner(db);
    REAL(sqlite3_progress_handler)(db, n, callback, data);
}

int sqlite3_create_function(sqlite3 *db, const char *name, int n, int encoding, void *data,
                            void (*fn)(sqlite3_context *, int, sqlite3_value **),
                            void (*step)(sqlite3_context *, int, sqlite3_value **),
                            void (*final)(sqlite3_context *)) {
    if (!nested) check_owner(db);
    return REAL(sqlite3_create_function)(db, name, n, encoding, data, fn, step, final);
}
#endif
