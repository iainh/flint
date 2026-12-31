// Scalar SQLite bridge for `import c/sqlite_shim`. Every prototype uses only
// _Bool, fixed-width integers and void, so Flint can call it without
// pointers. Strings cross through per-thread byte buffers:
//
//   1. sql_in_reset(), then sql_in_push(byte) for each byte of the path or
//      SQL. The next operation that reads the input consumes and clears it.
//   2. Call the operation. It returns SQL_OK or an error kind below and
//      records the same value for sql_last_error_kind().
//   3. Read the result before the next operation on this thread replaces
//      it: sql_last_handle() after open or prepare, sql_out_len() and
//      sql_out_byte() for a path, text or error message, and sql_ints_len()
//      and sql_ints_get() after query_ints.
//
// Handles are opaque positive IDs into a process-wide table. A stale,
// forged or wrong-kind ID fails with an error instead of reaching SQLite.
// Only one thread may use a handle at a time.
#ifndef FLINT_SQLITE_SHIM_H
#define FLINT_SQLITE_SHIM_H

#include <stdint.h>

// Results, in sqlite.Error declaration order after SQL_OK. Errors 1 to 4
// and 8 carry a UTF-8 message in the output buffer; 5 to 7 leave it empty.
// SQL_BIND_FAILED is the String error of bind_int.
#define SQL_OK 0
#define SQL_OPEN_FAILED 1
#define SQL_PREPARE_FAILED 2
#define SQL_BIND_FAILED 3
#define SQL_STEP_FAILED 4
#define SQL_NO_ROW 5
#define SQL_NULL_COLUMN 6
#define SQL_INVALID_UTF8 7
#define SQL_CLEANUP_FAILED 8

// Input. sql_in_push returns 0 when out of memory; the next consuming
// operation then fails with "out of memory" instead of truncating.
void sql_in_reset(void);
_Bool sql_in_push(uint8_t byte);

// Output text: a byte 0 to 255, or -1 outside 0 <= index < sql_out_len().
int64_t sql_out_len(void);
int32_t sql_out_byte(int64_t index);

// query_ints rows in order. sql_ints_get returns 0 outside the range.
int64_t sql_ints_len(void);
int64_t sql_ints_get(int64_t index);

int64_t sql_last_error_kind(void);
// The handle created by the last successful open or prepare, otherwise 0.
int64_t sql_last_handle(void);

// Create an empty file under /tmp and output its path. OpenFailed on error.
int64_t sql_temp(void);
// Unlink the input path. CleanupFailed on error.
int64_t sql_remove(void);
// Open the input path. OpenFailed on error.
int64_t sql_open(void);
// Close a connection after finalizing its statements. CleanupFailed on
// error. SQLite keeps a busy connection open, so its handle stays valid.
int64_t sql_close(int64_t db);
// Run the input SQL, which may hold several statements. StepFailed on error.
int64_t sql_exec(int64_t db);
// Compile exactly one statement from the input SQL. PrepareFailed on error.
int64_t sql_prepare(int64_t db);
// Bind value to the 1-based parameter index. BindFailed on error.
int64_t sql_bind_int(int64_t stmt, int64_t index, int64_t value);
// Step once and output column 0 of the first row as UTF-8 text.
int64_t sql_query_string(int64_t stmt);
// Step to completion, copying integer column 0 of each row.
int64_t sql_query_ints(int64_t stmt);
// Finalize a statement. Its handle is invalid afterwards, even on error.
int64_t sql_finalize(int64_t stmt);

#endif
