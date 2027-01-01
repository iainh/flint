// cc -std=c11 -pthread tests/owner.c examples/lookup/c/owner.c examples/lookup/c/reactor.c -lsqlite3 -o test-owner
#include "../examples/lookup/c/owner.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <unistd.h>

// eventfd(2) coalesces writes. Count notifications, not poll returns.
static void wait_for(int fd, uint64_t remaining) {
    struct pollfd p = { .fd = fd, .events = POLLIN };
    while (remaining) {
        assert(poll(&p, 1, 5000) == 1);
        uint64_t count;
        assert(read(fd, &count, sizeof count) == sizeof count);
        assert(count <= remaining);
        remaining -= count;
    }
}

int main(void) {
    alarm(15);
    int fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    assert(fd >= 0 && !fl_owner_new(fd, 0));
    FlOwner *a = fl_owner_new(fd, 2), *b = fl_owner_new(fd, 9);
    assert(a && b);
    assert(fl_owner_submit(a, 71, 1, 1) == 1);
    wait_for(fd, 1);
    assert(fl_owner_entered(a) && fl_owner_live(a) == 1);
    assert(fl_owner_submit(a, 72, 2, 1) == 1);
    assert(fl_owner_submit(a, 73, 3, 0) == 0);
    fl_owner_cancel(a, 71);
    fl_owner_cancel(a, 71);
    fl_owner_cancel(a, 72);

    // ROADMAP 0.8: the second connection makes progress with the first
    // still inside C. Unread completions keep all nine slots reserved.
    for (unsigned i = 2; i <= 10; ++i) assert(fl_owner_submit(b, i + 10, i, 0) == 1);
    wait_for(fd, 9);
    assert(!fl_owner_live(b) && fl_owner_submit(b, 21, 1, 0) == 0);
    FlReply r;
    assert(fl_owner_entered(a) && fl_owner_live(a) == 1 && !fl_owner_take(a, &r));
    for (unsigned i = 2; i <= 10; ++i) {
        char expected[16];
        snprintf(expected, sizeof expected, "user-%u", i);
        assert(fl_owner_take(b, &r) && r.token == i + 10 && r.status == 0);
        assert(!strcmp(r.text, expected));
        free(r.text);
    }
    fl_owner_release(a);
    wait_for(fd, 2);
    assert(!fl_owner_live(a) && !fl_owner_entered(a));
    for (unsigned i = 71; i <= 72; ++i) {
        assert(fl_owner_take(a, &r) && r.token == i && r.status == 1 && !r.text);
    }
    assert(!fl_owner_take(a, &r));

    // Reuse both slots. Truncating this missing ID to 32 bits would hit 1.
    assert(fl_owner_submit(a, 73, INT64_C(4294967297), 0) == 1);
    assert(fl_owner_submit(a, 74, 1, 0) == 1);
    wait_for(fd, 2);
    assert(fl_owner_take(a, &r) && r.token == 73 && r.status == -1 && !r.text);
    assert(fl_owner_take(a, &r) && r.token == 74 && !r.status);
    fl_owner_free(a);
    assert(!strcmp(r.text, "user-1"));
    free(r.text);

    // Shutdown owns an unread string, an active callback and a queued job.
    assert(fl_owner_submit(b, 21, 3, 0) == 1);
    assert(fl_owner_submit(b, 22, 4, 1) == 1);
    assert(fl_owner_submit(b, 23, 5, 1) == 1);
    wait_for(fd, 2);
    assert(fl_owner_entered(b));
    fl_owner_free(b);
    wait_for(fd, 2);
    assert(close(fd) == 0);
}
