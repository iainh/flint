#ifndef LOOKUP_C_SHIM_H
#define LOOKUP_C_SHIM_H

#include <stdint.h>

// DESIGN §18: one exchange is a multi-step session so the key conversion
// runs on Flint's own CPU workers. C never holds a worker permit: between
// steps the SQLite owner thread may sit inside sqlite3_step (gate()).
//
// A handle is positive; 0 means failure. Call the steps in order:
//   begin, push_key per request, receive_all, [convert lookup_key(held)],
//   submit_held_and_cancel, [convert the rest], set_converted_id per
//   remaining index, finish. Any failed or out-of-order step closes every
//   socket and owner (opening gate()) and makes the remaining steps fail.
// Always call lookup_free, which also tears down an unfinished exchange.
// Sessions still open at process exit are torn down by an atexit handler.

int64_t lookup_begin(int64_t cancel_index);
_Bool lookup_push_key(int64_t handle, int64_t key);

// Requires 0 <= cancel_index < count <= 64. Opens the loopback listener,
// connects every client and drives the reactor until the server sockets
// have received every framed request.
_Bool lookup_receive_all(int64_t handle);
// The key the server received for a request, valid after receive_all.
int64_t lookup_key(int64_t handle, int64_t index);

// Submits the held request with hold = 1, waits for gate(), arms the 1 ms
// Cancel timer and requests cancellation once it fires. Fails at once when
// the held lookup completes without entering gate(), such as a missing row.
_Bool lookup_submit_held_and_cancel(int64_t handle, int64_t converted_held_id);

// Each index other than cancel_index, exactly once, before finish.
_Bool lookup_set_converted_id(int64_t handle, int64_t index, int64_t id);
// Submits the burst under backpressure, replies over loopback, releases
// gate() once every other client has its reply, then closes every socket
// and owner. The readout below stays valid until lookup_free.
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
