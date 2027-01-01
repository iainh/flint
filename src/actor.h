#ifndef FLINT_ACTOR_H
#define FLINT_ACTOR_H
// Include rt.h first.
#include "pool.h"
#include "task_failure.h"

// The scope holds a strong reference even after the last sender disappears.
// Close every mailbox before joining any of their private runner groups.
typedef struct FlActorLink FlActorLink;
struct FlActorLink {
    FlActorLink *next;
    FlGroup *group;
    Word mailbox;
    FlTaskSink sink;
    void (*close)(FlActorLink *link);
    // Native owners join an OS thread instead of the private group.
    void (*join)(FlActorLink *link);
    int failed;
};
void fl_task_attach_actor(Word owner, FlActorLink *link);
Word fl_actor_launch(Word owner, Word run, Word initial, Word capacity, Word max_waiters,
                     Word (*invoke)(Word, Word));
Word fl_actor_offer(Word box, Word item);
Word fl_actor_send(Word box, Word item);
Word fl_actor_send_within(Word box, Word ms, Word item);
Word fl_actor_request(Word box, Word ms, Word immediate, Word item);
Word fl_actor_post(Word box, Word reply, Word item);
Word fl_actor_take(Word wait);

// Test hook after mailbox unlock, before initial publication or requeue.
extern void (*fl_actor_pause)(int requeue);
#endif
