// cc -DFLINT_NO_MAIN tests/bytes.c src/runtime.c src/bytes.c -o test-bytes
#define _DEFAULT_SOURCE
#include "../src/rt.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <fcntl.h>
#include <signal.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <unistd.h>

#define RAW(s) fl_literal(s, sizeof(s) - 1)

static Word ok(Word result) {
    assert(fl_tag(result) == 0);
    Word value = fl_field(result, 0);
    fl_drop(result);
    return value;
}

static void error_nil(Word result) {
    assert(fl_tag(result) == 1 && fl_field(result, 0) == 0);
    fl_drop(result);
}

static void rune(Word bytes, Word offset, Word scalar, Word next) {
    Word value = ok(fl_bytes_decode(bytes, offset));
    assert(fl_tag(value) == 0);
    assert(fl_field(value, 0) == scalar && fl_field(value, 1) == next);
    fl_drop(value);
}

static void same(Word bytes, const char *expected) {
    assert(fl_length(bytes) == (Word)strlen(expected));
    assert(!memcmp(fl_bytes(bytes), expected, strlen(expected)));
}

static void taken(Word bytes, const char *expected) {
    same(bytes, expected);
    fl_drop(bytes);
}

// Replace stdin's descriptor. stdio keeps its buffer, so drain it first.
static void use_stdin(int fd) {
    assert(dup2(fd, STDIN_FILENO) == STDIN_FILENO && close(fd) == 0);
    clearerr(stdin);
}

static int pipe_stdin(void) {
    int fds[2];
    assert(pipe(fds) == 0);
    use_stdin(fds[0]);
    return fds[1];
}

static void put(int fd, const char *text) {
    assert(write(fd, text, strlen(text)) == (ssize_t)strlen(text));
}

static void on_alarm(int signal) { (void)signal; }

// Read while a signal handler without SA_RESTART interrupts the wait.
static Word interrupted(const char *text, Word limit, Word line) {
    int out = pipe_stdin();
    pid_t child = fork();
    assert(child >= 0);
    if (!child) {
        usleep(300 * 1000);
        put(out, text);
        _exit(0);
    }
    close(out);
    struct sigaction action = {.sa_handler = on_alarm};
    sigemptyset(&action.sa_mask);
    assert(sigaction(SIGALRM, &action, NULL) == 0);
    struct itimerval timer = {.it_value = {.tv_usec = 50 * 1000}};
    assert(setitimer(ITIMER_REAL, &timer, NULL) == 0);
    Word result = fl_bytes_read_stdin_part(fl_literal("", 0), limit, line, 1);
    int status;
    assert(waitpid(child, &status, 0) == child && WIFEXITED(status));
    return ok(result);
}

static void check_stdin(void) {
    // An LSP frame arriving in pieces, read without blocking.
    int out = pipe_stdin();
    Word empty = fl_literal("", 0);
    Word part = ok(fl_bytes_read_stdin_part(fl_copy(empty), 8192, 1, 0));
    assert(part == empty); // nothing to read: the prefix comes back as is
    fl_drop(part);
    put(out, "Content-Le");
    part = ok(fl_bytes_read_stdin_part(empty, 8192, 1, 0));
    same(part, "Content-Le");
    Word again = ok(fl_bytes_read_stdin_part(fl_copy(part), 8192, 1, 0));
    assert(again == part);
    fl_drop(again);
    put(out, "ngth: 7\r\n\r\nab");
    part = ok(fl_bytes_read_stdin_part(part, 8192, 1, 0));
    same(part, "Content-Length: 7\r\n");
    fl_drop(part);
    part = ok(fl_bytes_read_stdin_part(fl_literal("", 0), 8192, 1, 0));
    same(part, "\r\n");
    fl_drop(part);
    part = ok(fl_bytes_read_stdin_part(fl_literal("", 0), 7, 0, 0));
    same(part, "ab");
    // Many small polls keep every earlier byte, in order.
    for (int i = 0; i < 5000; i++) {
        put(out, i == 4999 ? "cdefg" : "");
        part = ok(fl_bytes_read_stdin_part(part, 7, 0, 0));
    }
    same(part, "abcdefg");
    fl_drop(part);
    char chunk[1000];
    memset(chunk, 'x', sizeof chunk);
    part = fl_literal("", 0);
    for (int i = 0; i < 300; i++) {
        assert(write(out, chunk, sizeof chunk) == sizeof chunk);
        part = ok(fl_bytes_read_stdin_part(part, 300000, 0, 0));
        assert(fl_length(part) == (i + 1) * (Word)sizeof chunk);
    }
    assert(fl_bytes(part)[299999] == 'x' && fl_bytes(part)[300000] == 0);
    fl_drop(part);
    assert(!(fcntl(STDIN_FILENO, F_GETFL) & O_NONBLOCK));
    close(out);
    error_nil(fl_bytes_read_stdin_part(fl_literal("", 0), 4, 0, 0)); // end of input

    // A failed read reports once. It must not fail later reads of the
    // same stream, which only see stdin's sticky error indicator.
    int directory = open(".", O_RDONLY);
    assert(directory >= 0);
    use_stdin(directory);
    error_nil(fl_bytes_read_stdin(4));
    assert(!ferror(stdin));
    Word line = fl_read_line();
    assert(fl_tag(line) == 1);
    fl_drop(line);
    assert(!ferror(stdin));
    out = pipe_stdin();
    put(out, "next\nmore");
    line = ok(fl_read_line());
    same(line, "next");
    fl_drop(line);
    taken(ok(fl_bytes_read_stdin(4)), "more");
    close(out);

    // EINTR in a blocking read means wait again, not failure.
    taken(interrupted("hello", 5, 0), "hello");
    taken(interrupted("line\nrest", 100, 1), "line\n");
}

int main(void) {
    check_stdin();
    Word text = RAW("A\0\xc2\xa2\xe2\x82\xac\xf4\x8f\xbf\xbf");
    Word bytes = fl_bytes_from_string(fl_copy(text));
    assert(fl_bytes_length(fl_copy(bytes)) == 11);
    assert(fl_str_eq(ok(fl_bytes_to_string(fl_copy(bytes))), text));
    rune(fl_copy(bytes), 0, 'A', 1);
    rune(fl_copy(bytes), 1, 0, 2);
    rune(fl_copy(bytes), 2, 0xa2, 4);
    rune(fl_copy(bytes), 4, 0x20ac, 7);
    rune(fl_copy(bytes), 7, 0x10ffff, 11);
    error_nil(fl_bytes_decode(fl_copy(bytes), 3));
    error_nil(fl_bytes_decode(fl_copy(bytes), -1));
    error_nil(fl_bytes_decode(fl_copy(bytes), 11));
    error_nil(fl_bytes_get(fl_copy(bytes), INT64_MIN));
    error_nil(fl_bytes_get(fl_copy(bytes), 11));
    error_nil(fl_bytes_slice(fl_copy(bytes), -1, 0));
    error_nil(fl_bytes_slice(fl_copy(bytes), 0, -1));
    error_nil(fl_bytes_slice(fl_copy(bytes), 12, 0));
    error_nil(fl_bytes_slice(fl_copy(bytes), 1, INT64_MAX));
    assert(fl_bytes_length(ok(fl_bytes_slice(fl_copy(bytes), 11, 0))) == 0);
    assert(fl_str_eq(ok(fl_bytes_slice(fl_copy(bytes), 1, 3)), RAW("\0\xc2\xa2")));
    assert(fl_str_eq(fl_bytes_slice_utf8_or_empty(RAW("\xff\0\xc2\xa2\xff"), 1, 3), RAW("\0\xc2\xa2")));
    assert(fl_str_eq(fl_bytes_slice_utf8_or_empty(fl_copy(bytes), 7, 4), RAW("\xf4\x8f\xbf\xbf")));
    Word ranges[][2] = {{-1, 1}, {0, -1}, {11, 0}, {INT64_MAX, 1}, {1, INT64_MAX}, {7, 3}, {8, 3}};
    for (size_t i = 0; i < sizeof ranges / sizeof ranges[0]; i++) {
        Word result = fl_bytes_slice_utf8_or_empty(fl_copy(bytes), ranges[i][0], ranges[i][1]);
        assert(fl_str_eq(result, RAW("")));
    }
    Word split = ok(fl_bytes_slice(bytes, 8, 3));
    assert(ok(fl_bytes_get(fl_copy(split), 2)) == 0xbf);
    error_nil(fl_bytes_to_string(split));

    // RFC 3629 §4: overlongs, surrogate, out of range, bad tail and truncation.
    Word bad[] = {RAW("\xc0\x80"), RAW("\xe0\x9f\xbf"), RAW("\xf0\x8f\xbf\xbf"),
                  RAW("\xed\xa0\x80"), RAW("\xf4\x90\x80\x80"), RAW("\xff"),
                  RAW("\xe2\x82!"), RAW("\xf0\x90\x80")};
    for (size_t i = 0; i < sizeof bad / sizeof bad[0]; i++) {
        error_nil(fl_bytes_decode(fl_copy(bad[i]), 0));
        assert(fl_str_eq(fl_bytes_slice_utf8_or_empty(fl_copy(bad[i]), 0, fl_length(bad[i])), RAW("")));
        error_nil(fl_bytes_to_string(bad[i]));
    }
    rune(RAW("\xff\0\xff"), 1, 0, 2);
    error_nil(fl_bytes_to_string(RAW("\0\xff")));

    Word list = fl_make(0, 0, 0, NULL);
    Word empty = ok(fl_bytes_from_list(fl_copy(list)));
    error_nil(fl_bytes_decode(fl_copy(empty), 0));
    assert(fl_bytes_get_or(fl_copy(empty), 0, 42) == 42);
    assert(fl_str_eq(ok(fl_bytes_to_string(empty)), RAW("")));
    for (Word i = 255; i >= 0; i--) list = fl_make(1, 2, 2, (Word[]){i, list});
    Word outside[] = {INT64_MIN, -1, 256, INT64_MAX};
    for (size_t i = 0; i < sizeof outside / sizeof outside[0]; i++) {
        Word tail = fl_make(1, 2, 2, (Word[]){outside[i], fl_copy(list)});
        error_nil(fl_bytes_from_list(fl_make(1, 2, 2, (Word[]){42, tail})));
    }
    bytes = ok(fl_bytes_from_list(list));
    assert(fl_bytes_length(fl_copy(bytes)) == 256);
    for (size_t i = 0; i < sizeof outside / sizeof outside[0]; i++) {
        Word start = outside[i];
        assert(fl_bytes_skip_spaces(fl_copy(bytes), start) == start);
        assert(fl_bytes_skip_ascii_word(fl_copy(bytes), start) == start);
        assert(fl_bytes_skip_ascii_line(fl_copy(bytes), start) == start);
    }
    for (Word i = 0; i < 256; i++) {
        assert(ok(fl_bytes_get(fl_copy(bytes), i)) == i);
        assert(fl_bytes_get_or_borrow(bytes, i, -1) == i);
        assert(fl_bytes_get_or(fl_copy(bytes), i, -1) == i);
        Word end = i;
        if (i >= 'A' && i <= 'Z') end = 'Z' + 1;
        if (i >= 'a' && i <= 'z') end = 'z' + 1;
        if (i >= '0' && i <= '9') end = '9' + 1;
        if (i == '_') end++;
        assert(fl_bytes_skip_ascii_word(fl_copy(bytes), i) == end);
        assert(fl_bytes_skip_spaces(fl_copy(bytes), i) == i + (i == ' '));
        assert(fl_bytes_skip_ascii_line(fl_copy(bytes), i) == (i <= 10 ? 10 : i < 128 ? 128 : i));
    }
    assert(fl_bytes_get_or_borrow(bytes, INT64_MIN, 42) == 42);
    assert(fl_bytes_get_or_borrow(bytes, 256, INT64_MIN) == INT64_MIN);
    assert(fl_bytes_get_or(fl_copy(bytes), -1, INT64_MAX) == INT64_MAX);
    assert(fl_bytes_get_or(fl_copy(bytes), 256, -1) == -1);
    assert(fl_bytes_get_or(fl_copy(bytes), INT64_MAX, INT64_MIN) == INT64_MIN);
    fl_drop(bytes);
}
