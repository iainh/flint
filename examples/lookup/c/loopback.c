#define _GNU_SOURCE
#include "loopback.h"
#include <errno.h>
#ifndef _WIN32
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>
#endif

#ifdef _WIN32
// Winsock: WSA_FLAG_NO_HANDLE_INHERIT matches SOCK_CLOEXEC, FIONBIO
// matches SOCK_NONBLOCK. Accepted sockets inherit the listener's
// nonblocking mode, but set it explicitly like Linux does.
typedef int socklen_t_;
static FlSocket open_socket(void) {
    fl_sockets_init();
    SOCKET s = WSASocketW(AF_INET, SOCK_STREAM, IPPROTO_TCP, NULL, 0, WSA_FLAG_NO_HANDLE_INHERIT);
    if (s == INVALID_SOCKET) return fl_socket_errno(), FL_NO_SOCKET;
    u_long on = 1;
    if (ioctlsocket(s, FIONBIO, &on)) {
        fl_socket_errno();
        int error = errno;
        closesocket(s);
        errno = error;
        return FL_NO_SOCKET;
    }
    return s;
}
#else
typedef socklen_t socklen_t_;
// ROADMAP 0.8, DESIGN §18. Linux accept(2): accepted sockets don't
// inherit O_NONBLOCK. Set both flags atomically at descriptor creation.
static const int flags = SOCK_NONBLOCK | SOCK_CLOEXEC;
static FlSocket open_socket(void) { return socket(AF_INET, SOCK_STREAM | flags, 0); }
#endif

static FlSocket failed(FlSocket fd) {
    fl_socket_errno();
    int error = errno;
    fl_close_socket(fd);
    errno = error;
    return FL_NO_SOCKET;
}

FlSocket fl_listen(uint16_t *port) {
    FlSocket fd = open_socket();
    if (fd == FL_NO_SOCKET) return fd;
    struct sockaddr_in addr = {.sin_family = AF_INET};
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t_ size = sizeof addr;
    if (bind(fd, (struct sockaddr *)&addr, size) < 0 || listen(fd, SOMAXCONN) < 0 ||
        getsockname(fd, (struct sockaddr *)&addr, &size) < 0) return failed(fd);
    *port = ntohs(addr.sin_port);
    return fd;
}

FlSocket fl_connect(uint16_t port) {
    FlSocket fd = open_socket();
    if (fd == FL_NO_SOCKET) return fd;
    struct sockaddr_in addr = {.sin_family = AF_INET, .sin_port = htons(port)};
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    // https://man7.org/linux/man-pages/man2/connect.2.html (EINPROGRESS);
    // Winsock reports WSAEWOULDBLOCK for the same pending connection.
    if (connect(fd, (struct sockaddr *)&addr, sizeof addr) < 0) {
#ifdef _WIN32
        if (WSAGetLastError() != WSAEWOULDBLOCK) return failed(fd);
#else
        if (errno != EINPROGRESS) return failed(fd);
#endif
    }
    return fd;
}

FlSocket fl_accept(FlSocket listener) {
#ifdef _WIN32
    SOCKET fd = accept(listener, NULL, NULL);
    if (fd == INVALID_SOCKET) return fl_socket_errno(), FL_NO_SOCKET;
    u_long on = 1;
    SetHandleInformation((HANDLE)fd, HANDLE_FLAG_INHERIT, 0);
    if (ioctlsocket(fd, FIONBIO, &on)) return failed(fd);
    return fd;
#else
    int fd;
    do fd = accept4(listener, NULL, NULL, flags); while (fd < 0 && errno == EINTR);
    return fd;
#endif
}

// Linux send(2), recv(2): short transfers aren't readiness boundaries.
// Drain each part up to EAGAIN without consuming bytes past the frame.
// Winsock sockets never raise SIGPIPE and have no MSG_MORE.
static int transfer(FlSocket fd, FlFrame *f, int sending) {
    const size_t header = sizeof f->prefix;
    for (;;) {
        unsigned char *bytes;
        size_t remaining;
        int more = 0;
        if (f->offset < header) {
            bytes = (unsigned char *)&f->prefix + f->offset;
            remaining = header - f->offset;
#ifdef MSG_MORE
            if (sending && f->len) more = MSG_MORE;
#endif
        } else {
            if (!sending) f->len = ntohs(f->prefix);
            if (f->len > sizeof f->data) {
                errno = EMSGSIZE;
                return -1;
            }
            size_t done = f->offset - header;
            if (done == f->len) return 1;
            bytes = f->data + done;
            remaining = f->len - done;
        }
#ifdef _WIN32
        (void)more;
        int n = sending ? send(fd, (const char *)bytes, (int)remaining, 0)
                        : recv(fd, (char *)bytes, (int)remaining, 0);
        if (n < 0) fl_socket_errno();
#else
        ssize_t n = sending ? send(fd, bytes, remaining, MSG_DONTWAIT | MSG_NOSIGNAL | more)
                            : recv(fd, bytes, remaining, MSG_DONTWAIT);
#endif
        if (n > 0) f->offset += (size_t)n;
        else if (n == 0) {
            errno = EPROTO;
            return -1;
        } else if (errno == EAGAIN || errno == EWOULDBLOCK) return 0;
        else if (errno != EINTR) return -1;
    }
}

int fl_frame_send(FlSocket fd, FlFrame *f) {
    if (f->len > sizeof f->data) {
        errno = EMSGSIZE;
        return -1;
    }
    f->prefix = htons((uint16_t)f->len);
    return transfer(fd, f, 1);
}

int fl_frame_recv(FlSocket fd, FlFrame *f) {
    return transfer(fd, f, 0);
}
