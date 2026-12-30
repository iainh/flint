// cc -DFLINT_NO_MAIN tests/process.c src/{runtime,process}.c -o test-process
#define _GNU_SOURCE
#include "../src/rt.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <dirent.h>
#include <errno.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#define text(s) fl_literal(s, sizeof(s) - 1)

static Word empty(void) { return fl_make(0, 0, 0, NULL); }
static Word cons(Word head, Word tail) { return fl_make(1, 2, 3, (Word[]){head, tail}); }

static Word output(Word result, Word code) {
    assert(fl_tag(result) == 0);
    Word out = fl_field(result, 0);
    fl_drop(result);
    assert(fl_tag(out) == 0 && fl_field(out, 0) == code);
    return out;
}

static void failure(Word result) {
    assert(fl_tag(result) == 1);
    Word reason = fl_field(result, 0);
    assert(fl_length(reason) > 0);
    fl_drop(reason);
    fl_drop(result);
}

static int descriptors(void) {
    DIR *dir = opendir("/proc/self/fd");
    assert(dir);
    int n = 0;
    while (readdir(dir)) n++;
    assert(!closedir(dir));
    return n - 3; // exclude ., .. and dir itself
}

int main(int argc, char **argv) {
    if (argc > 1) {
        assert(argc == 22 && !strcmp(argv[1], "a b; $HOME *") && !*argv[2]);
        char block[4096];
        assert(read(0, block, 1) == 0);
        for (int i = 0; i < 512; i++) {
            memset(block, i, sizeof block);
            assert(write(2, block, sizeof block) == sizeof block);
            block[0] ^= 1;
            assert(write(1, block, sizeof block) == sizeof block);
        }
        close(1);
        assert(write(2, "!", 1) == 1);
        return 127;
    }

    alarm(30);
    int before = descriptors();
    Word args = empty();
    for (int i = 0; i < 20; i++) args = cons(text(""), args);
    args = cons(text("a b; $HOME *"), args);
    Word out = output(fl_process_run(text("/proc/self/exe"), args), 127);
    for (int fd = 1; fd <= 2; fd++) {
        Word bytes = fl_field(out, fd);
        const unsigned char *data = (const unsigned char *)fl_bytes(bytes);
        assert(fl_length(bytes) == 512 * 4096 + (fd == 2));
        assert(data[fl_length(bytes)] == 0);
        for (int i = 0; i < 512 * 4096; i++)
            assert(data[i] == (unsigned char)((i / 4096) ^ (fd == 1 && i % 4096 == 0)));
        if (fd == 2) assert(data[512 * 4096] == '!');
        fl_drop(bytes);
    }
    fl_drop(out);

    out = output(fl_process_run(text("sh"), cons(text("-c"), cons(text("kill -TERM $$"), empty()))), -SIGTERM);
    for (int i = 1; i <= 2; i++) {
        Word bytes = fl_field(out, i);
        assert(!fl_length(bytes));
        fl_drop(bytes);
    }
    fl_drop(out);
    failure(fl_process_run(text(""), empty()));
    failure(fl_process_run(text("true\0hidden"), empty()));
    failure(fl_process_run(text("true"), cons(text("x\0y"), empty())));
    failure(fl_process_run(text("/dev/null/missing"), empty()));

    // Executable text without a shebang must not fall back to /bin/sh.
    char path[] = "./process-test-XXXXXX";
    int fd = mkstemp(path);
    assert(fd >= 0 && write(fd, "exit 0\n", 7) == 7 && !fchmod(fd, 0700) && !close(fd));
    Word result = fl_process_run(fl_literal(path, strlen(path)), empty());
    assert(!unlink(path));
    failure(result);

    // Permit the first pipe only. A partial setup must release both ends.
    struct rlimit saved;
    assert(!getrlimit(RLIMIT_NOFILE, &saved));
    struct rlimit limit = saved;
    limit.rlim_cur = before + 2;
    assert(!setrlimit(RLIMIT_NOFILE, &limit));
    result = fl_process_run(text("true"), empty());
    assert(!setrlimit(RLIMIT_NOFILE, &saved));
    failure(result);
    fl_drop(output(fl_process_run(text("true"), empty()), 0));
    assert(descriptors() == before);
    assert(waitpid(-1, NULL, WNOHANG) == -1 && errno == ECHILD);
    return 0;
}
