#ifndef LOOKUP_C_SHIM_H
#define LOOKUP_C_SHIM_H

#include <stdint.h>

// DESIGN §18: one exchange is a multi-step session so the key conversion
// runs on Flint's own CPU workers and the SQLite work on two flint/actor
// native owners. C never holds a worker permit and never touches SQLite
// here: between steps an owner thread may sit inside sqlite3_step (gate()).
//
// A handle is positive; 0 means failure. Call the steps in order:
//   begin, push_key per request, open, [start both owners with wake and
//   gate], receive_all, [convert lookup_key(held) and submit it to the held
//   owner], drive_held until 1, cancelled, [cancel the held request, convert
//   the rest], set_converted_id per remaining index, the burst below, finish.
// Any failed or out-of-order step closes every socket and makes the
// remaining steps fail. The loop and both gates stay valid until
// lookup_free, which the caller must only call after joining both owners.

int64_t lookup_begin(int64_t cancel_index);
_Bool lookup_push_key(int64_t handle, int64_t key);

// Requires 0 <= cancel_index < count <= 64. Creates the reactor and one
// gate per connection. wake is the reactor's wake descriptor (-1 on
// failure); gate 0 belongs to the held connection, gate 1 to the other.
_Bool lookup_open(int64_t handle);
int64_t lookup_wake(int64_t handle);
int64_t lookup_gate(int64_t handle, int64_t which);

// Opens the loopback listener, connects every client and drives the
// reactor until the server sockets have received every framed request.
_Bool lookup_receive_all(int64_t handle);
// The key the server received for a request, valid after receive_all.
int64_t lookup_key(int64_t handle, int64_t index);

// After the held request is submitted: handle one event, arming the 1 ms
// Cancel timer once the held lookup enters gate(). 1 when Cancel fired, 0
// to continue, -1 on failure. A held completion before then is a failure
// (such as a missing row): check for one between calls.
int64_t lookup_drive_held(int64_t handle);
// Records the cancellation time; then cancel the held request.
_Bool lookup_cancelled(int64_t handle);

// Each index other than cancel_index, exactly once, before the burst.
_Bool lookup_set_converted_id(int64_t handle, int64_t index, int64_t id);

// The burst. next is the next regular index to submit (-1 when all are
// submitted, -2 on failure) and id its converted id. After an accepted
// submission call submitted; after a full-queue refusal call defer.
int64_t lookup_next(int64_t handle);
int64_t lookup_id(int64_t handle, int64_t index);
_Bool lookup_submitted(int64_t handle);
void lookup_defer(int64_t handle);
// Reply to the held client once its statement is finalized, or send one
// found name, one byte at a time. release_when_ready opens gate() once
// every other client has its reply; done reports that every client has.
_Bool lookup_reply_cancelled(int64_t handle);
_Bool lookup_reply_begin(int64_t handle, int64_t index);
_Bool lookup_reply_push(int64_t handle, int64_t byte);
_Bool lookup_reply_end(int64_t handle);
_Bool lookup_release_when_ready(int64_t handle);
int64_t lookup_done(int64_t handle);
_Bool lookup_drive(int64_t handle);
// Closes every socket. The readout below stays valid until lookup_free.
_Bool lookup_finish(int64_t handle);

// Readout after a successful finish; -1 for an invalid handle or index.
// A reply is Found(text) unless it is cancelled; len counts text bytes.
int64_t lookup_reply_count(int64_t handle);
int64_t lookup_reply_is_cancelled(int64_t handle, int64_t index);
int64_t lookup_reply_len(int64_t handle, int64_t index);
int32_t lookup_reply_byte(int64_t handle, int64_t index, int64_t offset);
int64_t lookup_live(int64_t handle);     // statements still live at the end
int64_t lookup_deferred(int64_t handle); // full-queue submit refusals
int64_t lookup_elapsed(int64_t handle);  // ns from cancel to its reply

void lookup_free(int64_t handle);

#endif
