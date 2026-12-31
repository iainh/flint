#define _POSIX_C_SOURCE 200809L
// mkostemp is a GNU and BSD extension (POSIX.1-2024).
#define _GNU_SOURCE
#define _DARWIN_C_SOURCE
#include "rt.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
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

static int write_all(int fd, Word data) {
    size_t len = fl_length(data), offset = 0;
    while (offset < len) {
        ssize_t n = write(fd, fl_bytes(data) + offset, len - offset);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return n ? errno : EIO;
        offset += n;
    }
    return 0;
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
        // A concurrent process.run child must not inherit the temporary file.
        int fd = replace ? mkostemp(tmp, O_CLOEXEC) : open(fl_bytes(path), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
        error = fd < 0 ? errno : write_all(fd, data);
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

// Descriptor operations return Int or Nil, not a managed success payload.
// Give callers stable names for errors that control directory traversal.
static Word at_result(int error, Word value) {
    if (!error) return fl_make(0, 1, 0, &value);
    const char *message;
    switch (error) {
        case ENOENT: message = "FileNotFound"; break;
        case EEXIST: message = "PathAlreadyExists"; break;
        case ENOTDIR: message = "NotDir"; break;
        case ELOOP: message = "SymLinkLoop"; break;
        default: return result(error, 0);
    }
    Word text = fl_literal(message, strlen(message));
    return fl_make(1, 1, 1, &text);
}

// Reject traversal before relying on O_NOFOLLOW or AT_SYMLINK_NOFOLLOW.
static int child_name(Word name) {
    int error = check_path(name);
    if (error) return error;
    const char *s = fl_bytes(name);
    return !*s || strchr(s, '/') || !strcmp(s, ".") || !strcmp(s, "..") ? EINVAL : 0;
}

// Never narrow an arbitrary Flint Int to a different, valid descriptor.
static int descriptor(Word fd) { return fd == AT_FDCWD || (fd >= 0 && fd <= INT_MAX) ? (int)fd : -1; }

Word fl_fs_open_dir_at(Word parent, Word path, Word follow) {
    int error = follow ? check_path(path) : child_name(path);
    int fd = -1;
    if (!error) {
        fd = openat(descriptor(parent), fl_bytes(path), O_DIRECTORY | O_CLOEXEC | (follow ? 0 : O_NOFOLLOW));
        if (fd < 0) error = errno;
    }
    fl_drop(path);
    return at_result(error, fd);
}

Word fl_fs_close(Word fd) { return result(close(descriptor(fd)) ? errno : 0, 0); }

Word fl_fs_absolute_dir(Word fd) {
    char path[PATH_MAX];
    size_t n;
    if (fd == AT_FDCWD) {
        if (!getcwd(path, sizeof path)) return result(errno, 0);
        n = strlen(path);
    } else {
        char link[64];
        snprintf(link, sizeof link, "/proc/self/fd/%d", descriptor(fd));
        ssize_t len = readlink(link, path, sizeof path);
        if (len < 0) return result(errno, 0);
        if ((size_t)len == sizeof path) return result(ENAMETOOLONG, 0);
        n = len;
    }
    if (!fl_valid_utf8((const unsigned char *)path, n)) return result(EILSEQ, 0);
    return result(0, fl_literal(path, n));
}

Word fl_fs_descriptor_path(Word fd) {
    char path[64];
    int n = snprintf(path, sizeof path, "/proc/%d/fd/%d", getpid(), descriptor(fd));
    return fl_literal(path, n);
}

Word fl_fs_mkdir_at(Word parent, Word path) {
    int error = check_path(path);
    if (!error && mkdirat(descriptor(parent), fl_bytes(path), 0777)) error = errno;
    fl_drop(path);
    return at_result(error, 0);
}

Word fl_fs_kind_at(Word parent, Word path) {
    int error = check_path(path), kind = 0;
    struct stat st;
    if (!error) {
        if (!fstatat(descriptor(parent), fl_bytes(path), &st, AT_SYMLINK_NOFOLLOW)) kind = S_ISREG(st.st_mode) ? 1 : 2;
        else if (errno != ENOENT) error = errno;
    }
    fl_drop(path);
    return at_result(error, kind);
}

Word fl_fs_create_at(Word parent, Word name, Word data) {
    int error = child_name(name);
    if (!error) {
        int fd = openat(descriptor(parent), fl_bytes(name), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0666);
        error = fd < 0 ? errno : write_all(fd, data);
        if (fd >= 0 && close(fd) && !error) error = errno;
    }
    fl_drop(name);
    fl_drop(data);
    return at_result(error, 0);
}

Word fl_fs_open_single_at(Word parent, Word name, Word create) {
    int error = child_name(name), fd = -1;
    if (!error) {
        int flags = O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_APPEND;
        fd = openat(descriptor(parent), fl_bytes(name), flags | (create ? O_CREAT : 0), 0666);
        struct stat st;
        if (fd < 0 || fstat(fd, &st)) error = errno;
        else if (!S_ISREG(st.st_mode) || st.st_nlink != 1) error = EINVAL;
        if (fd >= 0 && error) close(fd);
    }
    fl_drop(name);
    return at_result(error, fd);
}

Word fl_fs_read_tail(Word fd, Word count) {
    if (count < 0) return result(EINVAL, 0);
    struct stat st;
    if (fstat(descriptor(fd), &st)) return result(errno, 0);
    if (!S_ISREG(st.st_mode) || st.st_size < 0) return result(EINVAL, 0);
    if (count > st.st_size) count = st.st_size;
    FlBuffer data = {0};
    if (count && !fl_buffer_grow(&data, count)) return result(ENOMEM, 0);
    while (data.len < (size_t)count) {
        ssize_t n = pread(descriptor(fd), data.data + data.len, count - data.len, st.st_size - count + data.len);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) {
            int error = errno;
            free(data.storage);
            return result(error, 0);
        }
        if (!n) break;
        data.len += n;
    }
    return result(0, fl_buffer_finish(&data));
}

Word fl_fs_write_fd(Word fd, Word data) {
    int error = write_all(descriptor(fd), data);
    fl_drop(data);
    return result(error, 0);
}

Word fl_fs_lock_exclusive(Word fd) {
    int rc;
    do rc = flock(descriptor(fd), LOCK_EX); while (rc && errno == EINTR);
    return result(rc ? errno : 0, 0);
}

// Verify the opened inode, then recheck identity just before unlinkat.
// O_NONBLOCK avoids waiting on a FIFO substituted after the initial stat.
static int remove_matching(int parent, const char *name, const char *prefix, size_t len) {
    struct stat st, current;
    if (fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW)) return errno == ENOENT ? 0 : errno;
    if (!S_ISREG(st.st_mode)) return 0;
    int fd = openat(parent, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return errno == ENOENT ? 0 : errno;
    int error = 0;
    if (fstat(fd, &st)) error = errno;
    else if (S_ISREG(st.st_mode) && (len || !st.st_size)) {
        char block[4096];
        size_t i = 0;
        while (i < len) {
            ssize_t n = pread(fd, block, len - i < sizeof block ? len - i : sizeof block, i);
            if (n < 0 && errno == EINTR) continue;
            if (n < 0) error = errno;
            if (n <= 0 || memcmp(block, prefix + i, n)) break;
            i += n;
        }
        if (i == len) {
            if (fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW)) error = errno == ENOENT ? 0 : errno;
            else if (current.st_ino == st.st_ino && current.st_dev == st.st_dev &&
                     unlinkat(parent, name, 0) && errno != ENOENT) error = errno;
        }
    }
    close(fd);
    return error;
}

Word fl_fs_remove_matching(Word parent, Word name, Word prefix) {
    int error = child_name(name);
    if (!error) error = remove_matching(descriptor(parent), fl_bytes(name), fl_bytes(prefix), fl_length(prefix));
    fl_drop(name);
    fl_drop(prefix);
    return result(error, 0);
}

// POSIX rmdir(2) allows EEXIST for a nonempty directory; NFS and FUSE use it.
Word fl_fs_remove_empty_at(Word parent, Word name) {
    int error = child_name(name);
    if (!error && unlinkat(descriptor(parent), fl_bytes(name), AT_REMOVEDIR) &&
        errno != ENOTEMPTY && errno != EEXIST && errno != ENOENT)
        error = errno;
    fl_drop(name);
    return result(error, 0);
}
