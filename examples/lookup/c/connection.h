#ifndef LOOKUP_C_CONNECTION_H
#define LOOKUP_C_CONNECTION_H

#include <stdint.h>

// DESIGN §18: each SQLite connection lives on one flint/actor native owner.
// Only the owner thread calls the lookup_db functions. The driver keeps
// each gate until the owners are joined; the gate only holds the fixture
// callback and the borrowed wake descriptor.

// A held lookup enters gate() inside sqlite3_step and signals the wake
// descriptor. Cancelling the request never opens the gate: only a release
// from the driver or the interrupt at owner shutdown lets it return.
int64_t lookup_gate_interrupt(void); // void (*)(void *gate)
int64_t lookup_gate_entered(int64_t gate);
void lookup_gate_release(int64_t gate);
int64_t lookup_gate_live(int64_t gate); // 1 while a statement is prepared

// Open ":memory:", seed users 1..10 and register gate(). 0 on failure.
int64_t lookup_db_open(int64_t gate);
// 0 found (text below), 1 cancelled, -1 failure or no row. `cancel` is the
// address of the request's atomic int flag, polled by the progress handler.
int64_t lookup_db_query(int64_t db, int64_t id, int64_t hold, int64_t cancel);
int64_t lookup_db_text_len(int64_t db);
int32_t lookup_db_text_byte(int64_t db, int64_t index);
// SQLITE_OK or the numeric close error. On SQLITE_BUSY the connection is
// kept, every outstanding statement is finalized and the close retried.
// The handle is released whatever the result.
int64_t lookup_db_close(int64_t db);

// Statements live across every connection in the process.
int64_t lookup_statements_live(void);

#endif
