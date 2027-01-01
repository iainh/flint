// flint/process on Windows. process_posix.c is the reference for each
// Result shape. Arguments are quoted for CommandLineToArgvW and the
// Microsoft C runtime, never passed through cmd.exe.
// wcscat and getenv stay within bounds checked here.
#define _CRT_SECURE_NO_WARNINGS
#include "win_text.h"
#include <stdio.h>
#include <string.h>
#include <wchar.h>

// fs_win.c: drop flint/fs locks before this process hands over to a child.
void fl_fs_release_locks(void);

Word fl_process_monotonic_ns(void) {
    static LARGE_INTEGER frequency;
    LARGE_INTEGER now;
    if (!frequency.QuadPart && !QueryPerformanceFrequency(&frequency)) fl_trap(__FILE__, __LINE__, 1, "monotonic clock unavailable");
    if (!QueryPerformanceCounter(&now)) fl_trap(__FILE__, __LINE__, 1, "monotonic clock unavailable");
    // Split the conversion so ticks * 1e9 cannot overflow.
    int64_t seconds = now.QuadPart / frequency.QuadPart, rest = now.QuadPart % frequency.QuadPart;
    return seconds * 1000000000 + rest * 1000000000 / frequency.QuadPart;
}

typedef struct {
    wchar_t *data;
    size_t len, cap;
} Wide;

static int append(Wide *w, const wchar_t *s, size_t n) {
    if (w->cap - w->len <= n) {
        size_t cap = w->cap ? w->cap : 256;
        while (cap - w->len <= n) cap *= 2;
        wchar_t *next = realloc(w->data, cap * sizeof *next);
        if (!next) return 0;
        w->data = next;
        w->cap = cap;
    }
    memcpy(w->data + w->len, s, n * sizeof *s);
    w->len += n;
    w->data[w->len] = 0;
    return 1;
}

// Quote for CommandLineToArgvW: backslashes are literal unless they precede
// a quote, so double those runs and the run before the closing quote.
static int quote(Wide *line, const wchar_t *arg) {
    if (line->len && !append(line, L" ", 1)) return 0;
    if (*arg && !wcspbrk(arg, L" \t\n\v\"")) return append(line, arg, wcslen(arg));
    if (!append(line, L"\"", 1)) return 0;
    for (const wchar_t *p = arg;; p++) {
        size_t slashes = 0;
        while (*p == L'\\') {
            p++;
            slashes++;
        }
        if (!*p) {
            for (size_t i = 0; i < 2 * slashes; i++) if (!append(line, L"\\", 1)) return 0;
            break;
        }
        size_t count = *p == L'"' ? 2 * slashes + 1 : slashes;
        for (size_t i = 0; i < count; i++) if (!append(line, L"\\", 1)) return 0;
        if (!append(line, p, 1)) return 0;
    }
    return append(line, L"\"", 1);
}

// Search only PATH for a bare name, adding .exe when it has no extension.
// Unlike CreateProcessW's own search, never look in the working directory,
// so a project cannot shadow clang with a file of the same name. Resolve a
// name with a separator against the working directory, like execv(3).
static DWORD find_program(const wchar_t *name, wchar_t **out) {
    if (wcspbrk(name, L"/\\:")) {
        const wchar_t *base = name;
        for (const wchar_t *p = name; *p; p++) if (*p == L'/' || *p == L'\\') base = p + 1;
        for (int exe = 0; exe < 2; exe++) {
            size_t len = wcslen(name);
            wchar_t *candidate = malloc((len + 5) * sizeof *candidate);
            if (!candidate) return ERROR_NOT_ENOUGH_MEMORY;
            memcpy(candidate, name, (len + 1) * sizeof *candidate);
            if (exe) wcscat(candidate, L".exe");
            DWORD n = GetFullPathNameW(candidate, 0, NULL, NULL);
            wchar_t *full = n ? malloc((size_t)n * sizeof *full) : NULL;
            DWORD got = full ? GetFullPathNameW(candidate, n, full, NULL) : 0;
            free(candidate);
            if (!got || got >= n) {
                free(full);
                return n ? ERROR_NOT_ENOUGH_MEMORY : GetLastError();
            }
            DWORD attributes = GetFileAttributesW(full);
            if (attributes != INVALID_FILE_ATTRIBUTES && !(attributes & FILE_ATTRIBUTE_DIRECTORY)) {
                *out = full;
                return 0;
            }
            free(full);
            if (wcschr(base, L'.')) break;
        }
        return ERROR_FILE_NOT_FOUND;
    }
    DWORD n = GetEnvironmentVariableW(L"PATH", NULL, 0);
    wchar_t *path = n ? malloc((size_t)n * sizeof *path) : NULL;
    if (!path || !GetEnvironmentVariableW(L"PATH", path, n)) {
        free(path);
        return n ? ERROR_NOT_ENOUGH_MEMORY : ERROR_FILE_NOT_FOUND;
    }
    n = SearchPathW(path, name, L".exe", 0, NULL, NULL);
    wchar_t *full = n ? malloc((size_t)n * sizeof *full) : NULL;
    DWORD error = 0;
    if (!n) error = GetLastError();
    else if (!full) error = ERROR_NOT_ENOUGH_MEMORY;
    else if (!SearchPathW(path, name, L".exe", n, full, NULL)) error = GetLastError();
    free(path);
    if (error) {
        free(full);
        return error;
    }
    *out = full;
    return 0;
}

// Inherit exactly these handles, even while other threads spawn children.
static DWORD spawn(const wchar_t *program, wchar_t *line, HANDLE std[3], PROCESS_INFORMATION *child) {
    HANDLE inherit[3];
    DWORD count = 0;
    for (int i = 0; i < 3; i++) {
        int seen = 0;
        for (DWORD j = 0; j < count; j++) seen |= inherit[j] == std[i];
        if (std[i] && std[i] != INVALID_HANDLE_VALUE && !seen) inherit[count++] = std[i];
    }
    SIZE_T size = 0;
    InitializeProcThreadAttributeList(NULL, 1, 0, &size);
    LPPROC_THREAD_ATTRIBUTE_LIST attributes = malloc(size);
    if (!attributes) return ERROR_NOT_ENOUGH_MEMORY;
    DWORD error = 0;
    if (!InitializeProcThreadAttributeList(attributes, 1, 0, &size)) error = GetLastError();
    else {
        if (count && !UpdateProcThreadAttribute(attributes, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, inherit, count * sizeof *inherit, NULL, NULL))
            error = GetLastError();
        STARTUPINFOEXW startup = {0};
        startup.StartupInfo.cb = sizeof startup;
        startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        startup.StartupInfo.hStdInput = std[0];
        startup.StartupInfo.hStdOutput = std[1];
        startup.StartupInfo.hStdError = std[2];
        startup.lpAttributeList = count ? attributes : NULL;
        if (!error && !CreateProcessW(program, line, NULL, NULL, count != 0, EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT,
                                      NULL, NULL, &startup.StartupInfo, child))
            error = GetLastError();
        DeleteProcThreadAttributeList(attributes);
    }
    free(attributes);
    return error;
}

typedef struct {
    HANDLE pipe;
    FlBuffer buffer;
    DWORD error;
} Reader;

static DWORD drain(Reader *r) {
    for (;;) {
        FlBuffer *b = &r->buffer;
        if (b->len == b->cap) {
            if (b->cap > INT64_MAX / 2) return ERROR_FILE_TOO_LARGE;
            if (!fl_buffer_grow(b, b->cap ? 2 * b->cap : 8192)) return ERROR_NOT_ENOUGH_MEMORY;
        }
        uint64_t want = b->cap - b->len;
        DWORD n = 0;
        if (!ReadFile(r->pipe, b->data + b->len, want > (1u << 30) ? (1u << 30) : (DWORD)want, &n, NULL)) {
            DWORD error = GetLastError();
            return error == ERROR_BROKEN_PIPE ? 0 : error;
        }
        b->len += n;
    }
}

static DWORD WINAPI read_stderr(void *context) {
    Reader *r = context;
    r->error = drain(r);
    return 0;
}

static HANDLE inheritable(HANDLE h) {
    HANDLE copy = NULL;
    if (h && h != INVALID_HANDLE_VALUE)
        DuplicateHandle(GetCurrentProcess(), h, GetCurrentProcess(), &copy, 0, TRUE, DUPLICATE_SAME_ACCESS);
    return copy;
}

// Read stdout here and stderr on a second thread. Either pipe can fill
// while the child blocks writing to the other, as with poll(2) on Linux.
static DWORD execute(const wchar_t *program, wchar_t *line, Reader streams[2], DWORD *status) {
    SECURITY_ATTRIBUTES shared = {sizeof shared, NULL, TRUE};
    HANDLE std[3] = {NULL, NULL, NULL}, readers[2] = {NULL, NULL};
    DWORD error = 0;
    std[0] = CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, &shared, OPEN_EXISTING, 0, NULL);
    if (std[0] == INVALID_HANDLE_VALUE) error = GetLastError();
    for (int i = 0; !error && i < 2; i++) {
        if (!CreatePipe(&readers[i], &std[i + 1], &shared, 0)) error = GetLastError();
        // Only the child's end is inheritable.
        else if (!SetHandleInformation(readers[i], HANDLE_FLAG_INHERIT, 0)) error = GetLastError();
    }
    PROCESS_INFORMATION child = {0};
    if (!error) error = spawn(program, line, std, &child);
    for (int i = 0; i < 3; i++) if (std[i] && std[i] != INVALID_HANDLE_VALUE) CloseHandle(std[i]);
    if (!error) {
        CloseHandle(child.hThread);
        streams[0].pipe = readers[0];
        streams[1].pipe = readers[1];
        HANDLE thread = CreateThread(NULL, 0, read_stderr, &streams[1], 0, NULL);
        if (!thread) error = GetLastError();
        else {
            error = drain(&streams[0]);
            // On failure the child could block forever writing to stdout.
            if (error) TerminateProcess(child.hProcess, 1);
            WaitForSingleObject(thread, INFINITE);
            CloseHandle(thread);
            if (!error) error = streams[1].error;
        }
        if (thread) {
            WaitForSingleObject(child.hProcess, INFINITE);
            if (!GetExitCodeProcess(child.hProcess, status) && !error) error = GetLastError();
        } else {
            TerminateProcess(child.hProcess, 1);
        }
        CloseHandle(child.hProcess);
    }
    for (int i = 0; i < 2; i++) if (readers[i]) CloseHandle(readers[i]);
    return error;
}

// Spawn with this process's standard handles, wait and exit with the
// child's status. Release flint/fs locks first: on Linux, exec(2) closes
// them, and the image this exact path names is already mapped.
static DWORD replace(const wchar_t *program, wchar_t *line) {
    fflush(stdout);
    fflush(stderr);
    HANDLE std[3] = {inheritable(GetStdHandle(STD_INPUT_HANDLE)), inheritable(GetStdHandle(STD_OUTPUT_HANDLE)),
                     inheritable(GetStdHandle(STD_ERROR_HANDLE))};
    PROCESS_INFORMATION child = {0};
    DWORD error = spawn(program, line, std, &child);
    for (int i = 0; i < 3; i++) if (std[i]) CloseHandle(std[i]);
    if (error) return error;
    CloseHandle(child.hThread);
    fl_fs_release_locks();
    // The console delivers Ctrl+C to the whole group. Let the child decide.
    SetConsoleCtrlHandler(NULL, TRUE);
    DWORD status = 1;
    WaitForSingleObject(child.hProcess, INFINITE);
    GetExitCodeProcess(child.hProcess, &status);
    ExitProcess(status);
}

static Word launch(Word program, Word args, int exec) {
    const char *error = NULL;
    DWORD code = 0, status = 0;
    Wide line = {0};
    wchar_t *name = NULL, *full = NULL;
    Reader streams[2] = {{0}, {0}};
    if (!fl_length(program)) error = "empty program name";
    else if (memchr(fl_bytes(program), 0, fl_length(program))) error = "NUL in program name";
    else if (!(name = win_wide(fl_bytes(program), fl_length(program)))) error = "invalid UTF-8 in program name";
    else if ((code = find_program(name, &full))) {}
    else {
        // argv[0] is the bare name, as execv's caller in link.fl expects.
        const wchar_t *base = name;
        for (const wchar_t *p = name; *p; p++) if (*p == L'/' || *p == L'\\') base = p + 1;
        if (!quote(&line, exec ? base : name)) error = "out of memory";
    }
    Word items = fl_copy(args);
    while (!error && !code && fl_tag(items)) {
        Word item = fl_field(items, 0), tail = fl_field(items, 1);
        wchar_t *arg = NULL;
        if (memchr(fl_bytes(item), 0, fl_length(item))) error = "NUL in argument";
        else if (!(arg = win_wide(fl_bytes(item), fl_length(item)))) error = "invalid UTF-8 in argument";
        else if (!quote(&line, arg)) error = "out of memory";
        free(arg);
        fl_drop(item);
        fl_drop(items);
        items = tail;
    }
    fl_drop(items);
    if (!error && !code) code = exec ? replace(full, line.data) : execute(full, line.data, streams, &status);
    free(line.data);
    free(name);
    free(full);
    fl_drop(args);
    fl_drop(program);
    Word value = 0;
    if (code == ERROR_FILE_NOT_FOUND || code == ERROR_PATH_NOT_FOUND) error = "FileNotFound";
    else if (code == ERROR_BAD_EXE_FORMAT) error = "not a Windows executable";
    else if (code) {
        wchar_t *text = NULL;
        DWORD n = FormatMessageW(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS | FORMAT_MESSAGE_ALLOCATE_BUFFER,
                                 NULL, code, 0, (LPWSTR)&text, 0, NULL);
        while (n && (text[n - 1] == L'\r' || text[n - 1] == L'\n' || text[n - 1] == L' ' || text[n - 1] == L'.')) n--;
        if (n) value = win_narrow(text, n);
        if (text) LocalFree(text);
        if (!value) error = "subprocess error";
    }
    if (error) value = fl_literal(error, strlen(error));
    if (value) {
        free(streams[0].buffer.storage);
        free(streams[1].buffer.storage);
    } else {
        // NTSTATUS failures such as 0xC0000005 become negative, as signals
        // do on Linux. Ordinary exit codes stay non-negative.
        Word exit_code = (Word)(int32_t)status;
        value = fl_make(0, 3, 6, (Word[]){exit_code, fl_buffer_finish(&streams[0].buffer), fl_buffer_finish(&streams[1].buffer)});
        return fl_make(0, 1, 1, &value);
    }
    return fl_make(1, 1, 1, &value);
}

Word fl_process_run(Word program, Word args) { return launch(program, args, 0); }
Word fl_process_exec(Word path, Word args) { return launch(path, args, 1); }

Word fl_process_sleep_ms(Word ms) {
    while (ms > 0) {
        DWORD step = ms > 0x7FFFFFFF ? 0x7FFFFFFF : (DWORD)ms;
        Sleep(step);
        ms -= step;
    }
    return 0;
}

Word fl_process_host_target(void) {
#ifdef _M_ARM64
    const char target[] = "aarch64-windows-msvc";
#else
    const char target[] = "x86_64-windows-msvc";
#endif
    return fl_literal(target, sizeof target - 1);
}

Word fl_process_env(Word name) {
    wchar_t *key = memchr(fl_bytes(name), 0, fl_length(name)) ? NULL : win_wide(fl_bytes(name), fl_length(name));
    fl_drop(name);
    Word value = 0;
    if (key && *key && !wcschr(key, L'=')) {
        DWORD n = GetEnvironmentVariableW(key, NULL, 0);
        wchar_t *text = n ? malloc((size_t)n * sizeof *text) : NULL;
        if (text) {
            // An empty variable reports a size of 1 and a length of 0.
            DWORD len = GetEnvironmentVariableW(key, text, n);
            if (len < n) value = win_narrow(text, len);
        }
        free(text);
    }
    free(key);
    if (!value) return fl_make(1, 1, 0, (Word[]){0});
    return fl_make(0, 1, 1, &value);
}

Word fl_process_stderr_color(void) {
    HANDLE err = GetStdHandle(STD_ERROR_HANDLE);
    DWORD mode;
    if (!err || err == INVALID_HANDLE_VALUE || !GetConsoleMode(err, &mode)) return 0;
    const char *no_color = getenv("NO_COLOR");
    if (no_color && no_color[0] != '\0') return 0;
    const char *term = getenv("TERM");
    if (term && strcmp(term, "dumb") == 0) return 0;
    // Consoles before Windows 10 1511 print escape sequences literally.
    return (mode & ENABLE_VIRTUAL_TERMINAL_PROCESSING) || SetConsoleMode(err, mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
}
