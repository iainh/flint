#define _GNU_SOURCE
#include "rt.h"
#include "actor.h"
#include "task_wait.h"
#include <stdatomic.h>
#include <stdlib.h>

// DESIGN §24, proposals/concurrency-api.md Phase 4. src/supervisor.fl runs
// the restart strategy in an engine actor attached to the enclosing scope.
// This file owns what must survive that actor's state: every live child
// generation, in position order, and the names bound to each position.
//
// A ChildScope is one generation. It admits one primary actor, reports
// that actor's exit after cleanup and is joined by the supervisor alone.
// Intentional stops (restarts, stop_child, rollback and shutdown) mark the
// generation first, so their exits never queue a restart.
typedef struct Sup Sup;
typedef struct Slot Slot;
typedef struct Child Child;

struct Child {
    FlActorOwner owner; // first: actor launches attach through the box
    Sup *sup;
    Slot *slot;
    FlActorLink *links;
    Word id;
    _Bool claimed, intentional;
};

struct Slot {
    size_t index;
    Child *current;
    Word *names;
    size_t count, capacity;
};

typedef struct { size_t slot; Word child; int exit; } Event;

struct Sup {
    pal_mutex lock;
    FlTaskSink sink;
    Slot **slots;
    size_t count, capacity;
    Event *events;
    size_t pending, space;
    Word engine; // the engine's mailbox once it started, or 0
    _Bool stopping;
};

static _Atomic Word serial;

static void *grow(void *items, size_t *capacity, size_t size) {
    size_t next = *capacity ? *capacity * 2 : 4;
    void *out = realloc(items, next * size);
    if (!out) fl_trap("runtime", 0, 0, "out of memory in a supervisor");
    *capacity = next;
    return out;
}

static void release(void *ctx) {
    Sup *s = ctx;
    for (size_t i = 0; i < s->count; i++) {
        for (size_t j = 0; j < s->slots[i]->count; j++) fl_drop(s->slots[i]->names[j]);
        free(s->slots[i]->names);
        free(s->slots[i]);
    }
    free(s->slots);
    free(s->events);
    pal_mutex_destroy(&s->lock);
    free(s);
}

static Sup *sup(Word rt) { return fl_external_data(rt); }
static Child *child(Word scope) { return (Child *)fl_field_borrow(scope, 0); }

static void finished(FlActorLink *link) {
    Child *c = link->owner;
    Sup *s = c->sup;
    Word poke = 0;
    pal_mutex_lock(&s->lock);
    if (!s->stopping && !c->intentional) {
        if (s->pending == s->space) s->events = grow(s->events, &s->space, sizeof *s->events);
        s->events[s->pending++] = (Event){c->slot->index, c->id, link->exit};
        if (s->engine) poke = fl_copy(s->engine);
        // The old generation cannot accept work, so refuse it through its
        // names now instead of when the engine gets to the event.
        for (size_t i = 0; i < c->slot->count; i++) fl_actor_name_retire(c->slot->names[i], 0);
    }
    pal_mutex_unlock(&s->lock);
    // The engine drains every pending event per message, so a full
    // mailbox already guarantees a later turn.
    if (poke) fl_drop(fl_actor_offer(poke, fl_make1(0, 0, 0)));
}

static void attach(FlActorOwner *owner, FlActorLink *link) {
    Child *c = (Child *)owner;
    link->sink = c->sup->sink;
    link->owner = c;
    link->finished = finished;
    link->next = c->links;
    c->links = link;
}

Word fl_sup_new(Word owner) {
    Sup *s = calloc(1, sizeof *s);
    if (!s || pal_mutex_init(&s->lock)) fl_trap("runtime", 0, 0, "out of memory starting a supervisor");
    // A supervisor inside a ChildScope reports under the enclosing tree.
    if (!fl_task_reserve_sink(owner, &s->sink)) s->sink = child(owner)->sup->sink;
    fl_drop(owner);
    return fl_external_new(atomic_fetch_add(&serial, 1) + 1, release, s);
}

Word fl_sup_id(Word rt) {
    Word id = fl_field_borrow(rt, 0);
    fl_drop(rt);
    return id;
}

static Slot *slot_at(Sup *s, Word index) {
    while ((Word)s->count <= index) {
        if (s->count == s->capacity) s->slots = grow(s->slots, &s->capacity, sizeof *s->slots);
        Slot *slot = calloc(1, sizeof *slot);
        if (!slot) fl_trap("runtime", 0, 0, "out of memory in a supervisor");
        slot->index = s->count;
        s->slots[s->count++] = slot;
    }
    return s->slots[index];
}

// Start generation g + 1 of a position. The previous one was joined.
Word fl_sup_child(Word rt, Word index) {
    Sup *s = sup(rt);
    Child *c = calloc(1, sizeof *c);
    if (!c) fl_trap("runtime", 0, 0, "out of memory starting a child");
    c->owner.attach = attach;
    c->sup = s;
    c->id = atomic_fetch_add(&serial, 1) + 1;
    pal_mutex_lock(&s->lock);
    c->slot = slot_at(s, index);
    if (c->slot->current) fl_trap("runtime", 0, 0, "supervisor child started twice");
    c->slot->current = c;
    pal_mutex_unlock(&s->lock);
    fl_drop(rt);
    return fl_make(0, 1, 0, (Word[]){(Word)c});
}

// Single primary: the second start_child_* on one ChildScope is refused.
Word fl_sup_claim(Word scope) {
    Child *c = child(scope);
    int first = !c->claimed;
    c->claimed = 1;
    fl_drop(scope);
    return first;
}

Word fl_sup_child_id(Word scope) {
    Word id = child(scope)->id;
    fl_drop(scope);
    return id;
}

// A starter must return the handle of the generation it was given, and
// that generation must have launched its primary actor.
Word fl_sup_verify(Word rt, Word index, Word id) {
    Sup *s = sup(rt);
    pal_mutex_lock(&s->lock);
    Child *c = (Word)s->count > index ? s->slots[index]->current : NULL;
    int ok = c && c->id == id && c->links;
    pal_mutex_unlock(&s->lock);
    fl_drop(rt);
    return ok;
}

// Bind a name to the primary of this generation. The slot record is the
// owner, so a restart rebinds its own name and another position cannot.
Word fl_sup_bind(Word scope, Word name, Word target, Word server) {
    Child *c = child(scope);
    FlActorLink *link = fl_actor_link(target);
    int result = FL_NAME_INDIRECT;
    if (link && link->owner == c && c->links == link) {
        result = fl_actor_name_bind(name, target, (int)server, c->slot);
        if (result == FL_NAME_BOUND) {
            Sup *s = c->sup;
            Slot *slot = c->slot;
            pal_mutex_lock(&s->lock);
            int known = 0;
            for (size_t i = 0; i < slot->count; i++) known |= slot->names[i] == name;
            if (!known) {
                if (slot->count == slot->capacity) slot->names = grow(slot->names, &slot->capacity, sizeof *slot->names);
                slot->names[slot->count++] = fl_copy(name);
            }
            pal_mutex_unlock(&s->lock);
        }
    }
    fl_drop(scope);
    fl_drop(name);
    fl_drop(target);
    return result;
}

// Close and join one generation: names first, so no send can commit to it
// after the supervisor decided to replace it. Reports go to the tree.
static void stop_slot(Sup *s, Slot *slot, int final) {
    pal_mutex_lock(&s->lock);
    Child *c = slot->current;
    slot->current = NULL;
    if (c) c->intentional = 1;
    for (size_t i = 0; i < slot->count; i++) fl_actor_name_retire(slot->names[i], final);
    Word *names = final ? slot->names : NULL;
    size_t count = final ? slot->count : 0;
    if (final) slot->names = NULL, slot->count = slot->capacity = 0;
    pal_mutex_unlock(&s->lock);
    for (size_t i = 0; i < count; i++) fl_drop(names[i]);
    free(names);
    if (!c) return;
    for (FlActorLink *a = c->links; a; a = a->next) a->close(a);
    while (c->links) {
        FlActorLink *a = c->links;
        c->links = a->next;
        // Native owners join their OS thread and record teardown reports.
        if (a->join) a->join(a);
        else fl_group_join(a->group);
        fl_drop(a->mailbox);
    }
    free(c);
}

Word fl_sup_stop(Word rt, Word index, Word final) {
    Sup *s = sup(rt);
    pal_mutex_lock(&s->lock);
    Slot *slot = (Word)s->count > index ? s->slots[index] : NULL;
    pal_mutex_unlock(&s->lock);
    if (slot) stop_slot(s, slot, (int)final);
    fl_drop(rt);
    return 0;
}

// Pop the next exit of a current generation: index * 4 + FL_EXIT_*, or -1.
Word fl_sup_next(Word rt) {
    Sup *s = sup(rt);
    Word out = -1;
    pal_mutex_lock(&s->lock);
    while (out < 0 && s->pending) {
        Event e = s->events[0];
        s->pending--;
        for (size_t i = 0; i < s->pending; i++) s->events[i] = s->events[i + 1];
        Child *c = s->slots[e.slot]->current;
        if (c && c->id == e.child && !c->intentional) out = (Word)e.slot * 4 + e.exit;
    }
    pal_mutex_unlock(&s->lock);
    fl_drop(rt);
    return out;
}

Word fl_sup_engine(Word rt, Word box) {
    Sup *s = sup(rt);
    pal_mutex_lock(&s->lock);
    s->engine = box;
    Word poke = s->pending ? fl_copy(box) : 0;
    pal_mutex_unlock(&s->lock);
    if (poke) fl_drop(fl_actor_offer(poke, fl_make1(0, 0, 0)));
    fl_drop(rt);
    return 0;
}

// Stop every live generation in reverse position order and close every
// name. Later exits, including failures during cleanup, never restart.
Word fl_sup_shutdown(Word rt) {
    Sup *s = sup(rt);
    pal_mutex_lock(&s->lock);
    s->stopping = 1;
    size_t count = s->count;
    Word engine = s->engine;
    s->engine = 0;
    s->pending = 0;
    pal_mutex_unlock(&s->lock);
    for (size_t i = count; i-- > 0;) stop_slot(s, s->slots[i], 1);
    if (engine) fl_drop(engine);
    fl_drop(rt);
    return 0;
}

// The engine stops with StopError next. Its scope reports the label.
Word fl_sup_escalate(Word rt, Word label) {
    Sup *s = sup(rt);
    pal_mutex_lock(&s->lock);
    FlActorLink *link = s->engine ? fl_actor_link(s->engine) : NULL;
    Word old = link ? link->escalated : label;
    if (link) link->escalated = label;
    pal_mutex_unlock(&s->lock);
    if (old) fl_drop(old);
    fl_drop(rt);
    return 0;
}

Word fl_sup_now(void) { return fl_loop_now() / 1000000; }

// Backoff. If no replacement is available, help ready work instead of
// parking a CPU permit or silently skipping the configured delay.
Word fl_sup_sleep(Word ms) {
    if (ms <= 0) return fl_group_current_cancelled();
    int64_t deadline = fl_task_timer_deadline(ms);
    int64_t outer = fl_group_current_deadline();
    int parked = fl_group_park_begin();
    pal_mutex lock;
    pal_cond wake;
    int ready = parked && !pal_mutex_init(&lock);
    if (ready && cond_init_monotonic(&wake)) pal_mutex_destroy(&lock), ready = 0;
    int stop = 0;
    if (ready) {
        pal_mutex_lock(&lock);
        while (!(stop = cancelled(outer)) && fl_loop_now() < deadline)
            cond_wait_until(&wake, &lock, next_wake(deadline, outer, parked));
        pal_mutex_unlock(&lock);
        pal_cond_destroy(&wake);
        pal_mutex_destroy(&lock);
    } else {
        if (parked == 2) fl_group_park_end();
        while (!cancelled(outer) && fl_loop_now() < deadline) fl_group_yield();
        return fl_group_current_cancelled();
    }
    if (parked == 2) fl_group_park_end();
    return stop || fl_group_current_cancelled();
}
