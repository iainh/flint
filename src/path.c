#include "rt.h"

// Windows accepts both separators, drive roots (C:\ and C:/) and UNC roots
// (\\server\share\), like Python's ntpath. Linux keeps POSIX rules. Joins
// add a forward slash, which every Win32 path API accepts.
#ifdef _WIN32
static int separator(char c) { return c == '/' || c == '\\'; }

static int drive(const char *s, Word n) {
    return n >= 2 && s[1] == ':' && ((s[0] >= 'A' && s[0] <= 'Z') || (s[0] >= 'a' && s[0] <= 'z'));
}

// The root that dirname never removes: "C:/", "C:", "//server/share/" or "/".
static Word root(const char *s, Word n) {
    if (drive(s, n)) return n > 2 && separator(s[2]) ? 3 : 2;
    if (n >= 2 && separator(s[0]) && separator(s[1]) && (n == 2 || !separator(s[2]))) {
        Word i = 2;
        for (int part = 0; part < 2 && i < n; part++) {
            while (i < n && !separator(s[i])) i++;
            if (i < n) i++;
        }
        return i;
    }
    return n && separator(s[0]);
}

static int absolute(const char *s, Word n) { return (n && separator(s[0])) || drive(s, n); }
#else
static int separator(char c) { return c == '/'; }
static Word root(const char *s, Word n) { return n && s[0] == '/'; }
static int absolute(const char *s, Word n) { return n && s[0] == '/'; }
#endif

// Like Python's os.path.join, an absolute component starts over.
// Use lengths throughout: even U+0000 is ordinary text until an OS call.
Word fl_path_join(Word left, Word right) {
    Word n = fl_length(left);
    if (!n || absolute(fl_bytes(right), fl_length(right))) {
        fl_drop(left);
        return right;
    }
    if (!fl_length(right)) {
        fl_drop(right);
        return left;
    }
#ifdef _WIN32
    // Only a bare drive joins without a separator. A UNC share needs one.
    if (n == 2 && drive(fl_bytes(left), n)) return fl_concat(left, right);
#endif
    if (!separator(fl_bytes(left)[n - 1])) left = fl_concat(left, fl_literal("/", 1));
    return fl_concat(left, right);
}

// POSIX basename(3) and dirname(3) can modify their input. Scan Flint's
// immutable string instead, treating the implementation-defined // as /.
// The root is a fixed point, so dirname(dir) == dir ends upward searches.
static Word component(Word path, int parent) {
    const char *s = fl_bytes(path);
    Word n = fl_length(path), r = root(s, n);
    Word end = n;
    while (end > r && separator(s[end - 1])) end--;
    Word start = end;
    while (start > r && !separator(s[start - 1])) start--;
    if (parent) {
        while (start > r && separator(s[start - 1])) start--;
        end = start;
        start = 0;
    }
    Word result;
    if (end > start) result = fl_literal(s + start, end - start);
#ifdef _WIN32
    else if (r) result = fl_literal(s, r);
#else
    else if (r) result = fl_literal("/", 1);
#endif
    else result = fl_literal(".", 1);
    fl_drop(path);
    return result;
}

Word fl_path_basename(Word path) { return component(path, 0); }
Word fl_path_dirname(Word path) { return component(path, 1); }
