#ifndef FLINT_NATIVE_OWNER_H
#define FLINT_NATIVE_OWNER_H
// Include rt.h first.
#include "actor.h"

// DESIGN §18, proposals/concurrency-api.md: a native owner is one OS thread
// that runs a @native_only @no_suspend setup callback. The first dispatch
// entry publishes Starting -> Live and hands the join to the enclosing
// scope. Until then the launcher holds the only join obligation.
//
// The launcher returns a checked status box: OK holds Result(NativeOwner,
// StartError), ABNORMAL means inherited cancellation won after staging.
Word fl_native_launch(Word scope, Word run, Word init, Word capacity, Word wake, Word (*invoke)(Word, Word));

// Owner-thread primitives. Each takes the NativeLoop box the setup
// callback received. enter returns 1 only for the first entry while Starting.
Word fl_native_enter(Word loop, Word interrupt, Word context);
// Some(NativeJob(cancel_flag, request)) or None once shutdown begins.
Word fl_native_next(Word loop);
Word fl_native_complete(Word loop, Word outcome);
// Unregister the interrupt and wait for any in-flight call to return.
Word fl_native_leave(Word loop);

// External accessors on a NativeOwner. None of them suspends.
Word fl_native_submit(Word owner, Word item);
Word fl_native_take(Word owner);
Word fl_native_cancel(Word owner, Word id);
Word fl_native_cancelled(Word cancel);

// Test hook after the launcher observes readiness or exit, while it still
// lends its permit and before it commits a result. Tests use it to inject
// ambient cancellation.
extern void (*fl_native_pause)(int published);
#endif
