// cc -DFLINT_NO_MAIN tests/fs.c src/{runtime,fs,path}.c -o test-fs
#define _GNU_SOURCE
#include "../src/rt.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define LIT(s) fl_literal(s, sizeof(s) - 1)
#define REAL(fn) ((__typeof__(&fn))dlsym(RTLD_NEXT, #fn))

// fs.replace sets the mode while its temporary file is still open. A
// process.run child forked on another thread then must not inherit it.
static int replaced;
int fchmod(int fd, mode_t mode) {
    int flags = fcntl(fd, F_GETFD);
    assert(flags >= 0 && (flags & FD_CLOEXEC));
    replaced++;
    return REAL(fchmod)(fd, mode);
}

// POSIX rmdir(2) lets NFS and FUSE report a nonempty directory as EEXIST.
static int nonempty_error;
int unlinkat(int dir, const char *path, int flags) {
    if (nonempty_error && (flags & AT_REMOVEDIR)) {
        errno = nonempty_error;
        return -1;
    }
    return REAL(unlinkat)(dir, path, flags);
}

static Word unwrap(Word result) {
    assert(fl_tag(result) == 0);
    Word value = fl_field(result, 0);
    fl_drop(result);
    return value;
}

static void unit(Word result) {
    assert(unwrap(result) == 0);
}

static void failure(Word result) {
    assert(fl_tag(result) == 1);
    Word message = fl_field(result, 0);
    assert(fl_length(message) > 0);
    assert(fl_valid_utf8((const unsigned char *)fl_bytes(message), fl_length(message)));
    fl_drop(message);
    fl_drop(result);
}

static void contents(Word result, Word expected) {
    Word data = unwrap(result);
    assert(fl_bytes(data)[fl_length(data)] == 0);
    assert(fl_str_eq(data, expected));
}

static void listing(Word result, const char *names[], size_t count) {
    Word list = unwrap(result);
    for (size_t i = 0; i < count; i++) {
        assert(fl_tag(list) == 1);
        assert(fl_str_eq(fl_field(list, 0), fl_literal(names[i], strlen(names[i]))));
        Word tail = fl_field(list, 1);
        fl_drop(list);
        list = tail;
    }
    assert(fl_tag(list) == 0);
    fl_drop(list);
}

int main(void) {
    assert(fl_str_eq(fl_path_join(LIT(""), LIT("a")), LIT("a")));
    assert(fl_str_eq(fl_path_join(LIT("a"), LIT("")), LIT("a")));
    assert(fl_str_eq(fl_path_join(LIT("a/"), LIT("../b")), LIT("a/../b")));
    assert(fl_str_eq(fl_path_join(LIT("a"), LIT("/b")), LIT("/b")));
    assert(fl_str_eq(fl_path_join(LIT("a\0b"), LIT("c")), LIT("a\0b/c")));
    assert(fl_str_eq(fl_path_basename(LIT("")), LIT(".")));
    assert(fl_str_eq(fl_path_basename(LIT("///")), LIT("/")));
    assert(fl_str_eq(fl_path_basename(LIT("a//b\0c/")), LIT("b\0c")));
    assert(fl_str_eq(fl_path_dirname(LIT("")), LIT(".")));
    assert(fl_str_eq(fl_path_dirname(LIT("///")), LIT("/")));
    assert(fl_str_eq(fl_path_dirname(LIT("/a/")), LIT("/")));
    assert(fl_str_eq(fl_path_dirname(LIT("a")), LIT(".")));
    assert(fl_str_eq(fl_path_dirname(LIT("a/b///c//")), LIT("a/b")));

    char root[] = "/tmp/flint-fs-XXXXXX";
    assert(mkdtemp(root) && chdir(root) == 0);
    unit(fl_fs_mkdir(LIT("dir")));
    failure(fl_fs_mkdir(LIT("dir")));
    Word empty = unwrap(fl_fs_list(LIT("dir")));
    assert(fl_tag(empty) == 0);
    fl_drop(empty);
    failure(fl_fs_read(LIT("dir")));
    failure(fl_fs_write(LIT("dir"), LIT("x")));
    char data[32769];
    for (size_t i = 0; i < sizeof data; i++) data[i] = (char)i;
    unit(fl_fs_write(LIT("dir/z"), fl_literal(data, sizeof data)));
    failure(fl_fs_remove(LIT("dir")));
    failure(fl_fs_list(LIT("dir/z")));
    failure(fl_fs_write(LIT("dir/z\0x"), LIT("bad")));
    failure(fl_fs_remove(LIT("dir/z\0x")));
    failure(fl_fs_rename(LIT("dir/z"), LIT("dir/y\0x")));
    failure(fl_fs_rename(LIT("dir/z\0x"), LIT("dir/y")));
    failure(fl_fs_read(LIT("dir/z\0x")));
    failure(fl_fs_list(LIT("dir\0x")));
    failure(fl_fs_mkdir(LIT("other\0x")));
    contents(fl_fs_read(LIT("dir/z")), fl_literal(data, sizeof data));
    contents(fl_fs_read_limit(LIT("dir/z"), sizeof data + 1), fl_literal(data, sizeof data));
    Word full = fl_fs_read_limit(LIT("dir/z"), sizeof data);
    assert(fl_tag(full) == 1);
    assert(fl_str_eq(fl_field(full, 0), LIT("StreamTooLong")));
    fl_drop(full);
    failure(fl_fs_read_limit(LIT("dir/z"), 8192));
    unit(fl_fs_write(LIT("dir/z"), LIT("")));
    contents(fl_fs_read(LIT("dir/z")), LIT(""));
    contents(fl_fs_read_limit(LIT("dir/z"), 1), LIT(""));
    failure(fl_fs_read_limit(LIT("dir/z"), 0));
    failure(fl_fs_read_limit(LIT("dir/z"), -1));
    assert(chmod("dir/z", 0640) == 0);
    unit(fl_fs_replace(LIT("dir/z"), LIT("new")));
    assert(replaced == 1);
    contents(fl_fs_read(LIT("dir/z")), LIT("new"));
    struct stat st;
    assert(stat("dir/z", &st) == 0 && (st.st_mode & 0777) == 0640);
    int errors[] = {ENOTEMPTY, EEXIST, ENOENT};
    for (size_t i = 0; i < sizeof errors / sizeof errors[0]; i++) {
        nonempty_error = errors[i];
        unit(fl_fs_remove_empty_at(AT_FDCWD, LIT("dir")));
    }
    nonempty_error = EACCES;
    failure(fl_fs_remove_empty_at(AT_FDCWD, LIT("dir")));
    nonempty_error = 0;
    unit(fl_fs_remove_empty_at(AT_FDCWD, LIT("dir")));
    assert(stat("dir", &st) == 0);
    unit(fl_fs_rename(LIT("dir/z"), LIT("dir/é")));
    failure(fl_fs_read(LIT("dir/z")));
    unit(fl_fs_write(LIT("dir/A"), LIT("x")));
    unit(fl_fs_mkdir(LIT("dir/.hidden")));
    listing(fl_fs_list(LIT("dir")), (const char *[]){".hidden", "A", "é"}, 3);

    // POSIX names can contain arbitrary nonzero bytes other than slash.
    FILE *bad = fopen("dir/\xff.txt", "wb");
    assert(bad && fclose(bad) == 0);
    failure(fl_fs_read(LIT("dir/\xff.txt")));
    failure(fl_fs_list(LIT("dir")));
    failure(fl_fs_entries(LIT("dir")));
    unit(fl_fs_write(LIT("dir/.hidden.fl"), LIT("")));
    assert(symlink(".hidden.fl", "dir/link.fl") == 0);
    assert(mkfifo("dir/pipe.fl", 0600) == 0);
    listing(fl_fs_entries_with_suffix(LIT("dir"), LIT(".fl")),
            (const char *[]){".hidden.fl", ".hidden/"}, 2);
    failure(fl_fs_entries_with_suffix(LIT("dir"), LIT(".txt")));
    assert(unlink("dir/\xff.txt") == 0);
    unit(fl_fs_remove(LIT("dir/link.fl")));
    unit(fl_fs_remove(LIT("dir/pipe.fl")));
    unit(fl_fs_remove(LIT("dir/.hidden.fl")));
    unit(fl_fs_remove(LIT("dir/.hidden")));
    unit(fl_fs_remove(LIT("dir/A")));
    unit(fl_fs_remove(LIT("dir/é")));
    unit(fl_fs_remove(LIT("dir")));
    assert(chdir("/") == 0 && rmdir(root) == 0);
    return 0;
}
