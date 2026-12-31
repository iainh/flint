// Checks examples/directory/c/sqlite_shim.c against real libsqlite3,
// then again under the fault shim that tests/directory.py preloads:
//
// cc -Wall -Wextra -Werror -fsanitize=address,undefined -Iexamples/directory/c
//    tests/sqlite_shim_test.c examples/directory/c/sqlite_shim.c -lsqlite3 -ldl -o shim-test
// ./shim-test
// cc -DFLINT_SQL_SHIM -shared -fPIC tests/sqlite.c -lsqlite3 -ldl -o faults.so
// LD_PRELOAD="$(cc -print-file-name=libasan.so) $PWD/faults.so" ./shim-test
//
// The preloaded shim traces each provider operation on stderr and fails the
// ones named in FLINT_SQL_FAULT. Without it, the trace and fault checks are
// skipped and the checks that would trip its assertions run instead.
#define _GNU_SOURCE
#include "../examples/directory/c/sqlite_shim.h"
#include <dlfcn.h>
#include <fcntl.h>
#include <pthread.h>
#include <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define REAL(fn) ((__typeof__(&fn))dlsym(RTLD_NEXT, #fn))
#define LEN(s) (sizeof(s) - 1)
#define CHECK(c) ((c) ? (void)0 : fail(__LINE__, #c))

// Stderr goes to a file so the trace can be read back. Report failures on
// the original descriptor.
static int real_stderr, trace_fd, traced;
static off_t trace_seen;

static void fail(int line, const char *what) {
    dprintf(real_stderr, "sqlite_shim_test.c:%d: check failed: %s\n", line, what);
    abort();
}

// Allocation failures in text conversion, as in tests/sqlite.c.
static const char *conversion_fault = "";
static int conversion_failed;

const unsigned char *sqlite3_column_text(sqlite3_stmt *s, int i) {
    if (!strcmp(conversion_fault, "text")) {
        conversion_failed = 1;
        return NULL;
    }
    return REAL(sqlite3_column_text)(s, i);
}

int sqlite3_column_bytes(sqlite3_stmt *s, int i) {
    CHECK(!conversion_failed);
    if (!strcmp(conversion_fault, "bytes")) {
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

// sql_temp closes its descriptor at once. Until then, a process.run child
// forked on another thread must not inherit it.
static int temp_closes, checking_temp;
int close(int fd) {
    if (checking_temp) {
        int flags = fcntl(fd, F_GETFD);
        CHECK(flags >= 0 && (flags & FD_CLOEXEC));
        temp_closes++;
    }
    return REAL(close)(fd);
}

static void input(const char *bytes, size_t len) {
    sql_in_reset();
    for (size_t i = 0; i < len; i++) CHECK(sql_in_push((uint8_t)bytes[i]));
}

static int output_is(const char *bytes, size_t len) {
    if (sql_out_len() != (int64_t)len) return 0;
    for (size_t i = 0; i < len; i++) {
        if (sql_out_byte((int64_t)i) != (unsigned char)bytes[i]) return 0;
    }
    return 1;
}

// One result: its kind, its message (NULL for none) and the recorded kind.
static void expect_at(int line, int64_t got, int64_t kind, const char *message) {
    int ok = got == kind && sql_last_error_kind() == kind;
    if (kind != SQL_OK && sql_last_handle()) ok = 0;
    if (message) ok = ok && output_is(message, strlen(message));
    else if (kind != SQL_OK) ok = ok && sql_out_len() == 0;
    if (ok) return;
    dprintf(real_stderr, "got kind %lld, output \"", (long long)got);
    for (int64_t i = 0; i < sql_out_len(); i++) dprintf(real_stderr, "%c", sql_out_byte(i));
    dprintf(real_stderr, "\"\n");
    fail(line, "expect");
}
#define expect(...) expect_at(__LINE__, __VA_ARGS__)

static int64_t handle(int64_t got) {
    expect(got, SQL_OK, "");
    int64_t id = sql_last_handle();
    CHECK(id > 0);
    return id;
}

// Space-separated provider operations since the last call.
static void events(const char *expected) {
    char trace[4096], want[4096] = "";
    ssize_t n = pread(trace_fd, trace, sizeof trace - 1, trace_seen);
    CHECK(n >= 0 && n < (ssize_t)sizeof trace - 1);
    trace[n] = 0;
    trace_seen += n;
    if (!traced) {
        CHECK(n == 0);
        return;
    }
    for (const char *p = expected; *p;) {
        size_t len = strcspn(p, " ");
        snprintf(want + strlen(want), sizeof want - strlen(want), "sqlite: %.*s\n", (int)len, p);
        p += len;
        p += *p == ' ';
    }
    if (strcmp(trace, want)) {
        dprintf(real_stderr, "trace:\n%sexpected:\n%s", trace, want);
        fail(__LINE__, "events");
    }
}

static void faults(const char *list) { setenv("FLINT_SQL_FAULT", list, 1); }

static int64_t open_memory(void) {
    input(":memory:", LEN(":memory:"));
    return handle(sql_open());
}

static int64_t prepare(int64_t db, const char *sql) {
    input(sql, strlen(sql));
    return handle(sql_prepare(db));
}

static void check_faults(void) {
    faults("open,close");
    input(":memory:", LEN(":memory:"));
    expect(sql_open(), SQL_OPEN_FAILED, "injected open");
    events("open close");

    faults("exec,prepare");
    int64_t db = open_memory();
    input("SELECT 1", 8);
    expect(sql_exec(db), SQL_STEP_FAILED, "injected exec");
    input("SELECT 1", 8);
    expect(sql_prepare(db), SQL_PREPARE_FAILED, "injected prepare");
    expect(sql_close(db), SQL_OK, NULL);
    events("open exec prepare close");

    faults("bind,finalize");
    db = open_memory();
    int64_t s = prepare(db, "SELECT ?");
    expect(sql_bind_int(s, 1, 7), SQL_BIND_FAILED, "injected bind");
    expect(sql_finalize(s), SQL_CLEANUP_FAILED, "disk I/O error");
    expect(sql_close(db), SQL_OK, NULL);
    events("open prepare bind finalize close");

    faults("step,finalize,close");
    db = open_memory();
    s = prepare(db, "SELECT 1");
    expect(sql_query_string(s), SQL_STEP_FAILED, "injected step");
    expect(sql_finalize(s), SQL_CLEANUP_FAILED, "disk I/O error");
    expect(sql_close(db), SQL_CLEANUP_FAILED, "disk I/O error");
    // SQLite closed it despite the error, so the handle is gone.
    expect(sql_close(db), SQL_CLEANUP_FAILED, "invalid connection handle");
    events("open prepare step finalize close");
    faults("");
}

static void check_ints(void) {
    int64_t kind;
    char expected[512] = "open prepare step finalize prepare";
    int64_t db = open_memory(), s = prepare(db, "SELECT 1 WHERE 0");
    expect(sql_query_ints(s), SQL_OK, "");
    CHECK(sql_ints_len() == 0);
    expect(sql_finalize(s), SQL_OK, NULL);

    // Cross a buffer growth boundary and both ends of the Int range.
    s = prepare(db, "WITH RECURSIVE t(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM t WHERE n<17) "
                    "SELECT 9223372036854775807, NULL UNION ALL SELECT -9223372036854775808, NULL "
                    "UNION ALL SELECT n, NULL FROM t");
    expect(sql_query_ints(s), SQL_OK, "");
    CHECK(sql_ints_len() == 19);
    CHECK(sql_ints_get(0) == INT64_MAX && sql_ints_get(1) == INT64_MIN);
    for (int i = 1; i <= 17; i++) CHECK(sql_ints_get(i + 1) == i);
    CHECK(sql_ints_get(-1) == 0 && sql_ints_get(19) == 0);
    expect(sql_finalize(s), SQL_OK, NULL);
    CHECK(sql_ints_len() == 0); // every operation clears the previous rows
    expect(sql_close(db), SQL_OK, NULL);
    for (int i = 0; i < 20; i++) strcat(expected, " step"); // 19 rows, then done
    events(strcat(expected, " finalize close"));

    struct { const char *sql; int64_t kind; const char *message; } errors[] = {
        {"VALUES (1),(NULL)", SQL_NULL_COLUMN, NULL},
        {"VALUES (1),('2')", SQL_STEP_FAILED, "expected an integer in column 0"},
        {"VALUES (1),(2.0)", SQL_STEP_FAILED, "expected an integer in column 0"},
        {"VALUES (1),(X'32')", SQL_STEP_FAILED, "expected an integer in column 0"},
        {"VALUES (1),(abs(-9223372036854775808))", SQL_STEP_FAILED, "integer overflow"},
    };
    for (size_t i = 0; i < sizeof errors / sizeof errors[0]; i++) {
        db = open_memory();
        s = prepare(db, errors[i].sql);
        kind = sql_query_ints(s);
        expect(kind, errors[i].kind, errors[i].message);
        CHECK(sql_ints_len() == 0); // the first row is not a partial result
        int64_t cleanup = sql_finalize(s);
        CHECK(cleanup == (errors[i].message && !strcmp(errors[i].message, "integer overflow")
                          ? SQL_CLEANUP_FAILED : SQL_OK));
        expect(sql_close(db), SQL_OK, NULL);
        events("open prepare step step finalize close");
    }
}

// prepare compiles one statement. Anything after it other than empty
// statements and comments would otherwise be dropped without a word.
static void check_statements(void) {
    int64_t db = open_memory();
    const char *rejected[] = {"SELECT 1; SELECT 2", "SELECT 1;;\n DROP TABLE t", "SELECT 1; SELEC",
                              "SELECT 1 /* x */ ; -- y\n x", "SELECT 1; /* x */ x"};
    const char *accepted[] = {"SELECT 1", "SELECT 1;", " SELECT 1 ; ;\n\t", "SELECT 1; -- done",
                              "SELECT 1; /* a */ -- b\n;", "SELECT 1; /* unterminated"};
    events("open");
    for (size_t i = 0; i < sizeof rejected / sizeof rejected[0]; i++) {
        input(rejected[i], strlen(rejected[i]));
        expect(sql_prepare(db), SQL_PREPARE_FAILED, "SQL after the first statement");
        events("prepare finalize");
    }
    for (size_t i = 0; i < sizeof accepted / sizeof accepted[0]; i++) {
        int64_t s = prepare(db, accepted[i]);
        expect(sql_query_ints(s), SQL_OK, "");
        CHECK(sql_ints_len() == 1 && sql_ints_get(0) == 1);
        expect(sql_finalize(s), SQL_OK, NULL);
        events("prepare step step finalize");
    }
    expect(sql_close(db), SQL_OK, NULL);
    events("close");
}

static void query(const char *sql, int64_t kind, const char *message) {
    int64_t db = open_memory(), s = prepare(db, sql);
    expect(sql_query_string(s), kind, message);
    int64_t cleanup = sql_finalize(s);
    CHECK(cleanup == (message && !strcmp(message, "integer overflow") ? SQL_CLEANUP_FAILED : SQL_OK));
    expect(sql_close(db), SQL_OK, NULL);
    events("open prepare step finalize close");
}

static void check_strings(void) {
    conversion_fault = "text";
    query("SELECT 42", SQL_STEP_FAILED, "out of memory");
    CHECK(!conversion_failed);
    conversion_fault = "bytes";
    query("SELECT 'abc'", SQL_STEP_FAILED, "out of memory");
    CHECK(!conversion_failed);
    conversion_fault = "";
    query("SELECT abs(-9223372036854775808)", SQL_STEP_FAILED, "integer overflow");
    query("SELECT 1 WHERE 0", SQL_NO_ROW, NULL);
    query("SELECT NULL", SQL_NULL_COLUMN, NULL);
    query("SELECT CAST(X'4180' AS TEXT)", SQL_INVALID_UTF8, NULL);
    query("SELECT CAST(X'EDA080' AS TEXT)", SQL_INVALID_UTF8, NULL); // surrogate
    query("SELECT ''", SQL_OK, "");
    query("SELECT 'h\xc3\xa9llo'", SQL_OK, "h\xc3\xa9llo");
    query("SELECT 42", SQL_OK, "42");
    input(":memory:\0.db", LEN(":memory:\0.db"));
    expect(sql_open(), SQL_OPEN_FAILED, "NUL in path");
    events("");

    // SQLite quotes the offending bytes, so the message itself is invalid.
    int64_t db = open_memory();
    input("SELECT \x80", 8);
    expect(sql_prepare(db), SQL_PREPARE_FAILED, "invalid UTF-8 in error message");
    expect(sql_close(db), SQL_OK, NULL);
    events("open prepare close");
}

static void check_file(void) {
    checking_temp = 1;
    expect(sql_temp(), SQL_OK, NULL);
    checking_temp = 0;
    CHECK(temp_closes == 1);
    char path[64];
    int64_t len = sql_out_len();
    CHECK(len == 17);
    for (int64_t i = 0; i < len; i++) path[i] = (char)sql_out_byte(i);
    path[len] = 0;
    CHECK(!strncmp(path, "/tmp/flint-", 11));
    struct stat st;
    CHECK(stat(path, &st) == 0 && st.st_size == 0);

    input(path, (size_t)len);
    int64_t db = handle(sql_open());
    input("SELECT 1\0;", LEN("SELECT 1\0;"));
    expect(sql_exec(db), SQL_STEP_FAILED, "NUL in SQL");
    input("SELECT 1\0;", LEN("SELECT 1\0;"));
    expect(sql_prepare(db), SQL_PREPARE_FAILED, "NUL in SQL");
    input("-- nothing", LEN("-- nothing"));
    expect(sql_prepare(db), SQL_PREPARE_FAILED, "empty statement");
    const char seed[] = "CREATE TABLE t(id, name);"
                        "INSERT INTO t VALUES (4294967303, CAST(X'4100C3A9' AS TEXT));";
    input(seed, LEN(seed));
    expect(sql_exec(db), SQL_OK, "");
    expect(sql_close(db), SQL_OK, NULL);
    events("open prepare exec close");

    input(path, (size_t)len);
    db = handle(sql_open());
    int64_t s = prepare(db, "SELECT name FROM t WHERE id = ?");
    expect(sql_bind_int(s, 4294967297, 7), SQL_BIND_FAILED, sqlite3_errstr(SQLITE_RANGE));
    expect(sql_bind_int(s, 0, 7), SQL_BIND_FAILED, sqlite3_errstr(SQLITE_RANGE));
    expect(sql_bind_int(s, 1, 4294967303), SQL_OK, "");
    expect(sql_query_string(s), SQL_OK, NULL);
    CHECK(output_is("A\0\xc3\xa9", 4));
    expect(sql_finalize(s), SQL_OK, NULL);
    expect(sql_close(db), SQL_OK, NULL);
    events("open prepare bind step finalize close");

    char suffixed[80];
    memcpy(suffixed, path, (size_t)len);
    memcpy(suffixed + len, "\0suffix", 7);
    input(suffixed, (size_t)len + 7);
    expect(sql_remove(), SQL_CLEANUP_FAILED, "NUL in path");
    input(path, (size_t)len);
    expect(sql_remove(), SQL_OK, NULL);
    CHECK(stat(path, &st) != 0);
    input(path, (size_t)len);
    expect(sql_remove(), SQL_CLEANUP_FAILED, "No such file or directory");
    events("");
}

// Forged, stale and wrong-kind IDs fail before reaching SQLite.
static void check_handles(void) {
    int64_t db = open_memory(), s = prepare(db, "SELECT 5");
    int64_t bogus[] = {0, -1, 1, INT64_MAX, INT64_MIN, s ^ ((int64_t)1 << 32)};
    for (size_t i = 0; i < sizeof bogus / sizeof bogus[0]; i++) {
        expect(sql_close(bogus[i]), SQL_CLEANUP_FAILED, "invalid connection handle");
        expect(sql_finalize(bogus[i]), SQL_CLEANUP_FAILED, "invalid statement handle");
        input("SELECT 1", 8);
        expect(sql_exec(bogus[i]), SQL_STEP_FAILED, "invalid connection handle");
        input("SELECT 1", 8);
        expect(sql_prepare(bogus[i]), SQL_PREPARE_FAILED, "invalid connection handle");
        expect(sql_bind_int(bogus[i], 1, 1), SQL_BIND_FAILED, "invalid statement handle");
        expect(sql_query_string(bogus[i]), SQL_STEP_FAILED, "invalid statement handle");
        expect(sql_query_ints(bogus[i]), SQL_STEP_FAILED, "invalid statement handle");
    }
    expect(sql_close(s), SQL_CLEANUP_FAILED, "invalid connection handle");
    expect(sql_finalize(db), SQL_CLEANUP_FAILED, "invalid statement handle");
    expect(sql_query_string(db), SQL_STEP_FAILED, "invalid statement handle");
    input("SELECT 1", 8);
    expect(sql_exec(s), SQL_STEP_FAILED, "invalid connection handle");
    events("open prepare");

    // A failed operation still consumes its input: the NUL never reaches
    // the next call, which sees an empty path instead.
    input("x\0", 2);
    expect(sql_exec(0), SQL_STEP_FAILED, "invalid connection handle");
    expect(sql_remove(), SQL_CLEANUP_FAILED, "No such file or directory");

    expect(sql_finalize(s), SQL_OK, NULL);
    expect(sql_finalize(s), SQL_CLEANUP_FAILED, "invalid statement handle");
    // The next statement reuses the slot under a new generation.
    int64_t again = prepare(db, "SELECT 6");
    CHECK(again != s && (again & 0xffffffff) == (s & 0xffffffff));
    expect(sql_query_string(s), SQL_STEP_FAILED, "invalid statement handle");
    expect(sql_query_string(again), SQL_OK, "6");
    expect(sql_finalize(again), SQL_OK, NULL);
    expect(sql_close(db), SQL_OK, NULL);
    expect(sql_close(db), SQL_CLEANUP_FAILED, "invalid connection handle");
    events("finalize prepare step finalize close");

    // Many live handles grow the table; all stay distinct and valid.
    int64_t many[40];
    for (int i = 0; i < 40; i++) {
        many[i] = open_memory();
        for (int j = 0; j < i; j++) CHECK(many[j] != many[i]);
    }
    for (int i = 39; i >= 0; i--) expect(sql_close(many[i]), SQL_OK, NULL);
    char trace[512] = "";
    for (int i = 0; i < 80; i++) strcat(trace, i < 40 ? "open " : "close ");
    events(trace);

    if (traced) return;
    // The preloaded shim asserts that close never sees live statements.
    // SQLite keeps a busy connection open, so the handle must stay usable.
    db = open_memory();
    s = prepare(db, "SELECT 7");
    expect(sql_close(db), SQL_CLEANUP_FAILED, sqlite3_errstr(SQLITE_BUSY));
    expect(sql_query_string(s), SQL_OK, "7");
    expect(sql_finalize(s), SQL_OK, NULL);
    expect(sql_close(db), SQL_OK, NULL);
}

static void *other_thread(void *arg) {
    (void)arg;
    // Buffers are per thread: nothing from the main thread shows here.
    CHECK(sql_out_len() == 0 && sql_last_error_kind() == SQL_OK && sql_ints_len() == 0);
    expect(sql_remove(), SQL_CLEANUP_FAILED, "No such file or directory");
    return NULL;
}

static void check_threads(void) {
    int64_t db = open_memory(), s = prepare(db, "VALUES (3),(4)");
    expect(sql_query_ints(s), SQL_OK, "");
    pthread_t t;
    CHECK(!pthread_create(&t, NULL, other_thread, NULL) && !pthread_join(t, NULL));
    CHECK(sql_ints_len() == 2 && sql_ints_get(1) == 4);
    CHECK(sql_out_byte(0) == -1 && sql_out_byte(-1) == -1);
    expect(sql_finalize(s), SQL_OK, NULL);
    expect(sql_close(db), SQL_OK, NULL);
    events("open prepare step step step finalize close");
}

int main(void) {
    real_stderr = dup(2);
    char name[] = "/tmp/shim-trace-XXXXXX";
    trace_fd = mkstemp(name);
    CHECK(real_stderr >= 0 && trace_fd >= 0 && unlink(name) == 0);
    CHECK(dup2(trace_fd, 2) == 2);
    unsetenv("FLINT_SQL_FAULT");

    // Detect the preloaded shim from its trace.
    expect(sql_close(open_memory()), SQL_OK, NULL);
    char trace[64];
    ssize_t n = pread(trace_fd, trace, sizeof trace - 1, 0);
    CHECK(n >= 0);
    trace[n] = 0;
    traced = n > 0;
    CHECK(!traced || !strcmp(trace, "sqlite: open\nsqlite: close\n"));
    trace_seen = n;

    if (traced) check_faults();
    check_statements();
    check_ints();
    check_strings();
    check_file();
    check_handles();
    check_threads();
    // Sanitizer exit reports must reach the terminal.
    CHECK(dup2(real_stderr, 2) == 2);
    dprintf(real_stderr, "sqlite_shim_test: ok (%s)\n",
            traced ? "fault shim preloaded" : "real libsqlite3");
    return 0;
}
