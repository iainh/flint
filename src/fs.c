#define _POSIX_C_SOURCE 200809L
#include "rt.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int check_path(Word path) {
    const char *s = fl_bytes(path);
    size_t len = fl_length(path);
    if (memchr(s, 0, len)) return EINVAL;
    return fl_valid_utf8((const unsigned char *)s, len) ? 0 : EILSEQ;
}

// Result owns its payload except for Ok(Nil). A localized system message
// need not use UTF-8, even when all the caller's paths do.
static Word result(int error, Word value) {
    if (error) {
        const char *message = strerror(error);
        if (!fl_valid_utf8((const unsigned char *)message, strlen(message)))
            message = "filesystem error";
        value = fl_literal(message, strlen(message));
    }
    return fl_make(error != 0, 1, value != 0, &value);
}

Word fl_fs_executable(void) {
    // proc_pid_exe(5) resolves symlinks and does not depend on argv[0]
    // or PATH. readlink(2) writes no terminator and silently truncates.
    char path[PATH_MAX];
    ssize_t n = readlink("/proc/self/exe", path, sizeof path);
    if (n < 0) return result(errno, 0);
    if ((size_t)n == sizeof path) return result(ENAMETOOLONG, 0);
    if (!fl_valid_utf8((const unsigned char *)path, n)) return result(EILSEQ, 0);
    return result(0, fl_literal(path, n));
}

Word fl_fs_temp_dir(Word prefix) {
    // mkdtemp(3) creates the directory exclusively with mode 0700. The
    // caller can rename its output on the same filesystem after linking.
    int error = check_path(prefix);
    char path[PATH_MAX];
    if (!error && fl_length(prefix) > (Word)(sizeof path - sizeof "XXXXXX")) error = ENAMETOOLONG;
    if (!error) {
        memcpy(path, fl_bytes(prefix), fl_length(prefix));
        memcpy(path + fl_length(prefix), "XXXXXX", sizeof "XXXXXX");
        if (!mkdtemp(path)) error = errno;
    }
    fl_drop(prefix);
    return result(error, error ? 0 : fl_literal(path, strlen(path)));
}

Word fl_fs_read_limit(Word path, Word limit) {
    int error = limit > 0 ? check_path(path) : EINVAL;
    FlBuffer buffer = {0};
    if (!error) {
        int fd = open(fl_bytes(path), O_RDONLY | O_CLOEXEC);
        if (fd < 0) error = errno;
        // POSIX read(3p): a short read is not EOF. Do not assume the file
        // is seekable or that its reported size matches the available data.
        // Zig 0.17.1 Io.Dir.readFileAlloc rejects the byte that reaches
        // the limit. Cap the buffer so read never consumes anything past it.
        while (!error && buffer.len < (size_t)limit) {
            if (buffer.len == buffer.cap) {
                if (buffer.cap > INT64_MAX / 2) {
                    error = EFBIG;
                    break;
                }
                size_t capacity = buffer.cap ? 2 * buffer.cap : 8192;
                if (capacity > (size_t)limit) capacity = (size_t)limit;
                if (!fl_buffer_grow(&buffer, capacity)) {
                    error = ENOMEM;
                    break;
                }
            }
            ssize_t n = read(fd, buffer.data + buffer.len, buffer.cap - buffer.len);
            if (n < 0) {
                if (errno == EINTR) continue;
                error = errno;
                break;
            }
            if (!n) break;
            buffer.len += n;
        }
        if (fd >= 0 && close(fd) && !error) error = errno;
    }
    fl_drop(path);
    if (limit > 0 && buffer.len == (size_t)limit) {
        free(buffer.storage);
        Word message = fl_literal("StreamTooLong", sizeof("StreamTooLong") - 1);
        return fl_make(1, 1, 1, &message);
    }
    if (error) free(buffer.storage);
    return result(error, error ? 0 : fl_buffer_finish(&buffer));
}

Word fl_fs_read(Word path) {
    return fl_fs_read_limit(path, INT64_MAX);
}

static Word write_file(Word path, Word data, int replace) {
    int error = check_path(path);
    char tmp[PATH_MAX];
    struct stat st;
    if (!error && replace) {
        if (lstat(fl_bytes(path), &st)) error = errno;
        else if (!S_ISREG(st.st_mode)) error = EINVAL;
        else if (snprintf(tmp, sizeof tmp, "%s.XXXXXX", fl_bytes(path)) >= (int)sizeof tmp)
            error = ENAMETOOLONG;
    }
    if (!error) {
        int fd = replace ? mkstemp(tmp) : open(fl_bytes(path), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
        if (fd < 0) error = errno;
        size_t len = fl_length(data), offset = 0;
        while (!error && offset < len) {
            ssize_t n = write(fd, fl_bytes(data) + offset, len - offset);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) error = n ? errno : EIO;
            else offset += n;
        }
        if (!error && replace && fchmod(fd, st.st_mode & 0777)) error = errno;
        // Linux close(2): report delayed write errors, but never retry a
        // close. Another thread may already have reused the descriptor.
        if (fd >= 0 && close(fd) && !error) error = errno;
        if (replace && fd >= 0) {
            if (!error && rename(tmp, fl_bytes(path))) error = errno;
            if (error) unlink(tmp);
        }
    }
    fl_drop(path);
    fl_drop(data);
    return result(error, 0);
}

Word fl_fs_write(Word path, Word data) { return write_file(path, data, 0); }
Word fl_fs_replace(Word path, Word data) { return write_file(path, data, 1); }

static int compare_names(const void *a, const void *b) {
    return strcmp(fl_bytes(*(const Word *)a), fl_bytes(*(const Word *)b));
}

static Word list_entries(Word path, int classify, Word suffix) {
    size_t suffix_len = suffix ? fl_length(suffix) : 0;
    int error = check_path(path);
    DIR *dir = NULL;
    if (!error) {
        dir = opendir(fl_bytes(path));
        if (!dir) error = errno;
    }
    fl_drop(path);
    Word *names = NULL;
    size_t len = 0, capacity = 0;
    while (!error) {
        // POSIX readdir(3p): NULL also means end of directory. Copy each
        // name before the next call can overwrite the borrowed entry.
        errno = 0;
        struct dirent *entry = readdir(dir);
        if (!entry) {
            error = errno;
            break;
        }
        const char *s = entry->d_name;
        if (!strcmp(s, ".") || !strcmp(s, "..")) continue;
        int directory = 0;
        if (classify) {
            // POSIX fstatat works even when readdir reports DT_UNKNOWN.
            // Ignore links (including loops) and never open a FIFO as source.
            struct stat st;
            if (fstatat(dirfd(dir), s, &st, AT_SYMLINK_NOFOLLOW)) {
                error = errno;
                break;
            }
            directory = S_ISDIR(st.st_mode);
            if (!directory && !S_ISREG(st.st_mode)) continue;
        }
        size_t n = strlen(s);
        // Match src/project.zig Snapshot.read: filter regular files by raw
        // bytes before converting any selected name to a Flint String.
        if (!directory && suffix_len &&
            (n < suffix_len || memcmp(s + n - suffix_len, fl_bytes(suffix), suffix_len))) continue;
        if (!fl_valid_utf8((const unsigned char *)s, n)) {
            error = EILSEQ;
            break;
        }
        if (len == capacity) {
            if (capacity > SIZE_MAX / sizeof *names / 2) {
                error = EOVERFLOW;
                break;
            }
            capacity = capacity ? capacity * 2 : 16;
            Word *next = realloc(names, capacity * sizeof *names);
            if (!next) {
                error = ENOMEM;
                break;
            }
            names = next;
        }
        Word name = fl_literal(s, n);
        names[len++] = directory ? fl_concat(name, fl_literal("/", 1)) : name;
    }
    if (suffix) fl_drop(suffix);
    if (dir && closedir(dir) && !error) error = errno;
    Word list = 0;
    if (error) {
        while (len) fl_drop(names[--len]);
    } else {
        if (len > 1) qsort(names, len, sizeof *names, compare_names);
        list = fl_make(0, 0, 0, NULL);
        while (len) list = fl_make(1, 2, 3, (Word[]){names[--len], list});
    }
    free(names);
    return result(error, list);
}

Word fl_fs_list(Word path) { return list_entries(path, 0, 0); }
Word fl_fs_entries(Word path) { return list_entries(path, 1, 0); }
Word fl_fs_entries_with_suffix(Word path, Word suffix) { return list_entries(path, 1, suffix); }

Word fl_fs_mkdir(Word path) {
    int error = check_path(path);
    if (!error && mkdir(fl_bytes(path), 0777)) error = errno;
    fl_drop(path);
    return result(error, 0);
}

Word fl_fs_remove(Word path) {
    int error = check_path(path);
    if (!error && remove(fl_bytes(path))) error = errno;
    fl_drop(path);
    return result(error, 0);
}

Word fl_fs_rename(Word source, Word destination) {
    int error = check_path(source);
    if (!error) error = check_path(destination);
    if (!error && rename(fl_bytes(source), fl_bytes(destination))) error = errno;
    fl_drop(source);
    fl_drop(destination);
    return result(error, 0);
}
