// Windows-only checks for the Win32 runtime layer: UTF-8 startup, binary
// stdio, non-blocking stdin, fs_win.c, process_win.c and path.c.
// clang --target=x86_64-pc-windows-msvc -Isrc tests/windows.c src/runtime.c src/bytes.c \
//   src/string.c src/bit_array.c src/fs_win.c src/path.c src/process_win.c -lbcrypt -lshell32 -o test-windows.exe
// The test defines fl_entry, so the runtime's own main starts it exactly as
// it starts a Flint program. It reruns itself to act as a child process.
#include "rt.h"
#ifdef NDEBUG
#undef NDEBUG
#endif
#include <assert.h>
#include <fcntl.h>
#include <io.h>
#include <stdio.h>
#include <string.h>
#include <windows.h>

#define LIT(s) fl_literal(s, sizeof(s) - 1)

static Word list(const char *const *items, int n) {
    Word out = fl_make(0, 0, 0, NULL);
    while (n) {
        const char *s = items[--n];
        out = fl_make(1, 2, 3, (Word[]){fl_literal(s, (Word)strlen(s)), out});
    }
    return out;
}

// Consume a Result and return its payload, asserting the expected tag.
static Word take(Word result, int ok) {
    if (fl_tag(result) != !ok) {
        Word payload = fl_field(result, 0);
        fprintf(stderr, "unexpected %s: %s\n", ok ? "Error" : "Ok", fl_tag(result) ? fl_bytes(payload) : "(value)");
        abort();
    }
    Word payload = fl_field(result, 0);
    fl_drop(result);
    return payload;
}

static void expect_error(Word result, const char *message) {
    Word e = take(result, 0);
    if (strcmp(fl_bytes(e), message)) {
        fprintf(stderr, "expected %s, got %s\n", message, fl_bytes(e));
        abort();
    }
    fl_drop(e);
}

static int equal(Word text, const char *expected, size_t n) {
    int same = (size_t)fl_length(text) == n && !memcmp(fl_bytes(text), expected, n);
    fl_drop(text);
    return same;
}

// Child modes. Each prints to stdout in binary mode and exits.
static void child(Word args) {
    Word mode = fl_field(args, 0);
    if (!strcmp(fl_bytes(mode), "echo")) {
        // One argument per line, after the mode, followed by "|".
        for (Word items = fl_field(args, 1); fl_tag(items);) {
            Word item = fl_field(items, 0), tail = fl_field(items, 1);
            fwrite(fl_bytes(item), 1, (size_t)fl_length(item), stdout);
            fputs("|\n", stdout);
            fl_drop(item);
            fl_drop(items);
            items = tail;
        }
        fl_process_set_exit_status(7);
    } else if (!strcmp(fl_bytes(mode), "flood")) {
        // Fill both pipes well past their buffers to catch a capture deadlock.
        static char block[65536];
        memset(block, 'e', sizeof block);
        for (int i = 0; i < 16; i++) {
            fwrite(block, 1, sizeof block, stderr);
            fwrite(block, 1, sizeof block, stdout);
        }
        fputs("\r\n\x1a", stdout);
    } else if (!strcmp(fl_bytes(mode), "exec")) {
        Word self = take(fl_fs_executable(), 1);
        const char *const echo[] = {"echo", "replaced"};
        // Returns only on failure.
        take(fl_process_exec(self, list(echo, 2)), 0);
        abort();
    } else if (!strcmp(fl_bytes(mode), "sleep")) {
        fl_process_sleep_ms(3000);
    }
    fl_drop(mode);
}

static Word run_self(const char *const *args, int n, Word *out, Word *err) {
    Word self = take(fl_fs_executable(), 1);
    Word output = take(fl_process_run(self, list(args, n)), 1);
    Word code = fl_field(output, 0);
    *out = fl_field(output, 1);
    *err = fl_field(output, 2);
    fl_drop(output);
    return code;
}

static void check_process(void) {
    // CommandLineToArgvW must reproduce every argument byte for byte.
    const char *const args[] = {"echo", "", "two words", "quote\"inside", "trailing\\", "\\\\server\\share\\",
                                "back\\\\\"slash", "caf\xc3\xa9 \xe2\x82\xac \xf0\x9f\x98\x80", "\t"};
    Word out, err;
    assert(run_self(args, 9, &out, &err) == 7);
    const char expected[] = "|\ntwo words|\nquote\"inside|\ntrailing\\|\n\\\\server\\share\\|\n"
                            "back\\\\\"slash|\ncaf\xc3\xa9 \xe2\x82\xac \xf0\x9f\x98\x80|\n\t|\n";
    assert(equal(out, expected, sizeof expected - 1));
    assert(equal(err, "", 0));

    const char *const flood[] = {"flood"};
    assert(run_self(flood, 1, &out, &err) == 0);
    // Binary stdout: no \n to \r\n translation and no stop at 0x1A.
    assert(fl_length(out) == 16 * 65536 + 3 && !memcmp(fl_bytes(out) + 16 * 65536, "\r\n\x1a", 3));
    assert(fl_length(err) == 16 * 65536);
    fl_drop(out);
    fl_drop(err);

    // process.exec hands over the standard handles and the exit status.
    const char *const exec[] = {"exec"};
    assert(run_self(exec, 1, &out, &err) == 7);
    assert(equal(out, "replaced|\n", 10));
    fl_drop(err);

    expect_error(fl_process_run(LIT("flint-surely-missing-program"), list(NULL, 0)), "FileNotFound");
    expect_error(fl_process_run(LIT("C:/flint/surely/missing.exe"), list(NULL, 0)), "FileNotFound");
    // A bare name searches PATH and adds .exe.
    Word where = take(fl_process_run(LIT("cmd"), list((const char *const[]){"/c", "exit 3"}, 2)), 1);
    assert(fl_field(where, 0) == 3);
    fl_drop(where);

    assert(SetEnvironmentVariableW(L"FLINT_TEST_VALUE", L"\u00e9t\u00e9"));
    assert(equal(take(fl_process_env(LIT("FLINT_TEST_VALUE")), 1), "\xc3\xa9t\xc3\xa9", 5));
    assert(SetEnvironmentVariableW(L"FLINT_TEST_VALUE", L""));
    assert(equal(take(fl_process_env(LIT("FLINT_TEST_VALUE")), 1), "", 0));
    assert(SetEnvironmentVariableW(L"FLINT_TEST_VALUE", NULL));
    assert(fl_tag(fl_process_env(LIT("FLINT_TEST_VALUE"))) == 1);
    assert(equal(fl_process_host_target(), "x86_64-windows-msvc", 19));
    Word start = fl_process_monotonic_ns();
    fl_process_sleep_ms(20);
    assert(fl_process_monotonic_ns() - start >= 15 * 1000000);
}

static Word ok_text(Word result) {
    Word data = take(result, 1);
    return data;
}

static void check_fs(void) {
    wchar_t temp[MAX_PATH + 1];
    char utf8[4 * MAX_PATH];
    assert(GetTempPathW(MAX_PATH + 1, temp));
    int n = WideCharToMultiByte(CP_UTF8, 0, temp, -1, utf8, sizeof utf8, NULL, NULL);
    assert(n > 0);
    Word root = take(fl_fs_temp_dir(fl_concat(fl_literal(utf8, n - 1), LIT("flint-windows-"))), 1);
    wchar_t wide[4 * MAX_PATH];
    assert(MultiByteToWideChar(CP_UTF8, 0, fl_bytes(root), -1, wide, 4 * MAX_PATH) > 0);
    assert(SetCurrentDirectoryW(wide));
    Word cwd = take(fl_fs_absolute_dir(-100), 1);
    // Forward slashes, a drive root and no \\?\ prefix.
    assert(!strchr(fl_bytes(cwd), '\\') && fl_bytes(cwd)[1] == ':' && fl_bytes(cwd)[2] == '/');
    fl_drop(cwd);

    expect_error(fl_fs_read(LIT("missing.txt")), "FileNotFound");
    expect_error(fl_fs_read(LIT("missing/dir/file.txt")), "FileNotFound");
    take(fl_fs_write(LIT("a.fl"), LIT("one\r\ntwo\x1a")), 1);
    assert(equal(ok_text(fl_fs_read(LIT("a.fl"))), "one\r\ntwo\x1a", 9));
    expect_error(fl_fs_read_limit(LIT("a.fl"), 9), "StreamTooLong");
    take(fl_fs_replace(LIT("a.fl"), LIT("replaced")), 1);
    assert(equal(ok_text(fl_fs_read(LIT("a.fl"))), "replaced", 8));
    take(fl_fs_mkdir(LIT("dir")), 1);
    take(fl_fs_mkdir(LIT("caf\xc3\xa9")), 1);
    take(fl_fs_write(LIT("dir\\b.fl"), LIT("")), 1);
    take(fl_fs_write(LIT("dir/c.txt"), LIT("")), 1);

    // Directories carry a trailing slash; names sort by UTF-8 bytes.
    Word entries = take(fl_fs_entries(LIT(".")), 1);
    const char *const names[] = {"a.fl", "caf\xc3\xa9/", "dir/"};
    Word expected = list(names, 3);
    for (int i = 0; i < 3; i++) {
        assert(fl_tag(entries) && fl_tag(expected));
        assert(fl_str_eq(fl_field(entries, 0), fl_field(expected, 0)));
        Word next = fl_field(entries, 1), want = fl_field(expected, 1);
        fl_drop(entries);
        fl_drop(expected);
        entries = next;
        expected = want;
    }
    assert(!fl_tag(entries));
    Word filtered = take(fl_fs_entries_with_suffix(LIT("dir"), LIT(".fl")), 1);
    assert(fl_tag(filtered) && equal(fl_field(filtered, 0), "b.fl", 4));
    Word rest = fl_field(filtered, 1);
    assert(!fl_tag(rest));
    fl_drop(rest);
    fl_drop(filtered);

    // Descriptor operations relative to an open directory handle.
    Word dir = take(fl_fs_open_dir_at(-100, LIT("dir"), 0), 1);
    expect_error(fl_fs_open_dir_at(-100, LIT("a.fl"), 1), "NotDir");
    expect_error(fl_fs_open_dir_at(-100, LIT("nowhere"), 1), "FileNotFound");
    // A child name never traverses, with either separator.
    Word traversal = fl_fs_open_dir_at(dir, LIT("..\\x"), 0);
    assert(fl_tag(traversal) == 1);
    fl_drop(traversal);
    assert(take(fl_fs_kind_at(dir, LIT("b.fl")), 1) == 1);
    assert(take(fl_fs_kind_at(-100, LIT("dir")), 1) == 2);
    assert(take(fl_fs_kind_at(dir, LIT("none")), 1) == 0);
    take(fl_fs_create_at(dir, LIT("new.fl"), LIT("x")), 1);
    expect_error(fl_fs_create_at(dir, LIT("new.fl"), LIT("y")), "PathAlreadyExists");
    take(fl_fs_mkdir_at(dir, LIT("sub")), 1);
    expect_error(fl_fs_mkdir_at(dir, LIT("sub")), "PathAlreadyExists");
    Word resolved = take(fl_fs_absolute_dir(dir), 1);
    assert(strstr(fl_bytes(resolved), "/dir") && !strchr(fl_bytes(resolved), '\\'));
    fl_drop(resolved);

    // An appending handle, a whole-file lock and a tail read.
    Word log = take(fl_fs_open_single_at(dir, LIT(".gitignore"), 1), 1);
    take(fl_fs_lock_exclusive(log), 1);
    take(fl_fs_write_fd(log, LIT("a\n")), 1);
    take(fl_fs_write_fd(log, LIT("/build/\n")), 1);
    assert(equal(take(fl_fs_read_tail(log, 8), 1), "/build/\n", 8));
    assert(equal(take(fl_fs_read_tail(log, 100), 1), "a\n/build/\n", 10));
    take(fl_fs_close(log), 1);

    // Only a matching prefix deletes the file.
    take(fl_fs_remove_matching(dir, LIT("new.fl"), LIT("y")), 1);
    assert(take(fl_fs_kind_at(dir, LIT("new.fl")), 1) == 1);
    take(fl_fs_remove_matching(dir, LIT("new.fl"), LIT("x")), 1);
    assert(take(fl_fs_kind_at(dir, LIT("new.fl")), 1) == 0);
    take(fl_fs_remove_matching(dir, LIT("absent"), LIT("x")), 1);
    take(fl_fs_remove_empty_at(dir, LIT("sub")), 1);
    take(fl_fs_close(dir), 1);

    // A read-only file is still removable, as on Linux.
    assert(SetFileAttributesA("a.fl", FILE_ATTRIBUTE_READONLY));
    take(fl_fs_remove(LIT("a.fl")), 1);

    // Paths past MAX_PATH work without a fixed buffer.
    Word deep = LIT("long");
    take(fl_fs_mkdir(fl_copy(deep)), 1);
    for (int i = 0; i < 12; i++) {
        deep = fl_path_join(deep, LIT("abcdefghijklmnopqrstuvwxyz"));
        take(fl_fs_mkdir(fl_copy(deep)), 1);
    }
    Word file = fl_path_join(fl_copy(deep), LIT("deep.fl"));
    take(fl_fs_write(fl_copy(file), LIT("deep")), 1);
    assert(equal(ok_text(fl_fs_read(fl_copy(file))), "deep", 4));
    take(fl_fs_remove(file), 1);
    for (int i = 0; i <= 12; i++) {
        take(fl_fs_remove(fl_copy(deep)), 1);
        deep = fl_path_dirname(deep);
    }
    fl_drop(deep);

    // Replace a running executable: NTFS refuses to overwrite its image.
    Word self = take(fl_fs_executable(), 1);
    assert(CopyFileA(fl_bytes(self), "busy.exe", FALSE));
    take(fl_fs_write(LIT("next.exe"), LIT("MZ next")), 1);
    STARTUPINFOA startup = {0};
    startup.cb = sizeof startup;
    PROCESS_INFORMATION busy;
    char line[] = "busy.exe sleep";
    assert(CreateProcessA("busy.exe", line, NULL, NULL, FALSE, 0, NULL, NULL, &startup, &busy));
    Sleep(200);
    take(fl_fs_rename(LIT("next.exe"), LIT("busy.exe")), 1);
    assert(equal(ok_text(fl_fs_read(LIT("busy.exe"))), "MZ next", 7));
    Word left = take(fl_fs_list(LIT(".")), 1);
    int aside = 0;
    for (Word items = left; fl_tag(items); items = fl_field_borrow(items, 1))
        aside += !strncmp(fl_bytes(fl_field_borrow(items, 0)), ".flint-old-", 11);
    fl_drop(left);
    assert(aside == 1);
    WaitForSingleObject(busy.hProcess, INFINITE);
    CloseHandle(busy.hProcess);
    CloseHandle(busy.hThread);
    fl_drop(self);

    // The old image is deletable once its process exits.
    const char *const files[] = {"dir/.gitignore", "dir/b.fl", "dir/c.txt", "dir", "caf\xc3\xa9", "busy.exe"};
    for (int i = 0; i < 6; i++) take(fl_fs_remove(fl_literal(files[i], (Word)strlen(files[i]))), 1);
    Word all = take(fl_fs_list(LIT(".")), 1);
    for (Word items = all; fl_tag(items); items = fl_field_borrow(items, 1))
        take(fl_fs_remove(fl_copy(fl_field_borrow(items, 0))), 1);
    fl_drop(all);
    assert(SetCurrentDirectoryW(temp));
    take(fl_fs_remove(root), 1);
}

static void check_path(void) {
    struct { const char *path, *dir, *base; } cases[] = {
        {"C:/proj/src/main.fl", "C:/proj/src", "main.fl"},
        {"C:\\proj\\src\\", "C:\\proj", "src"},
        {"C:/", "C:/", "C:/"},
        {"C:\\", "C:\\", "C:\\"},
        {"C:", "C:", "C:"},
        {"C:name", "C:", "name"},
        {"//server/share/dir/x", "//server/share/dir", "x"},
        {"\\\\server\\share\\x", "\\\\server\\share\\", "x"},
        {"//server/share/", "//server/share/", "//server/share/"},
        {"/", "/", "/"},
        {"a\\b", "a", "b"},
        {"a", ".", "a"},
    };
    for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
        Word dir = fl_path_dirname(fl_literal(cases[i].path, (Word)strlen(cases[i].path)));
        Word base = fl_path_basename(fl_literal(cases[i].path, (Word)strlen(cases[i].path)));
        if (strcmp(fl_bytes(dir), cases[i].dir) || strcmp(fl_bytes(base), cases[i].base)) {
            fprintf(stderr, "%s: dirname %s basename %s\n", cases[i].path, fl_bytes(dir), fl_bytes(base));
            abort();
        }
        // Every upward search ends: the root is a fixed point.
        Word again = fl_path_dirname(fl_copy(dir));
        Word top = fl_copy(dir);
        for (int step = 0; step < 8 && !fl_str_eq_borrow(again, top); step++) {
            fl_drop(top);
            top = again;
            again = fl_path_dirname(fl_copy(top));
        }
        assert(fl_str_eq_borrow(again, top));
        fl_drop(again);
        fl_drop(top);
        fl_drop(dir);
        fl_drop(base);
    }
    assert(equal(fl_path_join(LIT("C:/a"), LIT("b")), "C:/a/b", 6));
    assert(equal(fl_path_join(LIT("C:\\a\\"), LIT("b")), "C:\\a\\b", 6));
    assert(equal(fl_path_join(LIT("C:/a"), LIT("D:/b")), "D:/b", 4));
    assert(equal(fl_path_join(LIT("C:/a"), LIT("\\b")), "\\b", 2));
    assert(equal(fl_path_join(LIT("C:"), LIT("b")), "C:b", 3));
    assert(equal(fl_path_join(LIT("//server/share"), LIT("b")), "//server/share/b", 16));
    assert(equal(fl_path_join(LIT("\\\\server\\share"), LIT("b")), "\\\\server\\share/b", 16));
}

// LSP edit coalescing: a non-blocking read returns what is ready, never waits.
static void check_stdin(void) {
    HANDLE reader, writer;
    assert(CreatePipe(&reader, &writer, NULL, 0));
    int fd = _open_osfhandle((intptr_t)reader, _O_RDONLY | _O_BINARY);
    assert(fd >= 0 && _dup2(fd, 0) == 0);
    _close(fd);
    clearerr(stdin);
    Word empty = take(fl_bytes_read_stdin_part(LIT("p"), 64, 0, 0), 1);
    assert(equal(empty, "p", 1));
    DWORD wrote;
    assert(WriteFile(writer, "abc\ndef", 7, &wrote, NULL) && wrote == 7);
    // A line read stops at the newline; stdio buffers the rest.
    assert(equal(take(fl_bytes_read_stdin_part(LIT(""), 64, 1, 0), 1), "abc\n", 4));
    assert(equal(take(fl_bytes_read_stdin_part(LIT(""), 64, 0, 0), 1), "def", 3));
    assert(equal(take(fl_bytes_read_stdin_part(LIT("x"), 64, 0, 0), 1), "x", 1));
    assert(WriteFile(writer, "\r\n\x1a!", 4, &wrote, NULL) && wrote == 4);
    assert(equal(take(fl_bytes_read_stdin_part(LIT(""), 2, 0, 1), 1), "\r\n", 2));
    assert(equal(take(fl_bytes_read_stdin_part(LIT(""), 64, 0, 0), 1), "\x1a!", 2));
    CloseHandle(writer);
    // End of input fails rather than reporting nothing ready forever.
    Word end = fl_bytes_read_stdin_part(LIT(""), 64, 0, 0);
    assert(fl_tag(end) == 1);
    fl_drop(end);
}

Word fl_entry(void) {
    Word args = take(fl_args_all(), 1);
    if (fl_tag(args)) {
        child(args);
        fl_drop(args);
        fflush(stdout);
        return 0;
    }
    fl_drop(args);
    check_path();
    check_process();
    check_fs();
    check_stdin();
    puts("windows runtime ok");
    return 0;
}
