#ifndef FLINT_CHANNEL_H
#define FLINT_CHANNEL_H
// Include rt.h first; it has no include guard.
//
// DESIGN §§17–18 and proposals/concurrency-api.md phase 2: bounded
// direction-typed channels, two-endpoint reply cells and single-arbiter
// selection. src/channel.fl and src/select.fl declare the Flint side.

// Tests pause a thread at these points to force each race in a fixed
// order. PROBED and VALIDATED run with the arbiter lock held; NOTIFY runs
// after the notifier unlocked but before it signals a waiter it holds a
// reference to; TIMER runs after a waiter's deadline passed, before it
// takes the arbiter lock to commit its timeout.
enum { FL_PAUSE_PROBED, FL_PAUSE_VALIDATED, FL_PAUSE_NOTIFY, FL_PAUSE_TIMER };
extern void (*fl_chan_pause)(int point);

// The ticket row of the shared FlReplyCell table, for flint/actor. Borrows
// the awaiter. FL_TAKE_OK moves the value and its layout bit to the outputs.
enum { FL_TAKE_OK, FL_TAKE_PENDING, FL_TAKE_ABANDONED, FL_TAKE_CANCELLED, FL_TAKE_ALREADY_TAKEN };
int fl_chan_try_take(Word awaiter, Word *value, Word *managed);

// Entry points named by src/channel.fl and src/select.fl. A _s or _m
// suffix gives the payload layout: scalar or managed. Send, send_within,
// receive, await_reply and select return checked boxes (task_failure.h);
// the nonparking try operations return their ordinary values directly.
Word fl_chan_bounded(Word capacity, Word max_waiters);
Word fl_chan_close_sender(Word tx);
Word fl_chan_close_receiver(Word rx);
Word fl_chan_send_value_s(Word tx, Word value);
Word fl_chan_send_value_m(Word tx, Word value);
Word fl_chan_send_within_value_s(Word tx, Word ms, Word value);
Word fl_chan_send_within_value_m(Word tx, Word ms, Word value);
Word fl_chan_try_send_value_s(Word tx, Word value);
Word fl_chan_try_send_value_m(Word tx, Word value);
Word fl_chan_receive(Word rx);
Word fl_chan_try_receive(Word rx);
Word fl_chan_oneshot(void);
Word fl_chan_call_pair(int64_t deadline);
Word fl_chan_respond_value_s(Word reply, Word value);
Word fl_chan_respond_value_m(Word reply, Word value);
Word fl_chan_abandon(Word reply);
Word fl_chan_await_reply(Word wait, Word ms);
// Actor calls carry their admission deadline and reserved worker through
// the reply wait. The wait returns the permit even on an immediate reply.
Word fl_chan_await_until(Word wait, int64_t deadline, int parked);
Word fl_chan_cancel_awaiter(Word wait);
Word fl_chan_port_receiver(Word rx);
Word fl_chan_port_sender(Word tx);
Word fl_chan_pack_value_s(Word value);
Word fl_chan_pack_value_m(Word value);
Word fl_chan_unpack(Word packed);
Word fl_chan_new_token(void);
Word fl_chan_cancel_token(Word token);
Word fl_chan_select(Word specs, Word ms, Word timed);

#endif
