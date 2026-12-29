#ifndef CLOCK_SQLITE_H
#define CLOCK_SQLITE_H

#include <sqlite3.h>
#include <stdint.h>
#include <stdlib.h>
#include "clock.h"

// DESIGN §18: the host keeps the runtime, hook argument and counter live
// through SQLite's last dispatch and destructor on the owner thread.
struct hour_registration {
    clock_runtime *runtime;
    clock_context *context;
    unsigned *destroyed;
    void (*before_entry)(void *);
    void *arg;
};

static void destroy_hour(void *data) {
    struct hour_registration *reg = data;
    // Dropping an owned context needs no new admission, even after close.
    if (clock_context_drop(reg->runtime, reg->context) != clock_ok) abort();
    ++*reg->destroyed;
    free(reg);
}

static void sqlite_hour(sqlite3_context *sql, int argc, sqlite3_value **argv) {
    (void)argc;
    (void)argv;
    struct hour_registration *reg = sqlite3_user_data(sql);
    int64_t hour;
    if (reg->before_entry) reg->before_entry(reg->arg);
    int status = clock_hour(reg->runtime, reg->context, &hour);
    if (status == clock_ok) {
        sqlite3_result_int64(sql, hour);
    } else {
        // Never read the output or wait for a permit on refused entry.
        sqlite3_result_error_code(sql, status == clock_failed ? SQLITE_ERROR : SQLITE_ABORT);
    }
}

static int register_hour(sqlite3 *db, clock_runtime *runtime, int64_t value,
                         int arity, unsigned *destroyed,
                         void (*before_entry)(void *), void *arg) {
    struct hour_registration *reg = malloc(sizeof *reg);
    if (!reg) return SQLITE_NOMEM;
    int status = clock_fixed(runtime, value, &reg->context);
    if (status != clock_ok) {
        free(reg);
        return status == clock_failed ? SQLITE_ERROR : SQLITE_ABORT;
    }
    reg->runtime = runtime;
    reg->destroyed = destroyed;
    reg->before_entry = before_entry;
    reg->arg = arg;

    // https://www.sqlite.org/c3ref/create_function.html: SQLite takes the
    // registration even on failure. It may destroy it before returning.
    return sqlite3_create_function_v2(db, "hour", arity, SQLITE_UTF8, reg,
                                      sqlite_hour, NULL, NULL, destroy_hour);
}

#endif
