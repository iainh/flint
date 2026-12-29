#include "host.h"
#include "rt.h"
#include <pthread.h>
#include <stdlib.h>

struct FlHost {
    pthread_mutex_t lock;
    unsigned permits, active;
    size_t contexts;
    _Bool closed;
};

struct FlContext {
    FlHost *host;
    pthread_t owner;
    Word record;
};

FlHost *fl_host_new(unsigned permits) {
    if (!permits) return NULL;
    FlHost *host = calloc(1, sizeof *host);
    if (!host) return NULL;
    if (pthread_mutex_init(&host->lock, NULL)) {
        free(host);
        return NULL;
    }
    host->permits = permits;
    return host;
}

void fl_host_close(FlHost *host) {
    pthread_mutex_lock(&host->lock);
    host->closed = 1;
    pthread_mutex_unlock(&host->lock);
}

unsigned fl_host_active(FlHost *host) {
    pthread_mutex_lock(&host->lock);
    unsigned active = host->active;
    pthread_mutex_unlock(&host->lock);
    return active;
}

int fl_host_free(FlHost *host) {
    if (!host) return FL_HOST_FAILURE;
    pthread_mutex_lock(&host->lock);
    int ready = host->closed && !host->active && !host->contexts;
    pthread_mutex_unlock(&host->lock);
    if (!ready) return FL_HOST_BUSY;
    pthread_mutex_destroy(&host->lock);
    free(host);
    return FL_HOST_OK;
}

// DESIGN §18: synchronous entries on one thread share one permit. Only the
// outermost return detaches. Each frame still counts as an admitted call.
static _Thread_local FlHost *attached;
static _Thread_local unsigned depth;

static int enter(FlHost *host) {
    if (attached && attached != host) return FL_HOST_WRONG_RUNTIME;
    // Close and admission serialize here. Never wait for capacity inside C
    // or hold the lock across a call that can re-enter or request shutdown.
    pthread_mutex_lock(&host->lock);
    int status = FL_HOST_OK;
    if (host->closed) status = FL_HOST_CLOSING;
    else if (!attached && !host->permits) status = FL_HOST_BUSY;
    else {
        if (!attached) host->permits--;
        attached = host;
        depth++;
        host->active++;
    }
    pthread_mutex_unlock(&host->lock);
    return status;
}

static void leave(FlHost *host) {
    pthread_mutex_lock(&host->lock);
    host->active--;
    if (!--depth) {
        attached = NULL;
        host->permits++;
    }
    pthread_mutex_unlock(&host->lock);
}

int fl_host_create(FlHost *host, Word input, FlContext **out, Word (*factory)(Word)) {
    if (!host || !out || !factory) return FL_HOST_FAILURE;
    int status = enter(host);
    if (status) return status;
    FlContext *ctx = malloc(sizeof *ctx);
    if (ctx) {
        *ctx = (FlContext){ host, pthread_self(), factory(input) };
        // Transfer protection from the active factory to its registration
        // before leaving, even if the factory itself closed admission.
        pthread_mutex_lock(&host->lock);
        host->contexts++;
        pthread_mutex_unlock(&host->lock);
        *out = ctx;
    }
    leave(host);
    return ctx ? FL_HOST_OK : FL_HOST_FAILURE;
}

static int check_owner(FlHost *host, FlContext *ctx) {
    if (!host || !ctx) return FL_HOST_FAILURE;
    if (ctx->host != host) return FL_HOST_WRONG_RUNTIME;
    // POSIX pthread_equal(3): pthread_t need not be an integer.
    if (!pthread_equal(ctx->owner, pthread_self())) return FL_HOST_WRONG_THREAD;
    return FL_HOST_OK;
}

int fl_host_call(FlHost *host, FlContext *ctx, Word *out, Word (*read)(Word)) {
    if (!out || !read) return FL_HOST_FAILURE;
    int status = check_owner(host, ctx);
    if (status) return status;
    status = enter(host);
    if (status) return status;
    // rt.h: the callee consumes its argument. Keep the registration's owner.
    *out = read(fl_copy(ctx->record));
    leave(host);
    return FL_HOST_OK;
}

int fl_host_drop(FlHost *host, FlContext *ctx) {
    int status = check_owner(host, ctx);
    if (status) return status;
    // sqlite3_create_function_v2 can run xDestroy even on failure. Cleanup
    // needs neither admission nor a permit. Count it until release finishes.
    fl_drop(ctx->record);
    free(ctx);
    pthread_mutex_lock(&host->lock);
    host->contexts--;
    pthread_mutex_unlock(&host->lock);
    return FL_HOST_OK;
}
