// Compare the same bytes through fs.read and process.run. See bootstrap.md.
#include "rt.h"
#include <assert.h>
#include <string.h>

int main(int argc, char **argv) {
    assert(argc == 2);
    Word path = fl_literal("data", 4);
    Word result;
    if (!strcmp(argv[1], "pipe")) {
        Word args = fl_make(1, 2, 3, (Word[]){path, fl_make(0, 0, 0, NULL)});
        result = fl_process_run(fl_literal("cat", 3), args);
    } else {
        assert(!strcmp(argv[1], "file"));
        result = fl_fs_read_limit(path, INT64_MAX);
    }
    assert(fl_tag(result) == 0);
    Word bytes = fl_field_borrow(result, 0);
    if (!strcmp(argv[1], "pipe")) {
        assert(fl_field_borrow(bytes, 0) == 0);
        assert(fl_length(fl_field_borrow(bytes, 2)) == 0);
        bytes = fl_field_borrow(bytes, 1);
    }
    const unsigned char *data = (const unsigned char *)fl_bytes(bytes);
    Word len = fl_length(bytes);
    assert(len == 32 * 1024 * 1024);
    for (Word i = 0; i < len; i++) assert(data[i] == (unsigned char)i);
    assert(data[len] == 0);
    fl_drop(result);
}
