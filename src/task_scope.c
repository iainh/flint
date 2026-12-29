#include "rt.h"
#include "pool.h"
#include <stdlib.h>

extern Word fl_invoke_scope(Word body, Word owner);
extern Word fl_invoke_child(Word work);

// DESIGN §17, after Eio switches: the scope owns the join, while a handle
// grants one read. Only the owning body touches the linked list. The group
// lock publishes each record to a worker and its result back to the waiter.
typedef struct Child Child;
struct Child {
    Child *next;
    FlGroup *group;
    Word work, value;
    int ready;
};

typedef struct {
    FlGroup *group;
    Child *children;
} Scope;

static Word refused(void) {
    Word failure = fl_make(1, 0, 0, NULL); // LaunchFailed in task.fl
    return fl_make(1, 1, 1, &failure);
}

static void run_child(void *ctx) {
    Child *child = ctx;
    child->value = fl_invoke_child(child->work);
    child->ready = 1;
}

Word fl_task_scope(Word body) {
    Scope scope = {.group = fl_group_new()};
    if (!scope.group) {
        fl_drop(body);
        return refused();
    }
    Word owner = fl_make(0, 1, 0, (Word[]){(Word)&scope});
    Word result = fl_invoke_scope(body, owner);
    int success = fl_group_join(scope.group);
    while (scope.children) {
        Child *child = scope.children;
        scope.children = child->next;
        // A skipped callback never consumed its environment. No worker
        // can still be reading a borrowed capture after the group join.
        if (!child->ready) fl_drop(child->work);
        free(child);
    }
    if (success) return result;
    fl_drop(result);
    return refused();
}

Word fl_task_start(Word owner, Word work) {
    Scope *scope = (Scope *)fl_field(owner, 0);
    fl_drop(owner);
    Child *child = calloc(1, sizeof *child);
    if (child) {
        child->group = scope->group;
        child->work = work;
        child->next = scope->children;
        scope->children = child;
        if (!fl_group_start(scope->group, run_child, child)) child = NULL;
    } else {
        fl_group_cancel(scope->group);
        fl_drop(work);
    }
    // A refused start carries no result slot. Even if the body discards
    // this right, cancellation forces the enclosing scope to report it.
    return fl_make(0, 1, 0, (Word[]){(Word)child});
}

Word fl_task_await(Word handle) {
    Child *child = (Child *)fl_field(handle, 0);
    fl_drop(handle);
    if (!child) return refused();
    fl_group_wait(child->group, child);
    if (fl_group_cancelled(child->group) || !child->ready) return refused();
    return fl_make(0, 1, 0, &child->value);
}

Word fl_task_discard(Word handle) {
    fl_drop(handle);
    return 0; // Nil; the parent still drains the job.
}
