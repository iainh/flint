#define _GNU_SOURCE
#include "rt.h"
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

// Elapsed time includes waits for children and cannot jump with wall time.
Word fl_process_monotonic_ns(void) {
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now)) fl_trap(__FILE__, __LINE__, 1, "monotonic clock unavailable");
    return (Word)now.tv_sec * 1000000000 + now.tv_nsec;
}

// pipe(7), poll(2): either pipe can fill while the other stays open. Read
// once per ready descriptor for fairness, including on POLLHUP until EOF.
static int capture(struct pollfd pipes[2], FlBuffer streams[2]) {
    while (pipes[0].fd >= 0 || pipes[1].fd >= 0) {
        if (poll(pipes, 2, -1) < 0) {
            if (errno == EINTR) continue;
            return errno;
        }
        for (int i = 0; i < 2; i++) {
            if (!pipes[i].revents) continue;
            FlBuffer *b = &streams[i];
            if (b->len == b->cap) {
                if (b->cap > INT64_MAX / 2) return EOVERFLOW;
                size_t cap = b->cap ? 2 * b->cap : 8192;
                if (!fl_buffer_grow(b, cap)) return ENOMEM;
            }
            ssize_t n = read(pipes[i].fd, b->data + b->len, b->cap - b->len);
            if (n < 0) {
                if (errno == EINTR) continue;
                return errno;
            }
            if (!n) {
                close(pipes[i].fd);
                pipes[i].fd = -1;
            }
            b->len += n;
        }
    }
    return 0;
}

// glibc sysdeps/unix/sysv/linux/spawni.c and musl src/process/posix_spawn.c
// report exec errors to the caller, separate from a real exit status of 127.
// Unlike execvp, their current posix_spawnp paths don't run sh on ENOEXEC.
static int execute(char **argv, FlBuffer streams[2], int *status) {
    posix_spawn_file_actions_t actions;
    int err = posix_spawn_file_actions_init(&actions);
    if (err) return err;
    struct pollfd pipes[2] = {{-1, POLLIN, 0}, {-1, POLLIN, 0}};
    int writers[2] = {-1, -1};
    err = posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0);
    for (int i = 0; !err && i < 2; i++) {
        int pair[2];
        if (pipe2(pair, O_CLOEXEC)) {
            err = errno;
            break;
        }
        pipes[i].fd = pair[0];
        writers[i] = pair[1];
        // A host may have closed standard descriptors. Keep dup2 sources
        // out of the range overwritten by the ordered spawn actions.
        if (writers[i] <= 2) {
            writers[i] = fcntl(pair[1], F_DUPFD_CLOEXEC, 3);
            if (writers[i] < 0) err = errno;
            close(pair[1]);
        }
        if (!err) err = posix_spawn_file_actions_adddup2(&actions, writers[i], i + 1);
    }
    pid_t pid;
    if (!err) err = posix_spawnp(&pid, argv[0], &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    for (int i = 0; i < 2; i++) if (writers[i] >= 0) close(writers[i]);
    if (!err) {
        err = capture(pipes, streams);
        // On capture failure the child could block forever in write(2).
        if (err) kill(pid, SIGKILL);
        while (waitpid(pid, status, 0) < 0) {
            if (errno == EINTR) continue;
            if (!err) err = errno;
            break;
        }
    }
    for (int i = 0; i < 2; i++) if (pipes[i].fd >= 0) close(pipes[i].fd);
    return err;
}

static Word launch(Word program, Word args, int replace) {
    // Keep the original list alive for the borrowed argv strings. fl_field
    // gives us an extra reference to each managed field (runtime.c).
    size_t count = 1, cap = 16;
    char **argv = malloc(cap * sizeof *argv);
    const char *error = NULL;
    if (!argv) error = "out of memory";
    else if (!fl_length(program)) error = "empty program name";
    else if (memchr(fl_bytes(program), 0, fl_length(program))) error = "NUL in program name";
    else argv[0] = (char *)fl_bytes(program);
    Word items = fl_copy(args);
    while (!error && fl_tag(items)) {
        if (count + 1 == cap) {
            char **next = reallocarray(argv, cap * 2, sizeof *argv);
            if (!next) {
                error = "out of memory";
                break;
            }
            argv = next;
            cap *= 2;
        }
        Word item = fl_field(items, 0), tail = fl_field(items, 1);
        if (memchr(fl_bytes(item), 0, fl_length(item))) error = "NUL in argument";
        argv[count++] = (char *)fl_bytes(item);
        fl_drop(item);
        fl_drop(items);
        items = tail;
    }
    fl_drop(items);
    FlBuffer streams[2] = {0};
    int status = 0;
    if (!error) {
        argv[count] = NULL;
        int err;
        if (replace) {
            // Use the exact output path, never PATH or a shell. Keep stdin,
            // stdout and the PID so a terminal can signal the program directly.
            const char *path = fl_bytes(program);
            const char *slash = strrchr(path, '/');
            if (slash) argv[0] = (char *)slash + 1;
            execv(path, argv);
            err = errno;
        } else err = execute(argv, streams, &status);
        if (err) {
            // Callers match a stable name for a missing program (process_win.c).
            error = err == ENOENT ? "FileNotFound" : strerror(err);
            // A C host can select a locale with non-UTF-8 diagnostics.
            if (!fl_valid_utf8((const unsigned char *)error, strlen(error)))
                error = "subprocess error";
        }
    }
    free(argv);
    fl_drop(args);
    fl_drop(program);
    Word value;
    if (error) {
        free(streams[0].storage);
        free(streams[1].storage);
        value = fl_literal(error, strlen(error));
    } else {
        Word code = WIFEXITED(status) ? WEXITSTATUS(status) : -WTERMSIG(status);
        value = fl_make(0, 3, 6, (Word[]){code, fl_buffer_finish(&streams[0]),
                                         fl_buffer_finish(&streams[1])});
    }
    return fl_make(error != NULL, 1, 1, &value);
}

Word fl_process_run(Word program, Word args) { return launch(program, args, 0); }
Word fl_process_exec(Word path, Word args) { return launch(path, args, 1); }

Word fl_process_sleep_ms(Word ms) {
    if (ms > 0) {
        struct timespec delay = {ms / 1000, (ms % 1000) * 1000000};
        while (nanosleep(&delay, &delay) && errno == EINTR) {}
    }
    return 0;
}

Word fl_process_host_target(void) {
#ifdef __aarch64__
    const char target[] = "aarch64-linux-gnu";
#else
    const char target[] = "x86_64-linux-gnu";
#endif
    return fl_literal(target, sizeof target - 1);
}

Word fl_process_env(Word name) {
    // getenv(3) never matches a name containing '='. Reject NUL explicitly.
    const char *value = memchr(fl_bytes(name), 0, fl_length(name)) ? NULL : getenv(fl_bytes(name));
    fl_drop(name);
    if (!value || !fl_valid_utf8((const unsigned char *)value, strlen(value))) return fl_make(1, 1, 0, (Word[]){0});
    Word text = fl_literal(value, strlen(value));
    return fl_make(0, 1, 1, &text);
}

Word fl_process_stderr_color(void) {
    if (!isatty(STDERR_FILENO)) return 0;
    const char *no_color = getenv("NO_COLOR");
    if (no_color && no_color[0] != '\0') return 0;
    const char *term = getenv("TERM");
    if (term && strcmp(term, "dumb") == 0) return 0;
    return 1;
}
