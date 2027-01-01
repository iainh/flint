#ifndef LOOKUP_C_OWNER_H
#define LOOKUP_C_OWNER_H

#include "platform.h"
#include <stdint.h>

typedef struct FlOwner FlOwner;
typedef struct {
    unsigned token;
    int status; // 0 success, 1 cancelled, -1 failure (including no row)
    char *text; // Caller frees on success, NULL otherwise.
} FlReply;

// Borrow the reactor wake socket through free (see fl_wake). Drain replies after each wake.
// Free with no concurrent callers. It opens the gate and joins the owner.
FlOwner *fl_owner_new(FlSocket wake_fd, unsigned capacity);
void fl_owner_free(FlOwner *owner);

// Use distinct outstanding tokens. 1 accepted, 0 full, -1 failure.
// Only taking a reply frees capacity. Take returns 1 on transfer, else 0.
int fl_owner_submit(FlOwner *owner, unsigned token, int64_t id, int hold);
int fl_owner_take(FlOwner *owner, FlReply *out);
void fl_owner_cancel(FlOwner *owner, unsigned token);

// A held lookup signals entry from inside sqlite3_step. Cancellation alone
// never opens the gate. Release after entry to let the callback return.
int fl_owner_entered(FlOwner *owner);
void fl_owner_release(FlOwner *owner);
int fl_owner_live(FlOwner *owner);

#endif
