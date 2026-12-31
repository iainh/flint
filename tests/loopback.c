// cc -std=c11 tests/loopback.c examples/lookup/c/loopback.c -o test-loopback
#include "../examples/lookup/c/loopback.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static void nonblocking(int fd) {
    int flags = fcntl(fd, F_GETFL);
    assert(flags >= 0 && (flags & O_NONBLOCK));
}

static void ready(int fd, short events) {
    struct pollfd p = {.fd = fd, .events = events};
    assert(poll(&p, 1, 2000) == 1 && (p.revents & events));
}

static void deliver(int from, int to, FlFrame *out) {
    FlFrame in = {0};
    int rc;
    while ((rc = fl_frame_send(from, out)) == 0) ready(from, POLLOUT);
    assert(rc == 1);
    while ((rc = fl_frame_recv(to, &in)) == 0) ready(to, POLLIN);
    assert(rc == 1 && in.len == out->len && !memcmp(in.data, out->data, in.len));
}

static void round_trip(void) {
    uint16_t port = 0;
    int listener = fl_listen(&port);
    nonblocking(listener);
    struct sockaddr_in addr;
    socklen_t size = sizeof addr;
    assert(getsockname(listener, (struct sockaddr *)&addr, &size) == 0);
    assert(addr.sin_family == AF_INET && ntohl(addr.sin_addr.s_addr) == INADDR_LOOPBACK);
    assert(port && port == ntohs(addr.sin_port));
    assert(fl_accept(listener) == -1 && errno == EAGAIN);

    int client = fl_connect(port);
    nonblocking(client);
    ready(client, POLLOUT);
    int error = -1;
    size = sizeof error;
    assert(getsockopt(client, SOL_SOCKET, SO_ERROR, &error, &size) == 0 && !error);
    ready(listener, POLLIN);
    int server = fl_accept(listener);
    nonblocking(server);
    close(listener);

    FlFrame request = {.len = 256}, reply = {0};
    for (size_t i = 0; i < request.len; ++i) request.data[i] = (unsigned char)i;
    deliver(client, server, &request);
    deliver(server, client, &reply);
    close(client);
    close(server);
}

// SOCK_STREAM doesn't preserve message boundaries (socket(2)). Withhold
// each next byte until the reader has exhausted the previous fragment.
static void fragments(void) {
    const unsigned char wire[] = {0, 3, 9, 0, 255};
    for (size_t end = 0; end <= sizeof wire; ++end) {
        int s[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, s) == 0);
        FlFrame in = {0};
        for (size_t i = 0; i < end; ++i) {
            assert(fl_frame_recv(s[1], &in) == 0);
            assert(write(s[0], wire + i, 1) == 1);
        }
        close(s[0]);
        if (end == sizeof wire) {
            assert(fl_frame_recv(s[1], &in) == 1);
            assert(in.len == 3 && !memcmp(in.data, wire + 2, 3));
        } else assert(fl_frame_recv(s[1], &in) == -1 && errno == EPROTO);
        close(s[1]);
    }
}

static void backpressure(void) {
    int s[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, s) == 0);
    FlFrame out = {.len = 3, .data = {7, 0, 8}};
    size_t queued = 0;
    while (write(s[0], "x", 1) == 1) ++queued;
    assert(queued && errno == EAGAIN);
    assert(fl_frame_send(s[0], &out) == 0);
    // Free one small write on Linux so the prefix can fit before the body.
    char byte;
    assert(read(s[1], &byte, 1) == 1);
    assert(fl_frame_send(s[0], &out) == 0);
    while (--queued) assert(read(s[1], &byte, 1) == 1 && byte == 'x');
    unsigned char wire[5];
    assert(read(s[1], wire, sizeof wire) == 2 && wire[0] == 0 && wire[1] == 3);
    assert(fl_frame_send(s[0], &out) == 1);
    assert(read(s[1], wire, sizeof wire) == 3 && !memcmp(wire, out.data, 3));
    close(s[1]);
    assert(fl_frame_send(s[0], &(FlFrame){0}) == -1 && errno == EPIPE);
    close(s[0]);
}

static void oversized(void) {
    int s[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, s) == 0);
    FlFrame out = {.len = 257}, in = {0};
    assert(fl_frame_send(s[0], &out) == -1 && errno == EMSGSIZE);
    assert(fl_frame_recv(s[1], &in) == 0);
    assert(write(s[0], "\1\1", 2) == 2);
    assert(fl_frame_recv(s[1], &in) == -1 && errno == EMSGSIZE);
    close(s[0]);
    close(s[1]);
}

int main(void) {
    signal(SIGPIPE, SIG_DFL);
    round_trip();
    fragments();
    backpressure();
    oversized();
}
