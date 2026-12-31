// cc -DFLINT_NO_MAIN tests/sqlite.c src/{runtime,sqlite}.c -lsqlite3 -ldl -o test-sqlite
// cc -DFLINT_SQL_SHIM -shared -fPIC tests/sqlite.c -lsqlite3 -ldl -o faults.so
// FLINT_SQL_FAULT=step,finalize LD_PRELOAD=$PWD/faults.so ./directory
// The shim writes one line per provider operation to stderr. Ignore nested
// calls from SQLite itself (including statements inside the seed script).
#define _GNU_SOURCE
#include "../src/sqlite_rt.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define REAL(fn) ((__typeof__(&fn))dlsym(RTLD_NEXT, #fn))
static int nested;
static char message[64];
#ifndef FLINT_SQL_SHIM
static const char *faults = "";
static char trace[256];
#endif

static int inject(const char *op) {
#ifdef FLINT_SQL_SHIM
    // Linux gives the initial thread the process ID. Check every operation,
    // including failure cleanup, rather than just checking the first open.
    assert(gettid() == getpid());
    const char *faults = getenv("FLINT_SQL_FAULT");
    fprintf(stderr, "sqlite: %s\n", op);
#else
    assert(strlen(trace) + strlen(op) + 2 <= sizeof trace);
    strcat(trace, op);
    strcat(trace, " ");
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

#ifndef FLINT_SQL_SHIM
#define TEXT(s) fl_literal(s, sizeof(s) - 1)

// Both conversion APIs can return a NULL-like value on allocation failure.
static int conversion_failed;

const unsigned char *sqlite3_column_text(sqlite3_stmt *s, int i) {
    if (!nested && !strcmp(faults, "text")) {
        conversion_failed = 1;
        return NULL;
    }
    return REAL(sqlite3_column_text)(s, i);
}

int sqlite3_column_bytes(sqlite3_stmt *s, int i) {
    assert(!conversion_failed);
    if (!nested && !strcmp(faults, "bytes")) {
        conversion_failed = 1;
        return 0;
    }
    return REAL(sqlite3_column_bytes)(s, i);
}

int sqlite3_errcode(sqlite3 *db) {
    if (!conversion_failed) return REAL(sqlite3_errcode)(db);
    conversion_failed = 0;
    return SQLITE_NOMEM;
}

// fl_sql_temp closes its descriptor at once. Until then, a process.run
// child forked on another thread must not inherit it.
static int temp_closes, checking_temp;
int close(int fd) {
    if (checking_temp) {
        int flags = fcntl(fd, F_GETFD);
        assert(flags >= 0 && (flags & FD_CLOEXEC));
        temp_closes++;
    }
    return REAL(close)(fd);
}

static Word take(Word result, Word tag) {
    assert(fl_tag(result) == tag);
    Word payload = fl_field(result, 0);
    fl_drop(result);
    return payload;
}

static void error(Word result, Word tag) {
    Word e = take(result, 1);
    assert(fl_tag(e) == tag);
    fl_drop(e);
}

static void events(const char *expected) {
    assert(!strcmp(trace, expected));
    trace[0] = 0;
}

static void check_faults(void) {
    faults = "open,close";
    Word opened = fl_sql_open(TEXT(":memory:"));
    assert(fl_str_eq(take(take(opened, 1), 0), TEXT("injected open")));
    events("open close ");

    faults = "exec,prepare";
    Word db = take(fl_sql_open(TEXT(":memory:")), 0);
    error(fl_sql_exec(fl_copy(db), TEXT("SELECT 1")), 3);
    error(fl_sql_prepare(fl_copy(db), TEXT("SELECT 1")), 1);
    assert(!take(fl_sql_close(db), 0));
    events("open exec prepare close ");

    faults = "bind,finalize";
    db = take(fl_sql_open(TEXT(":memory:")), 0);
    Word s = take(fl_sql_prepare(fl_copy(db), TEXT("SELECT ?")), 0);
    Word bound = fl_sql_bind(fl_copy(s), 1, 7);
    error(fl_sql_finalize(s), 7);
    assert(!take(fl_sql_close(db), 0));
    assert(fl_str_eq(take(bound, 1), TEXT("injected bind")));
    events("open prepare bind finalize close ");

    faults = "step,finalize,close";
    db = take(fl_sql_open(TEXT(":memory:")), 0);
    s = take(fl_sql_prepare(fl_copy(db), TEXT("SELECT 1")), 0);
    Word result = fl_sql_query(fl_copy(s));
    error(fl_sql_finalize(s), 7);
    error(fl_sql_close(db), 7);
    assert(fl_str_eq(take(take(result, 1), 3), TEXT("injected step")));
    events("open prepare step finalize close ");
    faults = "";
}

static Word run_query(Word sql, Word (*read_rows)(Word), int steps) {
    Word db = take(fl_sql_open(TEXT(":memory:")), 0);
    Word s = take(fl_sql_prepare(fl_copy(db), sql), 0);
    Word result = read_rows(fl_copy(s));
    Word cleanup = fl_sql_finalize(s);
    if (fl_tag(cleanup)) {
        // A real step failure (integer overflow) repeats on finalize.
        assert(fl_tag(result) == 1);
        error(cleanup, 7);
    } else assert(!take(cleanup, 0));
    assert(!take(fl_sql_close(db), 0));
    char expected[sizeof trace] = "open prepare ";
    while (steps-- > 0) strcat(expected, "step ");
    events(strcat(expected, "finalize close "));
    return result;
}

static Word query(Word sql) {
    return run_query(sql, fl_sql_query, 1);
}

static void check_ints(void) {
    Word empty = take(run_query(TEXT("SELECT 1 WHERE 0"), fl_sql_query_ints, 1), 0);
    assert(fl_tag(empty) == 0);
    fl_drop(empty);

    // Read only after finalize and close. Cross a buffer growth boundary.
    Word sql = TEXT("WITH RECURSIVE t(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM t WHERE n<17) "
                    "SELECT 9223372036854775807, NULL UNION ALL SELECT -9223372036854775808, NULL "
                    "UNION ALL SELECT n, NULL FROM t");
    Word list = take(run_query(sql, fl_sql_query_ints, 20), 0);
    for (int i = -1; i <= 17; i++) {
        assert(fl_tag(list) == 1);
        assert(fl_field(list, 0) == (i == -1 ? INT64_MAX : i == 0 ? INT64_MIN : i));
        Word tail = fl_field(list, 1);
        fl_drop(list);
        list = tail;
    }
    assert(fl_tag(list) == 0);
    fl_drop(list);

    error(run_query(TEXT("VALUES (1),(NULL)"), fl_sql_query_ints, 2), 5);
    error(run_query(TEXT("VALUES (1),('2')"), fl_sql_query_ints, 2), 3);
    error(run_query(TEXT("VALUES (1),(2.0)"), fl_sql_query_ints, 2), 3);
    error(run_query(TEXT("VALUES (1),(X'32')"), fl_sql_query_ints, 2), 3);
    Word failed = run_query(TEXT("VALUES (1),(abs(-9223372036854775808))"), fl_sql_query_ints, 2);
    assert(fl_str_eq(take(take(failed, 1), 3), TEXT("integer overflow")));
}

// prepare compiles one statement. Anything after it other than empty
// statements and comments would otherwise be dropped without a word.
static void check_statements(void) {
    Word db = take(fl_sql_open(TEXT(":memory:")), 0);
    const char *rejected[] = {"SELECT 1; SELECT 2", "SELECT 1;;\n DROP TABLE t", "SELECT 1; SELEC",
                              "SELECT 1 /* x */ ; -- y\n x", "SELECT 1; /* x */ x"};
    const char *accepted[] = {"SELECT 1", "SELECT 1;", " SELECT 1 ; ;\n\t", "SELECT 1; -- done",
                              "SELECT 1; /* a */ -- b\n;", "SELECT 1; /* unterminated"};
    events("open ");
    for (size_t i = 0; i < sizeof rejected / sizeof rejected[0]; i++) {
        Word e = take(fl_sql_prepare(fl_copy(db), fl_literal(rejected[i], strlen(rejected[i]))), 1);
        assert(fl_tag(e) == 1 && fl_str_eq(fl_field(e, 0), TEXT("SQL after the first statement")));
        fl_drop(e);
        events("prepare finalize ");
    }
    for (size_t i = 0; i < sizeof accepted / sizeof accepted[0]; i++) {
        Word s = take(fl_sql_prepare(fl_copy(db), fl_literal(accepted[i], strlen(accepted[i]))), 0);
        Word ints = take(fl_sql_query_ints(fl_copy(s)), 0);
        assert(fl_tag(ints) == 1 && fl_field(ints, 0) == 1);
        fl_drop(ints);
        assert(!take(fl_sql_finalize(s), 0));
        events("prepare step step finalize ");
    }
    assert(!take(fl_sql_close(db), 0));
    events("close ");
}

int main(void) {
    check_faults();
    check_statements();
    check_ints();
    faults = "text";
    error(query(TEXT("SELECT 42")), 3);
    assert(!conversion_failed);
    faults = "bytes";
    error(query(TEXT("SELECT 'abc'")), 3);
    assert(!conversion_failed);
    faults = "";
    error(query(TEXT("SELECT abs(-9223372036854775808)")), 3);
    error(query(TEXT("SELECT 1 WHERE 0")), 4);
    error(query(TEXT("SELECT NULL")), 5);
    error(query(TEXT("SELECT CAST(X'4180' AS TEXT)")), 6);
    assert(fl_str_eq(take(query(TEXT("SELECT ''")), 0), TEXT("")));
    error(fl_sql_open(TEXT(":memory:\0.db")), 0);
    events("");

    checking_temp = 1;
    Word path = take(fl_sql_temp(), 0);
    checking_temp = 0;
    assert(temp_closes == 1);
    Word db = take(fl_sql_open(fl_copy(path)), 0);
    error(fl_sql_exec(fl_copy(db), TEXT("SELECT 1\0;")), 3);
    error(fl_sql_prepare(fl_copy(db), TEXT("SELECT 1\0;")), 1);
    error(fl_sql_prepare(fl_copy(db), TEXT("-- nothing")), 1);
    assert(!take(fl_sql_exec(fl_copy(db), TEXT("CREATE TABLE t(id, name);"
        "INSERT INTO t VALUES (4294967303, CAST(X'4100C3A9' AS TEXT));")), 0));
    assert(!take(fl_sql_close(db), 0));
    events("open prepare exec close ");

    db = take(fl_sql_open(fl_copy(path)), 0);
    Word s = take(fl_sql_prepare(fl_copy(db), TEXT("SELECT name FROM t WHERE id = ?")), 0);
    fl_drop(take(fl_sql_bind(fl_copy(s), 4294967297, 7), 1));
    assert(!take(fl_sql_bind(fl_copy(s), 1, 4294967303), 0));
    Word result = fl_sql_query(fl_copy(s));
    assert(!take(fl_sql_finalize(s), 0));
    assert(!take(fl_sql_close(db), 0));
    events("open prepare bind step finalize close ");
    error(fl_sql_remove(fl_concat(fl_copy(path), TEXT("\0suffix"))), 7);
    assert(!take(fl_sql_remove(fl_copy(path)), 0));
    error(fl_sql_remove(path), 7);
    assert(fl_str_eq(take(result, 0), TEXT("A\0\xc3\xa9")));
    return 0;
}
#endif
