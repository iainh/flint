// flint/fs on Windows. fs_posix.c is the reference: every function keeps
// its Result shape and the stable error names that callers match
// ("FileNotFound", "PathAlreadyExists", "NotDir", "SymLinkLoop",
// "StreamTooLong"). Descriptors are Win32 handles carried in an Int, and
// -100 (AT_FDCWD on Linux) names the working directory.
//
// Paths go through the wide API and GetFullPathNameW, so both separators
// work. Long paths get the \\?\ prefix instead of a fixed MAX_PATH buffer.
// Results use forward slashes, matching src/path.fl and editor_path.fl.
#include "win_text.h"
#include <stdint.h>
#include <string.h>
#include <wchar.h>

#define AT_CWD (-100)

// Win32 error codes double as this file's error values. 0 is success.
static Word result(DWORD error, Word value) {
    if (error) {
        const char *name = NULL;
        switch (error) {
        case ERROR_FILE_NOT_FOUND: case ERROR_PATH_NOT_FOUND: case ERROR_INVALID_DRIVE:
        case ERROR_BAD_NETPATH: case ERROR_BAD_NET_NAME: name = "FileNotFound"; break;
        case ERROR_NOT_ENOUGH_MEMORY: case ERROR_OUTOFMEMORY: name = "out of memory"; break;
        case ERROR_NO_UNICODE_TRANSLATION: name = "invalid UTF-8 or UTF-16 path"; break;
        }
        value = 0;
        if (name) value = fl_literal(name, strlen(name));
        else {
            // The system message is localized but always valid UTF-16.
            wchar_t *text = NULL;
            DWORD n = FormatMessageW(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS | FORMAT_MESSAGE_ALLOCATE_BUFFER,
                                     NULL, error, 0, (LPWSTR)&text, 0, NULL);
            while (n && (text[n - 1] == L'\r' || text[n - 1] == L'\n' || text[n - 1] == L' ' || text[n - 1] == L'.')) n--;
            if (n) value = win_narrow(text, n);
            if (text) LocalFree(text);
            if (!value) value = fl_literal("filesystem error", sizeof "filesystem error" - 1);
        }
    }
    return fl_make(error != 0, 1, value != 0, &value);
}

static Word at_result(DWORD error, Word value) {
    if (!error) return fl_make(0, 1, 0, &value);
    const char *message;
    switch (error) {
    case ERROR_FILE_NOT_FOUND: case ERROR_PATH_NOT_FOUND: message = "FileNotFound"; break;
    case ERROR_ALREADY_EXISTS: case ERROR_FILE_EXISTS: message = "PathAlreadyExists"; break;
    case ERROR_DIRECTORY: message = "NotDir"; break;
    case ERROR_CANT_RESOLVE_FILENAME: case ERROR_STOPPED_ON_SYMLINK: message = "SymLinkLoop"; break;
    default: return result(error, 0);
    }
    Word text = fl_literal(message, strlen(message));
    return fl_make(1, 1, 1, &text);
}

static DWORD check_path(Word path) {
    const char *s = fl_bytes(path);
    size_t len = fl_length(path);
    if (memchr(s, 0, len)) return ERROR_INVALID_NAME;
    return fl_valid_utf8((const unsigned char *)s, len) ? 0 : ERROR_NO_UNICODE_TRANSLATION;
}

// Reject traversal, both separators and drive or stream syntax.
static DWORD child_name(Word name) {
    DWORD error = check_path(name);
    if (error) return error;
    const char *s = fl_bytes(name);
    return !*s || strpbrk(s, "/\\:") || !strcmp(s, ".") || !strcmp(s, "..") ? ERROR_INVALID_NAME : 0;
}

static HANDLE handle(Word fd) { return (HANDLE)(intptr_t)fd; }

static int separator(wchar_t c) { return c == L'/' || c == L'\\'; }

static int absolute(const wchar_t *s) {
    return separator(s[0]) || (s[0] && s[1] == L':');
}

static wchar_t *concat(const wchar_t *a, const wchar_t *between, const wchar_t *b) {
    size_t na = wcslen(a), nm = wcslen(between), nb = wcslen(b);
    wchar_t *out = malloc((na + nm + nb + 1) * sizeof *out);
    if (!out) return NULL;
    memcpy(out, a, na * sizeof *out);
    memcpy(out + na, between, nm * sizeof *out);
    memcpy(out + na + nm, b, (nb + 1) * sizeof *out);
    return out;
}

// Normalize separators, . and .. against the working directory, then add
// the \\?\ prefix past CreateDirectoryW's MAX_PATH - 12 limit.
static DWORD full_path(const wchar_t *path, wchar_t **out) {
    DWORD n = GetFullPathNameW(path, 0, NULL, NULL);
    if (!n) return GetLastError();
    wchar_t *full = malloc((size_t)n * sizeof *full);
    if (!full) return ERROR_NOT_ENOUGH_MEMORY;
    DWORD len = GetFullPathNameW(path, n, full, NULL);
    if (!len || len >= n) {
        free(full);
        return len ? ERROR_BUFFER_OVERFLOW : GetLastError();
    }
    if (len >= MAX_PATH - 12 && wcsncmp(full, L"\\\\?\\", 4)) {
        wchar_t *prefixed = full[0] == L'\\' && full[1] == L'\\' ? concat(L"\\\\?\\UNC\\", L"", full + 2) : concat(L"\\\\?\\", L"", full);
        free(full);
        if (!prefixed) return ERROR_NOT_ENOUGH_MEMORY;
        full = prefixed;
    }
    *out = full;
    return 0;
}

// Drop the \\?\ prefix, which GetFullPathNameW leaves unnormalized.
static const wchar_t *plain(const wchar_t *path, int *unc) {
    *unc = 0;
    if (wcsncmp(path, L"\\\\?\\UNC\\", 8) == 0) {
        *unc = 1;
        return path + 8;
    }
    return wcsncmp(path, L"\\\\?\\", 4) == 0 ? path + 4 : path;
}

static DWORD final_path(HANDLE h, wchar_t **out) {
    DWORD n = GetFinalPathNameByHandleW(h, NULL, 0, FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
    if (!n) return GetLastError();
    wchar_t *path = malloc(((size_t)n + 1) * sizeof *path);
    if (!path) return ERROR_NOT_ENOUGH_MEMORY;
    DWORD len = GetFinalPathNameByHandleW(h, path, n + 1, FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
    if (!len || len > n) {
        free(path);
        return len ? ERROR_BUFFER_OVERFLOW : GetLastError();
    }
    *out = path;
    return 0;
}

// Resolve a UTF-8 path against an open directory handle, like openat(2).
// Absolute paths ignore the parent. The caller frees *out.
static DWORD resolve(Word parent, Word path, wchar_t **out) {
    wchar_t *wide = win_wide(fl_bytes(path), fl_length(path));
    if (!wide) return ERROR_NO_UNICODE_TRANSLATION;
    DWORD error = 0;
    wchar_t *joined = wide;
    if (parent != AT_CWD && !absolute(wide)) {
        wchar_t *base;
        error = final_path(handle(parent), &base);
        if (!error) {
            int unc;
            const wchar_t *dir = plain(base, &unc);
            joined = concat(unc ? L"\\\\" : L"", dir, L"");
            wchar_t *with_child = joined ? concat(joined, L"\\", wide) : NULL;
            free(joined);
            joined = with_child;
            free(base);
            if (!joined) error = ERROR_NOT_ENOUGH_MEMORY;
        }
    }
    if (!error) error = full_path(joined, out);
    if (joined != wide) free(joined);
    free(wide);
    return error;
}

static DWORD open_path(Word path, wchar_t **out) {
    DWORD error = check_path(path);
    return error ? error : resolve(AT_CWD, path, out);
}

// Results use forward slashes and no \\?\ prefix, whatever Win32 returned.
static Word portable(wchar_t *path) {
    int unc;
    const wchar_t *s = plain(path, &unc);
    wchar_t *copy = concat(unc ? L"\\\\" : L"", s, L"");
    if (!copy) return 0;
    for (wchar_t *p = copy; *p; p++) if (*p == L'\\') *p = L'/';
    Word text = win_narrow(copy, wcslen(copy));
    free(copy);
    return text;
}

// Symlinks and junctions are links. Other reparse points, such as cloud
// placeholders and deduplicated files, are ordinary files or directories.
static int is_link(DWORD attributes, DWORD tag) {
    return (attributes & FILE_ATTRIBUTE_REPARSE_POINT) && (tag == IO_REPARSE_TAG_SYMLINK || tag == IO_REPARSE_TAG_MOUNT_POINT);
}

static DWORD inspect_path(const wchar_t *path, DWORD *attributes, int *link) {
    WIN32_FILE_ATTRIBUTE_DATA data;
    if (!GetFileAttributesExW(path, GetFileExInfoStandard, &data)) return GetLastError();
    *attributes = data.dwFileAttributes;
    *link = 0;
    if (data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) {
        WIN32_FIND_DATAW find;
        HANDLE h = FindFirstFileExW(path, FindExInfoBasic, &find, FindExSearchNameMatch, NULL, 0);
        if (h == INVALID_HANDLE_VALUE) return GetLastError();
        FindClose(h);
        *link = is_link(find.dwFileAttributes, find.dwReserved0);
    }
    return 0;
}

static DWORD handle_info(HANDLE h, BY_HANDLE_FILE_INFORMATION *info, int *link) {
    if (!GetFileInformationByHandle(h, info)) return GetLastError();
    *link = 0;
    if (info->dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) {
        FILE_ATTRIBUTE_TAG_INFO tag;
        if (!GetFileInformationByHandleEx(h, FileAttributeTagInfo, &tag, sizeof tag)) return GetLastError();
        *link = is_link(tag.FileAttributes, tag.ReparseTag);
    }
    return 0;
}

Word fl_fs_executable(void) {
    DWORD cap = MAX_PATH;
    for (;;) {
        wchar_t *path = malloc((size_t)cap * sizeof *path);
        if (!path) return result(ERROR_NOT_ENOUGH_MEMORY, 0);
        DWORD n = GetModuleFileNameW(NULL, path, cap);
        if (!n) {
            DWORD error = GetLastError();
            free(path);
            return result(error, 0);
        }
        if (n < cap) {
            Word text = portable(path);
            free(path);
            return result(text ? 0 : ERROR_NO_UNICODE_TRANSLATION, text);
        }
        free(path);
        if (cap > 32768) return result(ERROR_FILENAME_EXCED_RANGE, 0);
        cap *= 2;
    }
}

// Six characters from the same alphabet as mkdtemp(3). Exclusive creation
// decides ownership, so the generator only needs to avoid collisions.
static void suffix(char out[6], uint64_t *state) {
    static const char alphabet[] = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    for (int i = 0; i < 6; i++) {
        *state ^= *state << 13;
        *state ^= *state >> 7;
        *state ^= *state << 17;
        out[i] = alphabet[*state % (sizeof alphabet - 1)];
    }
}

static uint64_t seed(const void *address) {
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    static volatile LONG counter;
    return (uint64_t)now.QuadPart ^ ((uint64_t)GetCurrentProcessId() << 32) ^ (uint64_t)(uintptr_t)address ^
           ((uint64_t)InterlockedIncrement(&counter) << 48) ^ UINT64_C(0x9E3779B97F4A7C15);
}

Word fl_fs_temp_dir(Word prefix) {
    DWORD error = check_path(prefix);
    Word made = 0;
    uint64_t state = seed(&prefix);
    for (int attempt = 0; !error && attempt < 100; attempt++) {
        char name[6];
        suffix(name, &state);
        Word candidate = fl_concat(fl_copy(prefix), fl_literal(name, 6));
        wchar_t *full;
        error = resolve(AT_CWD, candidate, &full);
        if (!error) {
            if (!CreateDirectoryW(full, NULL)) error = GetLastError();
            free(full);
        }
        if (!error) {
            made = candidate;
            break;
        }
        fl_drop(candidate);
        if (error == ERROR_ALREADY_EXISTS) error = attempt == 99 ? ERROR_ALREADY_EXISTS : 0;
    }
    fl_drop(prefix);
    return result(error, made);
}

static DWORD read_all(HANDLE h, FlBuffer *buffer, uint64_t limit) {
    while (buffer->len < limit) {
        if (buffer->len == buffer->cap) {
            if (buffer->cap > INT64_MAX / 2) return ERROR_FILE_TOO_LARGE;
            uint64_t capacity = buffer->cap ? 2 * buffer->cap : 8192;
            if (capacity > limit) capacity = limit;
            if (!fl_buffer_grow(buffer, capacity)) return ERROR_NOT_ENOUGH_MEMORY;
        }
        uint64_t want = buffer->cap - buffer->len;
        DWORD n = 0;
        if (!ReadFile(h, buffer->data + buffer->len, want > (1u << 30) ? (1u << 30) : (DWORD)want, &n, NULL)) {
            DWORD error = GetLastError();
            return error == ERROR_BROKEN_PIPE || error == ERROR_HANDLE_EOF ? 0 : error;
        }
        if (!n) break;
        buffer->len += n;
    }
    return 0;
}

static HANDLE open_file(const wchar_t *path, DWORD access, DWORD disposition, DWORD flags) {
    // Share deletion too, so another process can rename or replace a file
    // while we read it, as it could on Linux.
    return CreateFileW(path, access, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, disposition,
                       FILE_ATTRIBUTE_NORMAL | flags, NULL);
}

Word fl_fs_read_limit(Word path, Word limit) {
    DWORD error = limit > 0 ? 0 : ERROR_INVALID_PARAMETER;
    wchar_t *full = NULL;
    if (!error) error = open_path(path, &full);
    FlBuffer buffer = {0};
    if (!error) {
        HANDLE h = open_file(full, GENERIC_READ, OPEN_EXISTING, 0);
        if (h == INVALID_HANDLE_VALUE) error = GetLastError();
        else {
            error = read_all(h, &buffer, (uint64_t)limit);
            CloseHandle(h);
        }
    }
    free(full);
    fl_drop(path);
    if (limit > 0 && buffer.len == (uint64_t)limit) {
        free(buffer.storage);
        Word message = fl_literal("StreamTooLong", sizeof("StreamTooLong") - 1);
        return fl_make(1, 1, 1, &message);
    }
    if (error) free(buffer.storage);
    return result(error, error ? 0 : fl_buffer_finish(&buffer));
}

Word fl_fs_read(Word path) { return fl_fs_read_limit(path, INT64_MAX); }

static DWORD write_all(HANDLE h, Word data) {
    const char *bytes = fl_bytes(data);
    uint64_t len = fl_length(data), offset = 0;
    while (offset < len) {
        uint64_t want = len - offset;
        DWORD n = 0;
        if (!WriteFile(h, bytes + offset, want > (1u << 30) ? (1u << 30) : (DWORD)want, &n, NULL)) return GetLastError();
        if (!n) return ERROR_WRITE_FAULT;
        offset += n;
    }
    return 0;
}

// Write a sibling and publish it with one MoveFileExW, as rename(2) does.
static DWORD replace_file(const wchar_t *full, Word data) {
    DWORD attributes;
    int link;
    DWORD error = inspect_path(full, &attributes, &link);
    if (error) return error;
    if (link || (attributes & FILE_ATTRIBUTE_DIRECTORY)) return ERROR_INVALID_PARAMETER;
    uint64_t state = seed(full);
    for (int attempt = 0; attempt < 100; attempt++) {
        char name[8] = ".";
        suffix(name + 1, &state);
        wchar_t tail[8];
        for (int i = 0; i < 7; i++) tail[i] = (wchar_t)name[i];
        tail[7] = 0;
        wchar_t *tmp = concat(full, L"", tail);
        if (!tmp) return ERROR_NOT_ENOUGH_MEMORY;
        HANDLE h = open_file(tmp, GENERIC_WRITE, CREATE_NEW, 0);
        if (h == INVALID_HANDLE_VALUE) {
            error = GetLastError();
            free(tmp);
            if (error == ERROR_FILE_EXISTS) continue;
            return error;
        }
        error = write_all(h, data);
        if (!CloseHandle(h) && !error) error = GetLastError();
        if (!error && !MoveFileExW(tmp, full, MOVEFILE_REPLACE_EXISTING)) error = GetLastError();
        if (error) DeleteFileW(tmp);
        free(tmp);
        return error;
    }
    return ERROR_FILE_EXISTS;
}

static Word write_file(Word path, Word data, int replace) {
    wchar_t *full = NULL;
    DWORD error = open_path(path, &full);
    if (!error && replace) error = replace_file(full, data);
    else if (!error) {
        HANDLE h = open_file(full, GENERIC_WRITE, CREATE_ALWAYS, 0);
        if (h == INVALID_HANDLE_VALUE) error = GetLastError();
        else {
            error = write_all(h, data);
            if (!CloseHandle(h) && !error) error = GetLastError();
        }
    }
    free(full);
    fl_drop(path);
    fl_drop(data);
    return result(error, 0);
}

Word fl_fs_write(Word path, Word data) { return write_file(path, data, 0); }
Word fl_fs_replace(Word path, Word data) { return write_file(path, data, 1); }

static int compare_names(const void *a, const void *b) {
    return strcmp(fl_bytes(*(const Word *)a), fl_bytes(*(const Word *)b));
}

static Word list_entries(Word path, int classify, Word suffix_text) {
    wchar_t *full = NULL, *suffix_wide = NULL;
    DWORD error = open_path(path, &full);
    fl_drop(path);
    if (!error && suffix_text && !(suffix_wide = win_wide(fl_bytes(suffix_text), fl_length(suffix_text))))
        error = ERROR_NO_UNICODE_TRANSLATION;
    size_t suffix_len = suffix_wide ? wcslen(suffix_wide) : 0;
    HANDLE find = INVALID_HANDLE_VALUE;
    WIN32_FIND_DATAW entry;
    if (!error) {
        size_t n = wcslen(full);
        wchar_t *pattern = concat(full, n && separator(full[n - 1]) ? L"" : L"\\", L"*");
        if (!pattern) error = ERROR_NOT_ENOUGH_MEMORY;
        else {
            find = FindFirstFileExW(pattern, FindExInfoBasic, &entry, FindExSearchNameMatch, NULL, FIND_FIRST_EX_LARGE_FETCH);
            if (find == INVALID_HANDLE_VALUE) {
                error = GetLastError();
                // A drive root has no . or .. entry, so an empty one matches nothing.
                DWORD attributes = GetFileAttributesW(full);
                if (error == ERROR_FILE_NOT_FOUND && attributes != INVALID_FILE_ATTRIBUTES)
                    error = attributes & FILE_ATTRIBUTE_DIRECTORY ? ERROR_NO_MORE_FILES : ERROR_DIRECTORY;
            }
            free(pattern);
        }
    }
    free(full);
    Word *names = NULL;
    size_t len = 0, capacity = 0;
    for (int more = find != INVALID_HANDLE_VALUE; !error && more; more = FindNextFileW(find, &entry)) {
        const wchar_t *s = entry.cFileName;
        if (!wcscmp(s, L".") || !wcscmp(s, L"..")) continue;
        int directory = 0;
        if (classify) {
            // Like fstatat with AT_SYMLINK_NOFOLLOW: skip links and devices.
            if (is_link(entry.dwFileAttributes, entry.dwReserved0) || (entry.dwFileAttributes & FILE_ATTRIBUTE_DEVICE)) continue;
            directory = (entry.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
        }
        size_t n = wcslen(s);
        if (!directory && suffix_len && (n < suffix_len || wcscmp(s + n - suffix_len, suffix_wide))) continue;
        Word name = win_narrow(s, n);
        if (!name) {
            error = ERROR_NO_UNICODE_TRANSLATION;
            break;
        }
        if (len == capacity) {
            capacity = capacity ? capacity * 2 : 16;
            Word *next = realloc(names, capacity * sizeof *names);
            if (!next) {
                fl_drop(name);
                error = ERROR_NOT_ENOUGH_MEMORY;
                break;
            }
            names = next;
        }
        // source.fl and fmt.fl recognize directories by this suffix.
        names[len++] = directory ? fl_concat(name, fl_literal("/", 1)) : name;
    }
    if (!error && find != INVALID_HANDLE_VALUE && GetLastError() != ERROR_NO_MORE_FILES) error = GetLastError();
    if (error == ERROR_NO_MORE_FILES) error = 0;
    if (find != INVALID_HANDLE_VALUE) FindClose(find);
    if (suffix_text) fl_drop(suffix_text);
    free(suffix_wide);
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
Word fl_fs_entries_with_suffix(Word path, Word suffix_text) { return list_entries(path, 1, suffix_text); }

Word fl_fs_mkdir(Word path) {
    wchar_t *full = NULL;
    DWORD error = open_path(path, &full);
    if (!error && !CreateDirectoryW(full, NULL)) error = GetLastError();
    free(full);
    fl_drop(path);
    return result(error, 0);
}

// remove(3) deletes a file or an empty directory. Unlike Linux, Windows
// refuses to delete a read-only file, so clear that attribute first.
static DWORD remove_path(const wchar_t *full) {
    DWORD attributes = GetFileAttributesW(full);
    if (attributes == INVALID_FILE_ATTRIBUTES) return GetLastError();
    if (attributes & FILE_ATTRIBUTE_DIRECTORY) return RemoveDirectoryW(full) ? 0 : GetLastError();
    if (DeleteFileW(full)) return 0;
    DWORD error = GetLastError();
    if (error == ERROR_ACCESS_DENIED && (attributes & FILE_ATTRIBUTE_READONLY) &&
        SetFileAttributesW(full, attributes & ~FILE_ATTRIBUTE_READONLY)) {
        if (DeleteFileW(full)) return 0;
        error = GetLastError();
        SetFileAttributesW(full, attributes);
    }
    return error;
}

Word fl_fs_remove(Word path) {
    wchar_t *full = NULL;
    DWORD error = open_path(path, &full);
    if (!error) error = remove_path(full);
    free(full);
    fl_drop(path);
    return result(error, 0);
}

// NTFS refuses to replace a running executable or a file another process
// opened without delete sharing, but it can rename one. Move the old file
// to a hidden sibling, publish the new one and delete the old name if no
// process still maps it. link.fl removes leftovers before later builds.
static DWORD replace_busy(const wchar_t *from, const wchar_t *to) {
    const wchar_t *slash = wcsrchr(to, L'\\');
    const wchar_t *dot = wcsrchr(slash ? slash : to, L'.');
    size_t dir = slash ? (size_t)(slash - to) + 1 : 0;
    uint64_t state = seed(to);
    for (int attempt = 0; attempt < 100; attempt++) {
        char name[6];
        suffix(name, &state);
        wchar_t middle[19] = L".flint-old-";
        for (int i = 0; i < 6; i++) middle[11 + i] = (wchar_t)name[i];
        middle[17] = 0;
        wchar_t *base = malloc((dir + 1) * sizeof *base);
        if (!base) return ERROR_NOT_ENOUGH_MEMORY;
        memcpy(base, to, dir * sizeof *base);
        base[dir] = 0;
        wchar_t *aside = concat(base, middle, dot ? dot : L"");
        free(base);
        if (!aside) return ERROR_NOT_ENOUGH_MEMORY;
        if (!MoveFileExW(to, aside, 0)) {
            DWORD error = GetLastError();
            free(aside);
            if (error == ERROR_ALREADY_EXISTS || error == ERROR_FILE_EXISTS) continue;
            return error;
        }
        DWORD error = 0;
        if (!MoveFileExW(from, to, MOVEFILE_REPLACE_EXISTING)) {
            error = GetLastError();
            MoveFileExW(aside, to, 0);
        } else DeleteFileW(aside);
        free(aside);
        return error;
    }
    return ERROR_ALREADY_EXISTS;
}

Word fl_fs_rename(Word source, Word destination) {
    wchar_t *from = NULL, *to = NULL;
    DWORD error = open_path(source, &from);
    if (!error) error = open_path(destination, &to);
    if (!error && !MoveFileExW(from, to, MOVEFILE_REPLACE_EXISTING)) {
        error = GetLastError();
        DWORD attributes = GetFileAttributesW(to);
        if ((error == ERROR_ACCESS_DENIED || error == ERROR_SHARING_VIOLATION) && attributes != INVALID_FILE_ATTRIBUTES &&
            !(attributes & FILE_ATTRIBUTE_DIRECTORY))
            error = replace_busy(from, to);
    }
    free(from);
    free(to);
    fl_drop(source);
    fl_drop(destination);
    return result(error, 0);
}

Word fl_fs_open_dir_at(Word parent, Word path, Word follow) {
    DWORD error = follow ? check_path(path) : child_name(path);
    wchar_t *full = NULL;
    HANDLE h = INVALID_HANDLE_VALUE;
    if (!error) error = resolve(parent, path, &full);
    if (!error) {
        // Handles are never inherited, matching O_CLOEXEC.
        h = CreateFileW(full, FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES,
                        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
                        FILE_FLAG_BACKUP_SEMANTICS | (follow ? 0 : FILE_FLAG_OPEN_REPARSE_POINT), NULL);
        if (h == INVALID_HANDLE_VALUE) error = GetLastError();
        else {
            BY_HANDLE_FILE_INFORMATION info;
            int link;
            error = handle_info(h, &info, &link);
            if (!error && link) error = ERROR_CANT_RESOLVE_FILENAME;
            else if (!error && !(info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) error = ERROR_DIRECTORY;
            if (error) {
                CloseHandle(h);
                h = INVALID_HANDLE_VALUE;
            }
        }
    }
    free(full);
    fl_drop(path);
    return at_result(error, error ? 0 : (Word)(intptr_t)h);
}

// process_win.c releases these locks before replacing the process, as
// exec(2) closes every O_CLOEXEC descriptor and with it each flock(2).
static SRWLOCK locks_guard = SRWLOCK_INIT;
static HANDLE locks[16];

static void forget_lock(HANDLE h) {
    AcquireSRWLockExclusive(&locks_guard);
    for (int i = 0; i < 16; i++) if (locks[i] == h) locks[i] = NULL;
    ReleaseSRWLockExclusive(&locks_guard);
}

void fl_fs_release_locks(void) {
    AcquireSRWLockExclusive(&locks_guard);
    for (int i = 0; i < 16; i++) {
        if (!locks[i]) continue;
        OVERLAPPED at = {0};
        UnlockFileEx(locks[i], 0, MAXDWORD, MAXDWORD, &at);
        locks[i] = NULL;
    }
    ReleaseSRWLockExclusive(&locks_guard);
}

Word fl_fs_close(Word fd) {
    if (fd == AT_CWD) return result(ERROR_INVALID_HANDLE, 0);
    forget_lock(handle(fd));
    return result(CloseHandle(handle(fd)) ? 0 : GetLastError(), 0);
}

Word fl_fs_absolute_dir(Word fd) {
    wchar_t *path = NULL;
    DWORD error = 0;
    if (fd == AT_CWD) {
        DWORD n = GetCurrentDirectoryW(0, NULL);
        path = n ? malloc((size_t)n * sizeof *path) : NULL;
        if (!n) error = GetLastError();
        else if (!path) error = ERROR_NOT_ENOUGH_MEMORY;
        else if (!GetCurrentDirectoryW(n, path)) error = GetLastError();
    } else error = final_path(handle(fd), &path);
    Word text = error ? 0 : portable(path);
    free(path);
    if (!error && !text) error = ERROR_NO_UNICODE_TRANSLATION;
    return result(error, text);
}

Word fl_fs_mkdir_at(Word parent, Word path) {
    DWORD error = check_path(path);
    wchar_t *full = NULL;
    if (!error) error = resolve(parent, path, &full);
    if (!error && !CreateDirectoryW(full, NULL)) error = GetLastError();
    free(full);
    fl_drop(path);
    return at_result(error, 0);
}

Word fl_fs_kind_at(Word parent, Word path) {
    DWORD error = check_path(path);
    wchar_t *full = NULL;
    Word kind = 0;
    if (!error) error = resolve(parent, path, &full);
    if (!error) {
        DWORD attributes;
        int link;
        error = inspect_path(full, &attributes, &link);
        if (!error) kind = !link && !(attributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_DEVICE)) ? 1 : 2;
        else if (error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND) error = 0;
    }
    free(full);
    fl_drop(path);
    return at_result(error, kind);
}

Word fl_fs_create_at(Word parent, Word name, Word data) {
    DWORD error = child_name(name);
    wchar_t *full = NULL;
    if (!error) error = resolve(parent, name, &full);
    if (!error) {
        HANDLE h = open_file(full, GENERIC_WRITE, CREATE_NEW, 0);
        if (h == INVALID_HANDLE_VALUE) error = GetLastError();
        else {
            error = write_all(h, data);
            if (!CloseHandle(h) && !error) error = GetLastError();
        }
    }
    free(full);
    fl_drop(name);
    fl_drop(data);
    return at_result(error, 0);
}

Word fl_fs_open_single_at(Word parent, Word name, Word create) {
    DWORD error = child_name(name);
    wchar_t *full = NULL;
    HANDLE h = INVALID_HANDLE_VALUE;
    if (!error) error = resolve(parent, name, &full);
    if (!error) {
        // FILE_APPEND_DATA without FILE_WRITE_DATA appends, like O_APPEND.
        h = open_file(full, GENERIC_READ | FILE_APPEND_DATA, create ? OPEN_ALWAYS : OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT);
        if (h == INVALID_HANDLE_VALUE) error = GetLastError();
        else {
            BY_HANDLE_FILE_INFORMATION info;
            int link;
            error = handle_info(h, &info, &link);
            if (!error && (link || (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) || info.nNumberOfLinks != 1))
                error = ERROR_INVALID_PARAMETER;
            if (error) {
                CloseHandle(h);
                h = INVALID_HANDLE_VALUE;
            }
        }
    }
    free(full);
    fl_drop(name);
    return at_result(error, error ? 0 : (Word)(intptr_t)h);
}

static DWORD read_at(HANDLE h, char *data, uint64_t len, uint64_t offset, uint64_t *done) {
    *done = 0;
    while (*done < len) {
        OVERLAPPED at = {0};
        uint64_t position = offset + *done;
        at.Offset = (DWORD)position;
        at.OffsetHigh = (DWORD)(position >> 32);
        uint64_t want = len - *done;
        DWORD n = 0;
        if (!ReadFile(h, data + *done, want > (1u << 30) ? (1u << 30) : (DWORD)want, &n, &at)) {
            DWORD error = GetLastError();
            return error == ERROR_HANDLE_EOF ? 0 : error;
        }
        if (!n) break;
        *done += n;
    }
    return 0;
}

Word fl_fs_read_tail(Word fd, Word count) {
    if (count < 0) return result(ERROR_INVALID_PARAMETER, 0);
    LARGE_INTEGER size;
    if (!GetFileSizeEx(handle(fd), &size)) return result(GetLastError(), 0);
    if (count > size.QuadPart) count = size.QuadPart;
    FlBuffer data = {0};
    if (count && !fl_buffer_grow(&data, (uint64_t)count)) return result(ERROR_NOT_ENOUGH_MEMORY, 0);
    uint64_t done = 0;
    DWORD error = count ? read_at(handle(fd), data.data, (uint64_t)count, (uint64_t)(size.QuadPart - count), &done) : 0;
    if (error) {
        free(data.storage);
        return result(error, 0);
    }
    data.len = done;
    return result(0, fl_buffer_finish(&data));
}

Word fl_fs_write_fd(Word fd, Word data) {
    DWORD error = write_all(handle(fd), data);
    fl_drop(data);
    return result(error, 0);
}

Word fl_fs_lock_exclusive(Word fd) {
    HANDLE h = handle(fd);
    OVERLAPPED at = {0};
    // Lock every byte, including past the end, like a whole-file flock(2).
    if (!LockFileEx(h, LOCKFILE_EXCLUSIVE_LOCK, 0, MAXDWORD, MAXDWORD, &at)) return result(GetLastError(), 0);
    AcquireSRWLockExclusive(&locks_guard);
    for (int i = 0; i < 16; i++) {
        if (!locks[i]) {
            locks[i] = h;
            break;
        }
    }
    ReleaseSRWLockExclusive(&locks_guard);
    return result(0, 0);
}

// Open the file once, compare its prefix through that handle and delete
// the same file through it. Unlike unlinkat(2), the name cannot be swapped
// for another file between the check and the deletion.
static DWORD remove_matching(Word parent, Word name, const char *prefix, size_t len) {
    wchar_t *full;
    DWORD error = resolve(parent, name, &full);
    if (error) return error;
    HANDLE h = open_file(full, GENERIC_READ | DELETE, OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT);
    free(full);
    if (h == INVALID_HANDLE_VALUE) {
        error = GetLastError();
        return error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND ? 0 : error;
    }
    BY_HANDLE_FILE_INFORMATION info;
    int link;
    error = handle_info(h, &info, &link);
    uint64_t size = ((uint64_t)info.nFileSizeHigh << 32) | info.nFileSizeLow;
    if (!error && !link && !(info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) && (len || !size)) {
        char block[4096];
        size_t i = 0;
        while (!error && i < len) {
            uint64_t n;
            error = read_at(h, block, len - i < sizeof block ? len - i : sizeof block, i, &n);
            if (error || !n || memcmp(block, prefix + i, (size_t)n)) break;
            i += (size_t)n;
        }
        if (!error && i == len) {
            FILE_DISPOSITION_INFO dispose = {TRUE};
            if (!SetFileInformationByHandle(h, FileDispositionInfo, &dispose, sizeof dispose)) error = GetLastError();
        }
    }
    CloseHandle(h);
    return error;
}

Word fl_fs_remove_matching(Word parent, Word name, Word prefix) {
    DWORD error = child_name(name);
    if (!error) error = remove_matching(parent, name, fl_bytes(prefix), fl_length(prefix));
    fl_drop(name);
    fl_drop(prefix);
    return result(error, 0);
}

Word fl_fs_remove_empty_at(Word parent, Word name) {
    DWORD error = child_name(name);
    wchar_t *full = NULL;
    if (!error) error = resolve(parent, name, &full);
    if (!error && !RemoveDirectoryW(full)) {
        error = GetLastError();
        if (error == ERROR_DIR_NOT_EMPTY || error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND) error = 0;
    }
    free(full);
    fl_drop(name);
    return result(error, 0);
}
