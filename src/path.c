#include "rt.h"

// Like Python's os.path.join on Unix, an absolute component starts over.
// Use lengths throughout: even U+0000 is ordinary text until an OS call.
Word fl_path_join(Word left, Word right) {
    Word n = fl_length(left);
    if (!n || fl_bytes(right)[0] == '/') {
        fl_drop(left);
        return right;
    }
    if (!fl_length(right)) {
        fl_drop(right);
        return left;
    }
    if (fl_bytes(left)[n - 1] != '/') left = fl_concat(left, fl_literal("/", 1));
    return fl_concat(left, right);
}

// POSIX basename(3) and dirname(3) can modify their input. Scan Flint's
// immutable string instead, treating the implementation-defined // as /.
static Word component(Word path, int parent) {
    const char *s = fl_bytes(path);
    Word end = fl_length(path);
    while (end && s[end - 1] == '/') end--;
    Word start = end;
    while (start && s[start - 1] != '/') start--;
    Word result;
    if (parent) {
        while (start && s[start - 1] == '/') start--;
        end = start;
        start = 0;
    }
    if (end) result = fl_literal(s + start, end - start);
    else result = fl_literal(s[0] == '/' ? "/" : ".", 1);
    fl_drop(path);
    return result;
}

Word fl_path_basename(Word path) { return component(path, 0); }
Word fl_path_dirname(Word path) { return component(path, 1); }
