#define _GNU_SOURCE
#include "loopback.h"
#include <errno.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

// ROADMAP 0.8, DESIGN §18. Linux accept(2): accepted sockets don't
// inherit O_NONBLOCK. Set both flags atomically at descriptor creation.
static const int flags = SOCK_NONBLOCK | SOCK_CLOEXEC;

static int failed(int fd) {
    int error = errno;
    close(fd);
    errno = error;
    return -1;
}

int fl_listen(uint16_t *port) {
    int fd = socket(AF_INET, SOCK_STREAM | flags, 0);
    if (fd < 0) return -1;
    struct sockaddr_in addr = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t size = sizeof addr;
    if (bind(fd, (struct sockaddr *)&addr, size) < 0 || listen(fd, SOMAXCONN) < 0 ||
        getsockname(fd, (struct sockaddr *)&addr, &size) < 0) return failed(fd);
    *port = ntohs(addr.sin_port);
    return fd;
}

int fl_connect(uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM | flags, 0);
    if (fd < 0) return -1;
    struct sockaddr_in addr = {.sin_family = AF_INET, .sin_port = htons(port),
                               .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    // https://man7.org/linux/man-pages/man2/connect.2.html (EINPROGRESS)
    if (connect(fd, (struct sockaddr *)&addr, sizeof addr) < 0 && errno != EINPROGRESS)
        return failed(fd);
    return fd;
}

int fl_accept(int listener) {
    int fd;
    do fd = accept4(listener, NULL, NULL, flags); while (fd < 0 && errno == EINTR);
    return fd;
}

// Linux send(2), recv(2): short transfers aren't readiness boundaries.
// Drain each part up to EAGAIN without consuming bytes past the frame.
static int transfer(int fd, FlFrame *f, int sending) {
    const size_t header = sizeof f->prefix;
    for (;;) {
        unsigned char *bytes;
        size_t remaining;
        int more = 0;
        if (f->offset < header) {
            bytes = (unsigned char *)&f->prefix + f->offset;
            remaining = header - f->offset;
            if (sending && f->len) more = MSG_MORE;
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
        ssize_t n = sending ? send(fd, bytes, remaining, MSG_DONTWAIT | MSG_NOSIGNAL | more)
                            : recv(fd, bytes, remaining, MSG_DONTWAIT);
        if (n > 0) f->offset += (size_t)n;
        else if (n == 0) {
            errno = EPROTO;
            return -1;
        } else if (errno == EAGAIN || errno == EWOULDBLOCK) return 0;
        else if (errno != EINTR) return -1;
    }
}

int fl_frame_send(int fd, FlFrame *f) {
    if (f->len > sizeof f->data) {
        errno = EMSGSIZE;
        return -1;
    }
    f->prefix = htons((uint16_t)f->len);
    return transfer(fd, f, 1);
}

int fl_frame_recv(int fd, FlFrame *f) {
    return transfer(fd, f, 0);
}
