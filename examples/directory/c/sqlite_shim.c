// See sqlite_shim.h. This file needs only libc, pthreads (or Win32) and
// libsqlite3.
#define _POSIX_C_SOURCE 200809L
// mkostemp is a GNU and BSD extension (POSIX.1-2024).
#define _GNU_SOURCE
#define _DARWIN_C_SOURCE
#include "sqlite_shim.h"
#include <errno.h>
#include <limits.h>
#include <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <wchar.h>
// Slim locks and one-time initialization need no cleanup. Fiber-local
// storage runs its callback when a thread exits, like a pthread key.
typedef SRWLOCK shim_mutex;
#define SHIM_MUTEX_INIT SRWLOCK_INIT
#define shim_lock AcquireSRWLockExclusive
#define shim_unlock ReleaseSRWLockExclusive
#else
#include <fcntl.h>
#include <pthread.h>
#include <unistd.h>
typedef pthread_mutex_t shim_mutex;
#define SHIM_MUTEX_INIT PTHREAD_MUTEX_INITIALIZER
#define shim_lock pthread_mutex_lock
#define shim_unlock pthread_mutex_unlock
#endif

// Per-thread buffers, freed when their thread exits.
typedef struct {
    unsigned char *data;
    size_t len, cap;
} Buffer;

static _Thread_local Buffer input, output;
static _Thread_local int input_failed;
static _Thread_local const unsigned char *output_view; // data or a literal
static _Thread_local int64_t *ints;
static _Thread_local size_t ints_len, ints_cap;
static _Thread_local int64_t last_kind, last_handle;
static _Thread_local int registered;

static int key_ok;

static void release(void *unused) {
    (void)unused;
    free(input.data);
    free(output.data);
    free(ints);
    input = output = (Buffer){0};
    ints = NULL;
    ints_len = ints_cap = 0;
    output_view = NULL;
    registered = 0;
}

#ifdef _WIN32
static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
static DWORD key;

static void WINAPI release_fiber(void *unused) { release(unused); }

static BOOL CALLBACK make_key(INIT_ONCE *init, void *param, void **context) {
    (void)init;
    (void)param;
    (void)context;
    key = FlsAlloc(release_fiber);
    key_ok = key != FLS_OUT_OF_INDEXES;
    return TRUE;
}

static void track(void) {
    if (registered) return;
    InitOnceExecuteOnce(&once, make_key, NULL, NULL);
    registered = key_ok && FlsSetValue(key, &registered);
}
#else
static pthread_once_t once = PTHREAD_ONCE_INIT;
static pthread_key_t key;

static void make_key(void) { key_ok = pthread_key_create(&key, release) == 0; }

// Register the thread's destructor before its first allocation. Without a
// key the buffers still work; a thread that exits then keeps them.
static void track(void) {
    if (registered) return;
    pthread_once(&once, make_key);
    registered = key_ok && pthread_setspecific(key, &registered) == 0;
}
#endif

static int reserve(Buffer *b, size_t need) {
    if (need <= b->cap) return 1;
    track();
    size_t cap = b->cap ? b->cap : 64;
    while (cap < need) {
        if (cap > SIZE_MAX / 2) return 0;
        cap *= 2;
    }
    unsigned char *data = realloc(b->data, cap);
    if (!data) return 0;
    b->data = data;
    b->cap = cap;
    return 1;
}

void sql_in_reset(void) {
    input.len = 0;
    input_failed = 0;
}

_Bool sql_in_push(uint8_t byte) {
    // Keep room for the terminator that SQLite and unlink need.
    if (input_failed || input.len == SIZE_MAX - 1 || !reserve(&input, input.len + 2)) {
        input_failed = 1;
        return 0;
    }
    input.data[input.len++] = byte;
    return 1;
}

int64_t sql_out_len(void) { return (int64_t)output.len; }

int32_t sql_out_byte(int64_t index) {
    return index < 0 || (uint64_t)index >= output.len ? -1 : output_view[index];
}

int64_t sql_ints_len(void) { return (int64_t)ints_len; }

int64_t sql_ints_get(int64_t index) {
    return index < 0 || (uint64_t)index >= ints_len ? 0 : ints[index];
}

int64_t sql_last_error_kind(void) { return last_kind; }
int64_t sql_last_handle(void) { return last_handle; }

static void set_literal(const char *text) {
    output_view = (const unsigned char *)text;
    output.len = strlen(text);
}

// Copy now: sqlite.org/c3ref/errcode.html says the next call can replace
// errmsg. A failed copy reports itself rather than a truncated value.
static int set_output(const unsigned char *bytes, size_t len) {
    if (!reserve(&output, len ? len : 1)) {
        set_literal("out of memory");
        return 0;
    }
    if (len) memcpy(output.data, bytes, len);
    output_view = output.data;
    output.len = len;
    return 1;
}

// RFC 3629 §4: reject overlong encodings, UTF-16 surrogates and values
// above U+10FFFF, exactly as the runtime's string checks do.
static int valid_utf8(const unsigned char *p, size_t len) {
    size_t i = 0;
    while (i < len) {
        unsigned lead = p[i++];
        if (lead < 0x80) continue;
        if (lead < 0xc2 || lead > 0xf4) return 0;
        size_t tail = lead < 0xe0 ? 1 : lead < 0xf0 ? 2 : 3;
        if (len - i < tail) return 0;
        if ((lead == 0xe0 && p[i] < 0xa0) || (lead == 0xed && p[i] > 0x9f) ||
            (lead == 0xf0 && p[i] < 0x90) || (lead == 0xf4 && p[i] > 0x8f)) return 0;
        for (size_t j = 0; j < tail; j++) {
            if ((p[i++] & 0xc0) != 0x80) return 0;
        }
    }
    return 1;
}

static int64_t finish(int64_t kind) {
    last_kind = kind;
    return kind;
}

static int64_t failure(int64_t kind, const char *message) {
    if (message) {
        size_t len = strlen(message);
        if (!valid_utf8((const unsigned char *)message, len)) set_literal("invalid UTF-8 in error message");
        else set_output((const unsigned char *)message, len);
    }
    return finish(kind);
}

// Start an operation: clear every result left by the previous one.
static void begin(void) {
    last_kind = SQL_OK;
    last_handle = 0;
    set_literal("");
    ints_len = 0;
}

// Take the input as a C string. Null with *error set when it can't be one.
static const char *take_input(const char **error, const char *nul) {
    int failed = input_failed;
    size_t len = input.len;
    sql_in_reset();
    if (failed) *error = "out of memory";
    else if (len && memchr(input.data, 0, len)) *error = nul;
    else if (!reserve(&input, 1)) *error = "out of memory";
    else {
        input.data[len] = 0;
        return (const char *)input.data;
    }
    return NULL;
}

// Handle table. An ID packs a slot generation above a 1-based slot index,
// so a finalized statement's ID never names its slot's next occupant.
enum { Free, Connection, Statement };
typedef struct {
    void *ptr;
    uint32_t generation;
    int kind;
} Slot;

static shim_mutex lock = SHIM_MUTEX_INIT;
static Slot *slots;
static size_t slot_count;

static int64_t insert(int kind, void *ptr) {
    int64_t id = 0;
    shim_lock(&lock);
    size_t i = 0;
    while (i < slot_count && slots[i].kind != Free) i++;
    if (i == slot_count && slot_count < UINT32_MAX) {
        size_t count = slot_count ? slot_count * 2 : 16;
        if (count > UINT32_MAX) count = UINT32_MAX;
        Slot *grown = realloc(slots, count * sizeof *grown);
        if (grown) {
            memset(grown + slot_count, 0, (count - slot_count) * sizeof *grown);
            slots = grown;
            slot_count = count;
        }
    }
    if (i < slot_count) {
        Slot *s = &slots[i];
        // Generations stay within 31 bits, so every ID is positive.
        s->generation = s->generation % INT32_MAX + 1;
        s->kind = kind;
        s->ptr = ptr;
        id = (int64_t)s->generation << 32 | (int64_t)(i + 1);
    }
    shim_unlock(&lock);
    return id;
}

// Call with the lock held.
static Slot *find(int64_t id, int kind) {
    if (id <= 0) return NULL;
    uint64_t index = (uint64_t)id & UINT32_MAX, generation = (uint64_t)id >> 32;
    if (!index || index > slot_count) return NULL;
    Slot *s = &slots[index - 1];
    return s->kind == kind && s->generation == generation ? s : NULL;
}

static void *resolve(int64_t id, int kind) {
    shim_lock(&lock);
    Slot *s = find(id, kind);
    void *ptr = s ? s->ptr : NULL;
    shim_unlock(&lock);
    return ptr;
}

#ifdef _WIN32
// GetTempPathW + CREATE_NEW reserves a unique name, as mkstemp does. The
// handle is not inheritable. sqlite3_open takes the UTF-8 path.
int64_t sql_temp(void) {
    begin();
    wchar_t dir[MAX_PATH + 1], path[MAX_PATH + 32];
    DWORD n = GetTempPathW(MAX_PATH + 1, dir);
    if (!n || n > MAX_PATH) return failure(SQL_OPEN_FAILED, "temporary directory unavailable");
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    unsigned state = (unsigned)now.QuadPart ^ (GetCurrentProcessId() << 16) ^ GetCurrentThreadId();
    for (int attempt = 0;; attempt++) {
        state = state * 1664525u + 1013904223u;
        swprintf(path, MAX_PATH + 32, L"%lsflint-%08x", dir, state);
        HANDLE h = CreateFileW(path, GENERIC_WRITE, 0, NULL, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, NULL);
        if (h != INVALID_HANDLE_VALUE) {
            CloseHandle(h);
            break;
        }
        if (GetLastError() != ERROR_FILE_EXISTS || attempt == 100) return failure(SQL_OPEN_FAILED, "cannot create temporary file");
    }
    char utf8[4 * (MAX_PATH + 32)];
    int len = WideCharToMultiByte(CP_UTF8, 0, path, -1, utf8, sizeof utf8, NULL, NULL);
    if (len <= 0 || !set_output((const unsigned char *)utf8, (size_t)len - 1)) {
        DeleteFileW(path);
        return finish(SQL_OPEN_FAILED);
    }
    return finish(SQL_OK);
}

// _wunlink sets errno, so failures read as they do on Linux.
static int remove_path(const char *path) {
    wchar_t wide[MAX_PATH + 32];
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, wide, MAX_PATH + 32)) {
        errno = EINVAL;
        return -1;
    }
    return _wunlink(wide);
}
#else
#define remove_path unlink

int64_t sql_temp(void) {
    begin();
    char path[] = "/tmp/flint-XXXXXX";
    // A concurrent process.run child must not inherit the descriptor.
    int fd = mkostemp(path, O_CLOEXEC);
    if (fd < 0) return failure(SQL_OPEN_FAILED, strerror(errno));
    if (close(fd) != 0) {
        int64_t error = failure(SQL_OPEN_FAILED, strerror(errno));
        unlink(path);
        return error;
    }
    if (!set_output((const unsigned char *)path, sizeof path - 1)) {
        unlink(path);
        return finish(SQL_OPEN_FAILED);
    }
    return finish(SQL_OK);
}
#endif

int64_t sql_remove(void) {
    begin();
    const char *error = NULL, *path = take_input(&error, "NUL in path");
    if (!path) return failure(SQL_CLEANUP_FAILED, error);
    if (remove_path(path) != 0) return failure(SQL_CLEANUP_FAILED, strerror(errno));
    return finish(SQL_OK);
}

int64_t sql_open(void) {
    begin();
    const char *error = NULL, *path = take_input(&error, "NUL in path");
    if (!path) return failure(SQL_OPEN_FAILED, error);
    sqlite3 *db = NULL;
    int rc = sqlite3_open(path, &db);
    if (rc != SQLITE_OK) {
        // sqlite.org/c3ref/open.html: even a failed open can own a connection.
        failure(SQL_OPEN_FAILED, db ? sqlite3_errmsg(db) : sqlite3_errstr(rc));
        if (db) sqlite3_close(db);
        return last_kind;
    }
    int64_t id = insert(Connection, db);
    if (!id) {
        sqlite3_close(db);
        return failure(SQL_OPEN_FAILED, "out of memory");
    }
    last_handle = id;
    return finish(SQL_OK);
}

int64_t sql_close(int64_t db) {
    begin();
    shim_lock(&lock);
    Slot *s = find(db, Connection);
    int rc = s ? sqlite3_close(s->ptr) : SQLITE_MISUSE;
    // sqlite.org/c3ref/close.html: only SQLITE_BUSY leaves it open.
    if (s && rc != SQLITE_BUSY) s->kind = Free;
    shim_unlock(&lock);
    if (!s) return failure(SQL_CLEANUP_FAILED, "invalid connection handle");
    return rc == SQLITE_OK ? finish(SQL_OK) : failure(SQL_CLEANUP_FAILED, sqlite3_errstr(rc));
}

int64_t sql_exec(int64_t db) {
    begin();
    sqlite3 *conn = resolve(db, Connection);
    const char *error = NULL, *sql = take_input(&error, "NUL in SQL");
    if (!conn) return failure(SQL_STEP_FAILED, "invalid connection handle");
    if (!sql) return failure(SQL_STEP_FAILED, error);
    if (sqlite3_exec(conn, sql, NULL, NULL, NULL) != SQLITE_OK)
        return failure(SQL_STEP_FAILED, sqlite3_errmsg(conn));
    return finish(SQL_OK);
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

int64_t sql_prepare(int64_t db) {
    begin();
    sqlite3 *conn = resolve(db, Connection);
    const char *error = NULL, *sql = take_input(&error, "NUL in SQL");
    if (!conn) return failure(SQL_PREPARE_FAILED, "invalid connection handle");
    if (!sql) return failure(SQL_PREPARE_FAILED, error);
    sqlite3_stmt *stmt = NULL;
    const char *tail = NULL;
    // sqlite.org/c3ref/prepare.html: v2 saves its own SQL copy. Empty or
    // comment-only input succeeds without issuing a statement to finalize.
    // It compiles only the first statement. Reject the rest, whether a
    // statement or a syntax error, rather than silently dropping it.
    if (sqlite3_prepare_v2(conn, sql, -1, &stmt, &tail) != SQLITE_OK)
        return failure(SQL_PREPARE_FAILED, sqlite3_errmsg(conn));
    if (!stmt) return failure(SQL_PREPARE_FAILED, "empty statement");
    const char *rejected = tail && *skip_ignored(tail) ? "SQL after the first statement" : NULL;
    int64_t id = rejected ? 0 : insert(Statement, stmt);
    if (!id) {
        sqlite3_finalize(stmt);
        return failure(SQL_PREPARE_FAILED, rejected ? rejected : "out of memory");
    }
    last_handle = id;
    return finish(SQL_OK);
}

int64_t sql_bind_int(int64_t stmt, int64_t index, int64_t value) {
    begin();
    sqlite3_stmt *s = resolve(stmt, Statement);
    if (!s) return failure(SQL_BIND_FAILED, "invalid statement handle");
    if (index < 1 || index > INT_MAX) return failure(SQL_BIND_FAILED, sqlite3_errstr(SQLITE_RANGE));
    if (sqlite3_bind_int64(s, (int)index, value) != SQLITE_OK)
        return failure(SQL_BIND_FAILED, sqlite3_errmsg(sqlite3_db_handle(s)));
    return finish(SQL_OK);
}

int64_t sql_query_string(int64_t stmt) {
    begin();
    sqlite3_stmt *s = resolve(stmt, Statement);
    if (!s) return failure(SQL_STEP_FAILED, "invalid statement handle");
    sqlite3 *db = sqlite3_db_handle(s);
    int rc = sqlite3_step(s);
    if (rc == SQLITE_DONE) return finish(SQL_NO_ROW);
    if (rc != SQLITE_ROW) return failure(SQL_STEP_FAILED, sqlite3_errmsg(db));
    // sqlite.org/c3ref/column_blob.html: inspect the original type before
    // conversion, then request UTF-8 and its matching byte count in order.
    // Check suspect results before another SQLite call can erase SQLITE_NOMEM.
    if (sqlite3_column_type(s, 0) == SQLITE_NULL) return finish(SQL_NULL_COLUMN);
    const unsigned char *text = sqlite3_column_text(s, 0);
    if (!text) return failure(SQL_STEP_FAILED, sqlite3_errstr(sqlite3_errcode(db)));
    int len = sqlite3_column_bytes(s, 0);
    if (!len && sqlite3_errcode(db) == SQLITE_NOMEM)
        return failure(SQL_STEP_FAILED, sqlite3_errstr(SQLITE_NOMEM));
    if (!valid_utf8(text, (size_t)len)) return finish(SQL_INVALID_UTF8);
    return finish(set_output(text, (size_t)len) ? SQL_OK : SQL_STEP_FAILED);
}

int64_t sql_query_ints(int64_t stmt) {
    begin();
    sqlite3_stmt *s = resolve(stmt, Statement);
    if (!s) return failure(SQL_STEP_FAILED, "invalid statement handle");
    sqlite3 *db = sqlite3_db_handle(s);
    int rc;
    while ((rc = sqlite3_step(s)) == SQLITE_ROW) {
        // sqlite.org/c3ref/column_blob.html: int64 coerces other storage
        // classes. Check the original type and copy before the next step.
        int type = sqlite3_column_type(s, 0);
        if (type != SQLITE_INTEGER) {
            ints_len = 0;
            return type == SQLITE_NULL ? finish(SQL_NULL_COLUMN)
                : failure(SQL_STEP_FAILED, "expected an integer in column 0");
        }
        if (ints_len == ints_cap) {
            size_t cap = ints_cap ? ints_cap * 2 : 16;
            track();
            int64_t *grown = ints_cap > SIZE_MAX / sizeof *ints / 2 ? NULL
                : realloc(ints, cap * sizeof *ints);
            if (!grown) {
                ints_len = 0;
                return failure(SQL_STEP_FAILED, "out of memory");
            }
            ints = grown;
            ints_cap = cap;
        }
        ints[ints_len++] = sqlite3_column_int64(s, 0);
    }
    if (rc != SQLITE_DONE) {
        ints_len = 0;
        return failure(SQL_STEP_FAILED, sqlite3_errmsg(db));
    }
    return finish(SQL_OK);
}

int64_t sql_finalize(int64_t stmt) {
    begin();
    shim_lock(&lock);
    Slot *s = find(stmt, Statement);
    // sqlite.org/c3ref/finalize.html: even a repeated step error consumes s.
    int rc = s ? sqlite3_finalize(s->ptr) : SQLITE_MISUSE;
    if (s) s->kind = Free;
    shim_unlock(&lock);
    if (!s) return failure(SQL_CLEANUP_FAILED, "invalid statement handle");
    return rc == SQLITE_OK ? finish(SQL_OK) : failure(SQL_CLEANUP_FAILED, sqlite3_errstr(rc));
}
