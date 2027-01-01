#ifndef FLINT_PAL_THREAD_H
#define FLINT_PAL_THREAD_H
// Internal threading layer shared by pool.c, host.c and C examples. POSIX
// maps to pthreads; Windows maps to slim reader/writer locks, condition
// variables, one-time initialization and _beginthreadex. Every call returns
// 0 on success. Locks and conditions need no destruction on Windows.
//
// Define thread entry points with PAL_THREAD_FN(name) and return
// PAL_THREAD_RETURN so the same body has each platform's signature.
#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <process.h>

typedef SRWLOCK pal_mutex;
typedef CONDITION_VARIABLE pal_cond;
typedef INIT_ONCE pal_once;
typedef HANDLE pal_thread;
typedef DWORD pal_thread_id;
#define PAL_MUTEX_INIT SRWLOCK_INIT
#define PAL_COND_INIT CONDITION_VARIABLE_INIT
#define PAL_ONCE_INIT INIT_ONCE_STATIC_INIT
#define PAL_THREAD_FN(name) unsigned __stdcall name(void *arg)
#define PAL_THREAD_RETURN 0

static inline int pal_mutex_init(pal_mutex *m) { InitializeSRWLock(m); return 0; }
static inline void pal_mutex_destroy(pal_mutex *m) { (void)m; }
static inline void pal_mutex_lock(pal_mutex *m) { AcquireSRWLockExclusive(m); }
static inline void pal_mutex_unlock(pal_mutex *m) { ReleaseSRWLockExclusive(m); }
static inline int pal_cond_init(pal_cond *c) { InitializeConditionVariable(c); return 0; }
static inline void pal_cond_destroy(pal_cond *c) { (void)c; }
// SleepConditionVariableSRW reacquires the lock before returning, even on
// a spurious wake. Callers already loop on their predicate.
static inline void pal_cond_wait(pal_cond *c, pal_mutex *m) { SleepConditionVariableSRW(c, m, INFINITE, 0); }
static inline void pal_cond_signal(pal_cond *c) { WakeConditionVariable(c); }
static inline void pal_cond_broadcast(pal_cond *c) { WakeAllConditionVariable(c); }

static BOOL CALLBACK pal_once_trampoline(PINIT_ONCE once, PVOID run, PVOID *context) {
    (void)once;
    (void)context;
    ((void (*)(void))run)();
    return TRUE;
}
static inline void pal_call_once(pal_once *once, void (*run)(void)) {
    InitOnceExecuteOnce(once, pal_once_trampoline, (PVOID)run, NULL);
}

static inline int pal_thread_start(pal_thread *t, unsigned (__stdcall *run)(void *), void *arg) {
    // _beginthreadex, unlike CreateThread, initializes per-thread CRT state.
    uintptr_t handle = _beginthreadex(NULL, 0, run, arg, 0, NULL);
    if (!handle) return -1;
    *t = (HANDLE)handle;
    return 0;
}
static inline int pal_thread_join(pal_thread t) {
    DWORD status = WaitForSingleObject(t, INFINITE);
    CloseHandle(t);
    return status == WAIT_OBJECT_0 ? 0 : -1;
}
static inline int pal_thread_detach(pal_thread t) { return CloseHandle(t) ? 0 : -1; }
static inline pal_thread_id pal_thread_self(void) { return GetCurrentThreadId(); }
static inline int pal_thread_equal(pal_thread_id a, pal_thread_id b) { return a == b; }
// Count every processor group. GetSystemInfo stops at 64 logical CPUs.
static inline long pal_processor_count(void) { return (long)GetActiveProcessorCount(ALL_PROCESSOR_GROUPS); }
static inline void pal_yield(void) { SwitchToThread(); }
#else
#include <pthread.h>
#include <sched.h>
#include <unistd.h>

typedef pthread_mutex_t pal_mutex;
typedef pthread_cond_t pal_cond;
typedef pthread_once_t pal_once;
typedef pthread_t pal_thread;
typedef pthread_t pal_thread_id;
#define PAL_MUTEX_INIT PTHREAD_MUTEX_INITIALIZER
#define PAL_COND_INIT PTHREAD_COND_INITIALIZER
#define PAL_ONCE_INIT PTHREAD_ONCE_INIT
#define PAL_THREAD_FN(name) void *name(void *arg)
#define PAL_THREAD_RETURN NULL

static inline int pal_mutex_init(pal_mutex *m) { return pthread_mutex_init(m, NULL); }
static inline void pal_mutex_destroy(pal_mutex *m) { pthread_mutex_destroy(m); }
static inline void pal_mutex_lock(pal_mutex *m) { pthread_mutex_lock(m); }
static inline void pal_mutex_unlock(pal_mutex *m) { pthread_mutex_unlock(m); }
static inline int pal_cond_init(pal_cond *c) { return pthread_cond_init(c, NULL); }
static inline void pal_cond_destroy(pal_cond *c) { pthread_cond_destroy(c); }
static inline void pal_cond_wait(pal_cond *c, pal_mutex *m) { pthread_cond_wait(c, m); }
static inline void pal_cond_signal(pal_cond *c) { pthread_cond_signal(c); }
static inline void pal_cond_broadcast(pal_cond *c) { pthread_cond_broadcast(c); }
static inline void pal_call_once(pal_once *once, void (*run)(void)) { pthread_once(once, run); }
static inline int pal_thread_start(pal_thread *t, void *(*run)(void *), void *arg) {
    return pthread_create(t, NULL, run, arg);
}
static inline int pal_thread_join(pal_thread t) { return pthread_join(t, NULL); }
static inline int pal_thread_detach(pal_thread t) { return pthread_detach(t); }
static inline pal_thread_id pal_thread_self(void) { return pthread_self(); }
// POSIX pthread_equal(3): pthread_t need not be an integer.
static inline int pal_thread_equal(pal_thread_id a, pal_thread_id b) { return pthread_equal(a, b); }
static inline long pal_processor_count(void) { return sysconf(_SC_NPROCESSORS_ONLN); }
static inline void pal_yield(void) { sched_yield(); }
#endif
#endif
