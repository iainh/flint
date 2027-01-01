// Relink the probe with the real actor runtime, but refuse the first
// child's request at checked entry. Keep the generated Finish dispatcher.
#define fl_actor_launch launch_actor
#include "../src/actor.c"
#undef fl_actor_launch

static Word (*dispatch)(Word, Word);

static Word refuse_request(Word run, Word event) {
    // The entry shim still owns both arguments on refusal.
    if (fl_tag(event) == 2) return fl_make(FL_CALL_REFUSED, 0, 0, NULL);
    return dispatch(run, event);
}

Word fl_actor_launch(Word owner, Word run, Word initial, Word capacity, Word max_waiters,
                     Word (*invoke)(Word, Word)) {
    // The sole child starts before the engine, which starts its replacement.
    if (!dispatch) {
        dispatch = invoke;
        invoke = refuse_request;
    }
    return launch_actor(owner, run, initial, capacity, max_waiters, invoke);
}
