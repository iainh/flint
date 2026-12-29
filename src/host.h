#ifndef FLINT_HOST_H
#define FLINT_HOST_H

#include <stdint.h>

typedef struct FlHost FlHost;
typedef struct FlContext FlContext;

enum {
    FL_HOST_OK, FL_HOST_BUSY, FL_HOST_CLOSING, FL_HOST_WRONG_RUNTIME,
    FL_HOST_WRONG_THREAD, FL_HOST_FAILURE
};

// DESIGN §18: protect the host, context and code from before dispatch through
// return, even on refusal. Active counts admitted calls, not approaching ones.
FlHost *fl_host_new(unsigned permits);
void fl_host_close(FlHost *host);
unsigned fl_host_active(FlHost *host);
// Stop dispatch and drain adapters before reclamation. Returns Busy until
// closed with no calls or contexts. Serialize final free with all host use.
int fl_host_free(FlHost *host);

// Write out only on success. The creating thread must outlive the context
// and drop it once, after dispatch stops, even if admission has closed.
int fl_host_create(FlHost *host, int64_t input, FlContext **out, int64_t (*factory)(int64_t));
int fl_host_call(FlHost *host, FlContext *ctx, int64_t *out, int64_t (*read)(int64_t));
int fl_host_drop(FlHost *host, FlContext *ctx);

#endif
