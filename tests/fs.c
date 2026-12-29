// cc -DFLINT_NO_MAIN tests/fs.c src/{runtime,fs,path}.c -o test-fs
#define _POSIX_C_SOURCE 200809L
#include "../src/rt.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define LIT(s) fl_literal(s, sizeof(s) - 1)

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
    assert(fl_str_eq(unwrap(result), expected));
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
    unit(fl_fs_write(LIT("dir/z"), LIT("")));
    contents(fl_fs_read(LIT("dir/z")), LIT(""));
    unit(fl_fs_rename(LIT("dir/z"), LIT("dir/é")));
    failure(fl_fs_read(LIT("dir/z")));
    unit(fl_fs_write(LIT("dir/A"), LIT("x")));
    unit(fl_fs_mkdir(LIT("dir/.hidden")));
    Word list = unwrap(fl_fs_list(LIT("dir")));
    const char *names[] = {".hidden", "A", "é"};
    for (size_t i = 0; i < 3; i++) {
        assert(fl_tag(list) == 1);
        assert(fl_str_eq(fl_field(list, 0), fl_literal(names[i], strlen(names[i]))));
        Word tail = fl_field(list, 1);
        fl_drop(list);
        list = tail;
    }
    assert(fl_tag(list) == 0);
    fl_drop(list);

    // POSIX names can contain arbitrary nonzero bytes other than slash.
    FILE *bad = fopen("dir/\xff", "wb");
    assert(bad && fclose(bad) == 0);
    failure(fl_fs_read(LIT("dir/\xff")));
    failure(fl_fs_list(LIT("dir")));
    assert(unlink("dir/\xff") == 0);
    unit(fl_fs_remove(LIT("dir/.hidden")));
    unit(fl_fs_remove(LIT("dir/A")));
    unit(fl_fs_remove(LIT("dir/é")));
    unit(fl_fs_remove(LIT("dir")));
    assert(chdir("/") == 0 && rmdir(root) == 0);
    return 0;
}
