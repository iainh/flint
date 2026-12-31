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
static int nested;
static char message[64];

static int inject(const char *op) {
    // Linux gives the initial thread the process ID. Check every operation,
    // including failure cleanup, rather than just checking the first open.
    assert(gettid() == getpid());
    const char *faults = getenv("FLINT_SQL_FAULT");
    fprintf(stderr, "sqlite: %s\n", op);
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
    if (!nested && message[0]) return message;
    return REAL(sqlite3_errmsg)(db);
}

int sqlite3_open(const char *path, sqlite3 **db) {
    nested++;
    int rc = REAL(sqlite3_open)(path, db);
    nested--;
    if (inject("open")) {
        assert(rc == SQLITE_OK && *db);
        return SQLITE_CANTOPEN;
    }
    return rc;
}

int sqlite3_close(sqlite3 *db) {
    assert(db && !sqlite3_next_stmt(db, NULL));
    int fail = inject("close"); // also invalidates a failed open's message
    nested++;
    int rc = REAL(sqlite3_close)(db);
    nested--;
    assert(rc == SQLITE_OK);
    return fail ? SQLITE_IOERR : rc;
}

int sqlite3_exec(sqlite3 *db, const char *sql, sqlite3_callback cb, void *arg, char **err) {
    if (!nested && inject("exec")) return SQLITE_ERROR;
    nested++;
    int rc = REAL(sqlite3_exec)(db, sql, cb, arg, err);
    nested--;
    return rc;
}

int sqlite3_prepare_v2(sqlite3 *db, const char *sql, int n, sqlite3_stmt **s, const char **tail) {
    if (!nested && inject("prepare")) {
        *s = NULL;
        return SQLITE_ERROR;
    }
    nested++;
    int rc = REAL(sqlite3_prepare_v2)(db, sql, n, s, tail);
    nested--;
    return rc;
}

int sqlite3_bind_int64(sqlite3_stmt *s, int index, sqlite3_int64 id) {
    if (!nested && inject("bind")) return SQLITE_RANGE;
    return REAL(sqlite3_bind_int64)(s, index, id);
}

int sqlite3_step(sqlite3_stmt *s) {
    if (!nested && inject("step")) return SQLITE_ERROR;
    nested++;
    int rc = REAL(sqlite3_step)(s);
    nested--;
    return rc;
}

int sqlite3_finalize(sqlite3_stmt *s) {
    int fail = !nested && inject("finalize");
    nested++;
    int rc = REAL(sqlite3_finalize)(s);
    nested--;
    return fail ? SQLITE_IOERR : rc;
}
