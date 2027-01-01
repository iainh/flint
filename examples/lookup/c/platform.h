#ifndef LOOKUP_C_PLATFORM_H
#define LOOKUP_C_PLATFORM_H

// Sockets, threads and the monotonic clock for the lookup example. POSIX
// uses BSD sockets and pthreads; Windows uses Winsock2 and the Win32
// primitives that src/pal_thread.h wraps for the runtime.
#include <stdint.h>

#ifdef _WIN32
// select() takes a fixed-size fd_set: 64 sockets by default. One exchange
// uses up to 64 clients, 64 servers, a listener and the wake socket.
#ifndef FD_SETSIZE
#define FD_SETSIZE 512
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <process.h>
// Clang and cl targeting MSVC forward this to lld-link, so flint.toml needs
// no Windows-only link entry. MinGW builds pass -lws2_32 themselves.
#ifdef _MSC_VER
#pragma comment(lib, "ws2_32.lib")
#endif

typedef SOCKET FlSocket;
#define FL_NO_SOCKET INVALID_SOCKET
#define fl_close_socket closesocket

typedef SRWLOCK fl_mutex;
typedef CONDITION_VARIABLE fl_cond;
typedef INIT_ONCE fl_once;
typedef HANDLE fl_thread;
#define FL_MUTEX_INIT SRWLOCK_INIT
#define FL_ONCE_INIT INIT_ONCE_STATIC_INIT
#define FL_THREAD_FN(name) static unsigned __stdcall name(void *data)
#define FL_THREAD_RETURN 0

static inline void fl_mutex_init(fl_mutex *m) { InitializeSRWLock(m); }
static inline void fl_mutex_destroy(fl_mutex *m) { (void)m; }
static inline void fl_mutex_lock(fl_mutex *m) { AcquireSRWLockExclusive(m); }
static inline void fl_mutex_unlock(fl_mutex *m) { ReleaseSRWLockExclusive(m); }
static inline void fl_cond_init(fl_cond *c) { InitializeConditionVariable(c); }
static inline void fl_cond_destroy(fl_cond *c) { (void)c; }
static inline void fl_cond_wait(fl_cond *c, fl_mutex *m) { SleepConditionVariableSRW(c, m, INFINITE, 0); }
static inline void fl_cond_signal(fl_cond *c) { WakeConditionVariable(c); }

static BOOL CALLBACK fl_once_trampoline(PINIT_ONCE once, void *fn, void **context) {
    (void)once;
    (void)context;
    ((void (*)(void))fn)();
    return TRUE;
}
static inline void fl_call_once(fl_once *once, void (*fn)(void)) {
    InitOnceExecuteOnce(once, fl_once_trampoline, (void *)fn, NULL);
}

static inline int fl_thread_start(fl_thread *t, unsigned(__stdcall *fn)(void *), void *data) {
    uintptr_t h = _beginthreadex(NULL, 0, fn, data, 0, NULL);
    if (!h) return -1;
    *t = (HANDLE)h;
    return 0;
}
static inline void fl_thread_join(fl_thread t) {
    WaitForSingleObject(t, INFINITE);
    CloseHandle(t);
}

static inline int64_t fl_now_ns(void) {
    static LARGE_INTEGER frequency;
    LARGE_INTEGER now;
    if (!frequency.QuadPart) QueryPerformanceFrequency(&frequency);
    QueryPerformanceCounter(&now);
    int64_t f = frequency.QuadPart, t = now.QuadPart;
    return t / f * 1000000000 + t % f * 1000000000 / f;
}

// Winsock reports failures through WSAGetLastError. Map the codes the
// example distinguishes onto errno so both platforms share one protocol.
#include <errno.h>
static inline int fl_socket_errno(void) {
    int error = WSAGetLastError();
    switch (error) {
    case WSAEWOULDBLOCK: return errno = EAGAIN;
    case WSAEINPROGRESS: return errno = EINPROGRESS;
    case WSAEINTR: return errno = EINTR;
    case WSAEMSGSIZE: return errno = EMSGSIZE;
    case WSAECONNRESET: return errno = ECONNRESET;
    case WSAEINVAL: return errno = EINVAL;
    default: return errno = EIO;
    }
}

// WSAStartup is reference counted. The example never calls WSACleanup:
// sockets stay valid until process exit, like the atexit teardown expects.
static void fl_winsock_start(void) {
    WSADATA data;
    WSAStartup(MAKEWORD(2, 2), &data);
}
static inline void fl_sockets_init(void) {
    static fl_once once = FL_ONCE_INIT;
    fl_call_once(&once, fl_winsock_start);
}
#else
#include <errno.h>
#include <pthread.h>
#include <time.h>
#include <unistd.h>

typedef int FlSocket;
#define FL_NO_SOCKET (-1)
#define fl_close_socket close

typedef pthread_mutex_t fl_mutex;
typedef pthread_cond_t fl_cond;
typedef pthread_once_t fl_once;
typedef pthread_t fl_thread;
#define FL_MUTEX_INIT PTHREAD_MUTEX_INITIALIZER
#define FL_ONCE_INIT PTHREAD_ONCE_INIT
#define FL_THREAD_FN(name) static void *name(void *data)
#define FL_THREAD_RETURN NULL

static inline void fl_mutex_init(fl_mutex *m) { pthread_mutex_init(m, NULL); }
static inline void fl_mutex_destroy(fl_mutex *m) { pthread_mutex_destroy(m); }
static inline void fl_mutex_lock(fl_mutex *m) { pthread_mutex_lock(m); }
static inline void fl_mutex_unlock(fl_mutex *m) { pthread_mutex_unlock(m); }
static inline void fl_cond_init(fl_cond *c) { pthread_cond_init(c, NULL); }
static inline void fl_cond_destroy(fl_cond *c) { pthread_cond_destroy(c); }
static inline void fl_cond_wait(fl_cond *c, fl_mutex *m) { pthread_cond_wait(c, m); }
static inline void fl_cond_signal(fl_cond *c) { pthread_cond_signal(c); }
static inline void fl_call_once(fl_once *once, void (*fn)(void)) { pthread_once(once, fn); }
static inline int fl_thread_start(fl_thread *t, void *(*fn)(void *), void *data) {
    return pthread_create(t, NULL, fn, data) ? -1 : 0;
}
static inline void fl_thread_join(fl_thread t) { pthread_join(t, NULL); }

static inline int64_t fl_now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}
static inline int fl_socket_errno(void) { return errno; }
static inline void fl_sockets_init(void) {}
#endif

// Network byte order without <endian.h>, which Windows lacks.
static inline void fl_store_be64(unsigned char *out, uint64_t value) {
    for (int i = 7; i >= 0; i--, value >>= 8) out[i] = (unsigned char)value;
}
static inline uint64_t fl_load_be64(const unsigned char *in) {
    uint64_t value = 0;
    for (int i = 0; i < 8; i++) value = value << 8 | in[i];
    return value;
}

#endif
