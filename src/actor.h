#ifndef FLINT_ACTOR_H
#define FLINT_ACTOR_H
// Include rt.h first.
#include "pool.h"
#include "task_failure.h"

// How an actor's last handler ended. An external close leaves FL_EXIT_NONE.
enum { FL_EXIT_NONE, FL_EXIT_NORMAL, FL_EXIT_ERROR, FL_EXIT_ABNORMAL };

// The owner holds a strong reference even after the last sender disappears.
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
    int failed, exit;
    // A supervisor's child scope learns of the exit after cleanup. The
    // runner calls it last, before its job returns to the owner's join.
    void (*finished)(FlActorLink *link);
    void *owner;
    // A supervisor that gave up: the label of TaskSupervisorEscalated.
    Word escalated;
};

// A task.Scope or a supervisor's ChildScope. Both are one-field boxes
// whose field points at a struct that begins with this header.
typedef struct FlActorOwner FlActorOwner;
struct FlActorOwner {
    void (*attach)(FlActorOwner *owner, FlActorLink *link);
};
void fl_task_attach_actor(Word owner, FlActorLink *link);
// Reserve a report sink in a task.Scope for work that outlives one call.
// Returns 0 for a supervisor's ChildScope, which has no sink of its own.
int fl_task_reserve_sink(Word owner, FlTaskSink *sink);

Word fl_actor_launch(Word owner, Word run, Word initial, Word capacity, Word max_waiters,
                     Word (*invoke)(Word, Word));
Word fl_actor_offer(Word box, Word item);
Word fl_actor_send(Word box, Word item);
Word fl_actor_send_within(Word box, Word ms, Word item);
Word fl_actor_request(Word box, Word ms, Word immediate, Word item);
Word fl_actor_post(Word box, Word reply, Word item);
Word fl_actor_take(Word wait);

// Borrowed. The link of a direct mailbox, or NULL for a name.
FlActorLink *fl_actor_link(Word box);

// Supervisor names are mailboxes whose sends resolve one generation at a
// time. Lock order: name, then mailbox. Bind and retire borrow both boxes.
enum { FL_NAME_BOUND, FL_NAME_DUPLICATE, FL_NAME_INDIRECT, FL_NAME_STOPPED, FL_NAME_EXHAUSTED };
Word fl_actor_name(void);
int fl_actor_name_bind(Word name, Word target, int server, const void *owner);
// Refuse new sends to the current generation. Final leaves it Closed.
void fl_actor_name_retire(Word name, int final);

// Test hook after mailbox unlock, before initial publication or requeue.
extern void (*fl_actor_pause)(int requeue);
#endif
