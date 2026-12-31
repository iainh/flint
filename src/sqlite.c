#define _POSIX_C_SOURCE 200809L
// mkostemp is a GNU and BSD extension (POSIX.1-2024).
#define _GNU_SOURCE
#define _DARWIN_C_SOURCE
#include "sqlite_rt.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <sqlite3.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// Declaration order in sqlite.Error. bind_int returns a String error for
// the caller to map through BindFailed, not a pre-wrapped sqlite.Error.
enum { OpenFailed, PrepareFailed, BindFailed, StepFailed, NoRow, NullColumn,
       InvalidUtf8, CleanupFailed };

static Word ok(Word payload) {
    // Unit Nil is scalar zero. Even an empty List owns a box.
    return fl_make(0, 1, payload != 0, &payload);
}

static Word handle(void *ptr) {
    Word raw = (Word)ptr;
    return ok(fl_make(0, 1, 0, &raw));
}

static Word failure(Word tag, const char *message) {
    Word payload;
    if (message) {
        // sqlite.org/c3ref/errcode.html: the next call can replace errmsg.
        size_t len = strlen(message);
        if (!fl_valid_utf8((const unsigned char *)message, len)) {
            message = "invalid UTF-8 in error message";
            len = strlen(message);
        }
        Word text = fl_literal(message, (Word)len);
        payload = tag == BindFailed ? text : fl_make(tag, 1, 1, &text);
    } else {
        payload = fl_make(tag, 0, 0, NULL);
    }
    return fl_make(1, 1, 1, &payload);
}

static int has_zero(Word string) {
    return memchr(fl_bytes(string), 0, (size_t)fl_length(string)) != NULL;
}

Word fl_sql_temp(void) {
    char path[] = "/tmp/flint-XXXXXX";
    // A concurrent process.run child must not inherit the descriptor.
    int fd = mkostemp(path, O_CLOEXEC);
    if (fd < 0) return failure(OpenFailed, strerror(errno));
    if (close(fd) != 0) {
        Word error = failure(OpenFailed, strerror(errno));
        unlink(path);
        return error;
    }
    return ok(fl_literal(path, sizeof path - 1));
}

Word fl_sql_remove(Word path) {
    Word result;
    if (has_zero(path)) result = failure(CleanupFailed, "NUL in path");
    else if (unlink(fl_bytes(path)) != 0) result = failure(CleanupFailed, strerror(errno));
    else result = ok(0);
    fl_drop(path);
    return result;
}

Word fl_sql_open(Word path) {
    if (has_zero(path)) {
        fl_drop(path);
        return failure(OpenFailed, "NUL in path");
    }
    sqlite3 *db = NULL;
    int rc = sqlite3_open(fl_bytes(path), &db);
    fl_drop(path);
    if (rc == SQLITE_OK) return handle(db);
    // sqlite.org/c3ref/open.html: even a failed open can own a connection.
    Word error = failure(OpenFailed, db ? sqlite3_errmsg(db) : sqlite3_errstr(rc));
    if (db) sqlite3_close(db);
    return error;
}

Word fl_sql_close(Word db) {
    int rc = sqlite3_close((sqlite3 *)fl_field(db, 0));
    fl_drop(db);
    return rc == SQLITE_OK ? ok(0) : failure(CleanupFailed, sqlite3_errstr(rc));
}

Word fl_sql_exec(Word db, Word sql) {
    sqlite3 *conn = (sqlite3 *)fl_field(db, 0);
    Word result;
    if (has_zero(sql)) result = failure(StepFailed, "NUL in SQL");
    else if (sqlite3_exec(conn, fl_bytes(sql), NULL, NULL, NULL) != SQLITE_OK)
        result = failure(StepFailed, sqlite3_errmsg(conn));
    else result = ok(0);
    fl_drop(sql);
    fl_drop(db);
    return result;
}

// Skip what SQLite's tokenizer ignores between statements: whitespace,
// empty statements and comments, including one left open at the end.
static const char *skip_ignored(const char *p) {
    for (;;) {
        if (*p && strchr(" \t\n\f\r;", *p)) p++;
        else if (p[0] == '-' && p[1] == '-') {
            while (*p && *p != '\n') p++;
        } else if (p[0] == '/' && p[1] == '*') {
            const char *end = strstr(p + 2, "*/");
            p = end ? end + 2 : p + strlen(p);
        } else return p;
    }
}

Word fl_sql_prepare(Word db, Word sql) {
    sqlite3 *conn = (sqlite3 *)fl_field(db, 0);
    sqlite3_stmt *stmt = NULL;
    const char *tail = NULL;
    Word result;
    // sqlite.org/c3ref/prepare.html: v2 saves its own SQL copy. Empty or
    // comment-only input succeeds without issuing a statement to finalize.
    // It compiles only the first statement. Reject the rest, whether a
    // statement or a syntax error, rather than silently dropping it.
    if (has_zero(sql)) result = failure(PrepareFailed, "NUL in SQL");
    else if (sqlite3_prepare_v2(conn, fl_bytes(sql), -1, &stmt, &tail) != SQLITE_OK)
        result = failure(PrepareFailed, sqlite3_errmsg(conn));
    else if (!stmt) result = failure(PrepareFailed, "empty statement");
    else if (tail && *skip_ignored(tail)) {
        result = failure(PrepareFailed, "SQL after the first statement");
        sqlite3_finalize(stmt);
    } else result = handle(stmt);
    fl_drop(sql);
    fl_drop(db);
    return result;
}

Word fl_sql_bind(Word stmt, Word index, Word id) {
    sqlite3_stmt *s = (sqlite3_stmt *)fl_field(stmt, 0);
    Word result;
    if (index < 1 || index > INT_MAX) result = failure(BindFailed, sqlite3_errstr(SQLITE_RANGE));
    else if (sqlite3_bind_int64(s, (int)index, id) != SQLITE_OK)
        result = failure(BindFailed, sqlite3_errmsg(sqlite3_db_handle(s)));
    else result = ok(0);
    fl_drop(stmt);
    return result;
}

Word fl_sql_query(Word stmt) {
    sqlite3_stmt *s = (sqlite3_stmt *)fl_field(stmt, 0);
    sqlite3 *db = sqlite3_db_handle(s);
    fl_drop(stmt); // The provider owns the raw handle until finalize.
    int rc = sqlite3_step(s);
    if (rc == SQLITE_DONE) return failure(NoRow, NULL);
    if (rc != SQLITE_ROW) return failure(StepFailed, sqlite3_errmsg(db));
    // sqlite.org/c3ref/column_blob.html: inspect the original type before
    // conversion, then request UTF-8 and its matching byte count in order.
    // Check suspect results before another SQLite call can erase SQLITE_NOMEM.
    if (sqlite3_column_type(s, 0) == SQLITE_NULL) return failure(NullColumn, NULL);
    const unsigned char *text = sqlite3_column_text(s, 0);
    if (!text) return failure(StepFailed, sqlite3_errstr(sqlite3_errcode(db)));
    int len = sqlite3_column_bytes(s, 0);
    if (!len && sqlite3_errcode(db) == SQLITE_NOMEM)
        return failure(StepFailed, sqlite3_errstr(SQLITE_NOMEM));
    if (!fl_valid_utf8(text, (size_t)len)) return failure(InvalidUtf8, NULL);
    return ok(fl_literal((const char *)text, len));
}

Word fl_sql_query_ints(Word stmt) {
    sqlite3_stmt *s = (sqlite3_stmt *)fl_field(stmt, 0);
    sqlite3 *db = sqlite3_db_handle(s);
    fl_drop(stmt); // with_statement still owns the handle and must finalize it.
    Word *rows = NULL;
    size_t len = 0, capacity = 0;
    int rc;
    while ((rc = sqlite3_step(s)) == SQLITE_ROW) {
        // sqlite.org/c3ref/column_blob.html: int64 coerces other storage
        // classes. Check the original type and copy before the next step.
        int type = sqlite3_column_type(s, 0);
        if (type != SQLITE_INTEGER) {
            free(rows);
            return type == SQLITE_NULL ? failure(NullColumn, NULL)
                : failure(StepFailed, "expected an integer in column 0");
        }
        if (len == capacity) {
            if (capacity > SIZE_MAX / sizeof *rows / 2)
                fl_trap("sqlite", 0, 0, "too many rows");
            capacity = capacity ? capacity * 2 : 16;
            rows = realloc(rows, capacity * sizeof *rows);
            if (!rows) fl_trap("sqlite", 0, 0, "out of memory");
        }
        rows[len++] = sqlite3_column_int64(s, 0);
    }
    if (rc != SQLITE_DONE) {
        free(rows);
        return failure(StepFailed, sqlite3_errmsg(db));
    }
    // Prepend backwards so fl_make only sees complete cells. Per rt.h,
    // only field 1 (the tail) owns a reference, even for the last Cons.
    Word list = fl_make(0, 0, 0, NULL);
    while (len) list = fl_make(1, 2, 2, (Word[]){rows[--len], list});
    free(rows);
    return ok(list);
}

Word fl_sql_finalize(Word stmt) {
    // sqlite.org/c3ref/finalize.html: even a repeated step error consumes s.
    int rc = sqlite3_finalize((sqlite3_stmt *)fl_field(stmt, 0));
    fl_drop(stmt);
    return rc == SQLITE_OK ? ok(0) : failure(CleanupFailed, sqlite3_errstr(rc));
}
