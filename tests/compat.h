#ifndef FLINT_TEST_COMPAT_H
#define FLINT_TEST_COMPAT_H
// POSIX helpers the C runtime tests use, mapped onto the Microsoft C
// runtime on Windows so the same tests run under clang --target
// x86_64-pc-windows-msvc. Include after the system headers.
#include "../src/pal_thread.h"
#include <stdio.h>
#include <stdlib.h>
#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#include <process.h>

// alarm(2): abort a hung test after the timeout, with SIGALRM's status.
static DWORD WINAPI compat_watchdog(void *seconds) {
    Sleep((DWORD)(uintptr_t)seconds * 1000);
    fputs("test timed out\n", stderr);
    ExitProcess(142);
}
static inline unsigned alarm(unsigned seconds) {
    HANDLE thread = seconds ? CreateThread(NULL, 0, compat_watchdog, (void *)(uintptr_t)seconds, 0, NULL) : NULL;
    if (thread) CloseHandle(thread);
    return 0;
}
static inline int setenv(const char *name, const char *value, int overwrite) {
    (void)overwrite;
    return _putenv_s(name, value) ? -1 : 0;
}
#define pipe(fds) _pipe((fds), 65536, _O_BINARY)
#define dup2 _dup2
#define close _close
#define write _write
#define read _read
static inline void compat_sleep_us(unsigned us) { Sleep((us + 999) / 1000); }
#define sched_yield() ((void)SwitchToThread())
#define STDIN_FILENO 0
#else
#include <sched.h>
#include <time.h>
#include <unistd.h>
static inline void compat_sleep_us(unsigned us) {
    struct timespec t = {us / 1000000, (long)(us % 1000000) * 1000};
    nanosleep(&t, NULL);
}
#endif

// pthread_barrier_t is optional in POSIX and absent on Windows.
typedef struct {
    pal_mutex lock;
    pal_cond changed;
    unsigned count, waiting, generation;
} compat_barrier;

static inline int compat_barrier_init(compat_barrier *b, unsigned count) {
    *b = (compat_barrier){.count = count};
    return pal_mutex_init(&b->lock) || pal_cond_init(&b->changed);
}
static inline void compat_barrier_destroy(compat_barrier *b) {
    pal_cond_destroy(&b->changed);
    pal_mutex_destroy(&b->lock);
}
static inline void compat_barrier_wait(compat_barrier *b) {
    pal_mutex_lock(&b->lock);
    unsigned generation = b->generation;
    if (++b->waiting == b->count) {
        b->waiting = 0;
        b->generation++;
        pal_cond_broadcast(&b->changed);
    } else {
        while (generation == b->generation) pal_cond_wait(&b->changed, &b->lock);
    }
    pal_mutex_unlock(&b->lock);
}
#endif
