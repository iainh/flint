# Native Windows 10 and 11 support

**Proposal.** Support native Windows 10 and 11 on `x86_64-windows-msvc` exclusively through the self-hosted Flint compiler (`front`, shipped as `flint.exe` on Windows). Because [compiler/src/llvm.fl](../compiler/src/llvm.fl) already emits target-neutral LLVM IR, Windows needs neither a Zig toolchain nor a COFF/Win64 port of the Zig compiler. The work reduces to a thin Win32 platform layer under the shared C runtime, five small updates in `compiler/src/` and native Clang plus `lld-link` orchestration across three phases.

| Phase | What becomes possible | Release check |
| --- | --- | --- |
| 1. C runtime PAL and stage 1 bootstrap | Cross-emit `front.ll` on Linux, build `flint.exe` on Windows with Clang and run `new`, `check`, `fmt`, `clean`, `build` and `run`. | Bootstrap stage 2 and stage 3 natively on Windows and run `receipt`, `batch` and `directory`. |
| 2. LSP, editors and `watch` | Run `flint lsp` and `flint watch` natively on Windows with VS Code and Zed. | Pass `tests/lsp.py` and live hover, diagnostics and rename in VS Code on Windows. |
| 3. DLL exports, Winsock2 networking and packaging | Export Windows DLLs for C hosts, run `flint/lookup` over Winsock2 and publish a Windows CI gate. | Run `clock`, `lookup`, `tiles`, `tests/bootstrap.py` and `flint-llvm.exe` on `windows-latest`. |

## Why self-hosted only on Windows

1. Supporting only `front` eliminates the largest porting surface: no COFF64 object writer (`src/coff.zig`), no Win64 calling convention port in [src/native.zig](../src/native.zig) (`rcx`/`rdx`/`r8`/`r9`, 32-byte shadow space, `__chkstk`, `.pdata`/`.xdata`), and no Windows port of roughly 15 Zig host files (`target.zig`, `compiler.zig`, `exports.zig`, `cimport.zig`, `clean.zig`, `lsp.zig`, `lsp_wire.zig` and `build.zig`).
2. Windows needs zero Zig dependency. [compiler/src/llvm.fl](../compiler/src/llvm.fl) emits platform-neutral LLVM IR with no `target triple`. A single Linux build emits `front.ll`; Windows compiles `front.ll` and the C runtime once with `clang --target=x86_64-pc-windows-msvc -O2` to produce stage 1 `flint.exe`, which then rebuilds itself natively for stages 2 and 3.
3. Full command and language parity already exists in `front` (`new`, `init`, `fmt`, `check`, `build`, `run`, `clean`, `watch`, `editor`, `lsp`, `interpret`, `core`, `owned`, `--lib --header`, C imports, task scopes, fallible task maps and per-function LLVM caching). In [bench/bootstrap.md](../bench/bootstrap.md), `front` builds itself faster than the Zig compiler (6.95 s versus 8.94 s) with lower peak memory (147 MiB versus 188 MiB), smaller executables (1.32 MiB versus 1.94 MiB) and lower warm editor latency.
4. Targeting `x86_64-windows-msvc` with Clang, `lld-link` and the Windows SDK gives native MSVC ABI compatibility, so Flint projects link directly against MSVC-built C libraries (`sqlite3`, `raylib`, vcpkg packages), host Flint DLLs in MSVC programs and emit CodeView/PDB debug info.

### Trade-offs accepted

- Dev and `watch` rebuilds go through Clang (or the optional static `flint-llvm.exe` emitter) plus `lld-link` rather than a direct machine-code fragment emitter, so small rebuilds take roughly 100–300 ms instead of sub-50 ms.
- Linux CI remains the differential oracle comparing the Zig compiler against `front`; Windows CI validates the C runtime, Win64 ABI, linking, examples, LSP and stage 2/3 bootstrap parity.
- Distribution is a small relocatable directory or zip (`flint.exe`, `src/`, `compiler/`, `build/front-runtime.lib`, `build/front-library.lib` and optional `flint-llvm.exe`) rather than a single binary with `@embedFile` assets.

## Phase 1: C runtime PAL, `front` host fixes and stage 1 bootstrap

### Keep portable C shared and isolate OS calls behind thin files

Six C runtime files are already portable C17 with no OS headers: [bit_array.c](../src/bit_array.c), [string.c](../src/string.c), [task_map.c](../src/task_map.c), [task_scope.c](../src/task_scope.c), [tiles.c](../examples/tiles/c/tiles.c) and [support.c](../compiler/support.c). Port the remaining runtime modules cleanly without scattering `#ifdef _WIN32` across POSIX code:

| Runtime unit | Linux dependency today | Windows implementation |
| --- | --- | --- |
| [runtime.c](../src/runtime.c), [batch.c](../src/batch.c) | `getrandom`, `flockfile`, `getline`, `open_memstream`, `dlopen(libm.so.6)`, `ssize_t` | `BCryptGenRandom` (`bcrypt.lib`); `_lock_file`/`_unlock_file`; shared portable `fl_getline`; format `fl_inspect` and `fl_echo` into `FlBuffer` (removing `open_memstream` on Linux too); move `<dlfcn.h>` and `<pthread.h>` inside `#ifdef __GLIBC__` (UCRT supplies `pow`/`exp`/`log`); use `ptrdiff_t`/`int64_t` |
| [runtime.c](../src/runtime.c) `main` | ANSI code-page `argv` and text-mode stdio (`\r\n` and `0x1A` translation) | Convert `GetCommandLineW` with `CommandLineToArgvW` to UTF-8 at startup and set `_O_BINARY` on `stdin` and `stdout` so binary and UTF-8 I/O match Linux byte for byte |
| [bytes.c](../src/bytes.c) | `fcntl(STDIN_FILENO, O_NONBLOCK)` for `wait = 0` | Drain buffered stdio bytes first, then check `PeekNamedPipe` before reading available bytes without blocking |
| [pool.c](../src/pool.c), [host.c](../src/host.c), [native_owner.c](../src/native_owner.c) | `pthread_*`, `sysconf`, `sched_getaffinity`, cgroup v2 in the original design | Use the internal [pal_thread.h](../src/pal_thread.h) mappings to `SRWLOCK`, `CONDITION_VARIABLE`, `INIT_ONCE`, `_beginthreadex`, `GetCurrentThreadId` and `GetActiveProcessorCount`, keeping all three C files shared; native owners now live in the runtime rather than the lookup example |
| [fs.c](../src/fs.c) | POSIX fd/`*at` calls, `flock`, `mkdtemp`, `/proc/self/exe`, `/proc/pid/fd` | Split into `src/fs_posix.c` and `src/fs_win.c` using UTF-16 Win32 APIs (`CreateFileW`, `FILE_FLAG_OPEN_REPARSE_POINT`, `GetFinalPathNameByHandleW`, `GetModuleFileNameW`, `FindFirstFileExW`, `LockFileEx`, `MoveFileExW` and `OVERLAPPED` reads), avoiding fixed `MAX_PATH` buffers |
| `path.c`, now [path.fl](../src/path.fl) | Unix `/` lexical rules only | Accept both `\` and `/` separators, drive roots (`C:\`, `C:/`) and UNC roots (`\\server\share`) on Windows while keeping Unix semantics on Linux |
| [process.c](../src/process.c) | `posix_spawnp`, `pipe2`, `poll`, `execv`, `clock_gettime`, `nanosleep` | Split into `src/process_posix.c` and `src/process_win.c` using `CreateProcessW`, Win32 command-line quoting, `PROC_THREAD_ATTRIBUTE_HANDLE_LIST`, a stderr reader thread to avoid pipe deadlocks, `QueryPerformanceCounter`, `Sleep`, `process.env` (`GetEnvironmentVariableW`) and spawn-then-`ExitProcess` for `fl_process_exec` |
| [sqlite_shim.c](../examples/directory/c/sqlite_shim.c), [sales sqlite_shim.c](../examples/sales/c/sqlite_shim.c) | `/tmp/flint-XXXXXX`, `mkstemp`, `unlink` | `GetTempPathW` + `CreateFileW(CREATE_NEW)` and `DeleteFileW` via UTF-16 (`sqlite3_open` already accepts UTF-8 on Windows) |

Clean up two Linux-only leaks in [fs.fl](../src/fs.fl) and error reporting:

- Map the `-100` (`AT_FDCWD`) sentinel internally to the working directory handle on Windows, and replace `fs.descriptor_path(fd)` (`"/proc/<pid>/fd/<fd>"`) in [projects.fl](../compiler/src/projects.fl) and [build_cache.fl](../compiler/src/build_cache.fl) with `fs.absolute_dir(fd)` or directory-scoped helpers (`fs.entries_at`, `process.run_in`).
- Return stable error names (`"FileNotFound"`) or match OS-independent error tags in [main.fl](../compiler/src/main.fl) (line 340) and [projects.fl](../compiler/src/projects.fl) (line 92) instead of matching glibc’s `"No such file or directory"` string.
- Return `"x86_64-windows-msvc"` from `fl_process_host_target()` on Windows x64. Keep `fs_win.c` appending `"/"` to directory names in `entries` / `entries_with_suffix` so [source.fl](../compiler/src/source.fl) and [fmt.fl](../compiler/src/fmt.fl) work unchanged.

### Port the four CLI and backend modules in `compiler/src/`

1. [link.fl](../compiler/src/link.fl): branch on `process.host_target()` to select Windows extensions (`.exe`, `.obj`, `.dll`, `.dll.lib`), Clang flags (`--target=x86_64-pc-windows-msvc`, `-fuse-ld=lld`, `-Wl,/OPT:REF`, `-lbcrypt`, omitting `-fPIC`, `-pie`, `-pthread` and `-Wl,--gc-sections`) and `front-runtime.lib`. Remove the `/bin/sh -c "command -v cc"` check (use `clang` directly on Windows) and handle NTFS image-delete locks during `rename` by moving a running `build/<name>.exe` to `build/.flint-old-<nonce>.exe` before placing the new executable. For `run`, close open handles before renaming, spawn the published binary while holding `build/.lock` so the OS maps this exact revision before any concurrent build can replace it, release the lock and wait for exit.
2. [cimport.fl](../compiler/src/cimport.fl): map `long` and `unsigned long` to `i32` and `u32` on Windows LLP64 (keeping `i64`/`u64` on Linux LP64), update `abi()` macro checks for `_WIN64` and `__SIZEOF_LONG__ 4`, replace `/usr/bin/env -0` with `process.env`, pass `"-"` with empty stdin to Clang instead of `"/dev/null"`, and strip trailing `__attribute__((cdecl))` / `__attribute__((stdcall))` before rejecting nested parentheses in function prototypes so Windows headers (`sqlite3.h`, `raylib.h`, Windows SDK) import cleanly.
3. [projects.fl](../compiler/src/projects.fl) and [main.fl](../compiler/src/main.fl): stop `inside_repo` when `path.dirname(dir) == dir` instead of `dir != "/"`, support Windows drive roots in `directories()` and `inferred()`, check PE (`"MZ"`) and COFF x86-64 (`0x64, 0x86`) magic alongside ELF in `clean`, clean `.exe`/`.obj`/`.dll`/`.lib`/`.pdb` outputs, and use `build/<name>.exe` for `run` and `watch` output checks.
4. [build_cache.fl](../compiler/src/build_cache.fl): return `Disabled` on Windows initially instead of shelling out to `/bin/sh`, `/usr/bin/stat` and `/usr/bin/sha256sum`. Keep `front-core` and `front-ir` caches working by moving file stamping into `flint/fs` once the baseline passes.

### Bootstrap without Zig

On Linux, run `front --llvm` in `compiler/` to produce `front.ll`. On Windows 10/11 (with LLVM/Clang and Windows SDK / VS Build Tools installed):

```powershell
# 1. Precompile the host runtime object (replaces compiler/build-runtime.sh on Windows)
clang --target=x86_64-pc-windows-msvc -O2 -ffunction-sections -fdata-sections -Isrc -c `
  compiler/support.c src/runtime.c src/bytes.c src/bit_array.c src/string.c `
  src/fs_win.c src/process_win.c src/batch.c src/pool.c src/task_map.c src/task_scope.c
llvm-lib /out:build/front-runtime.lib *.obj

# 2. Build stage 1 flint.exe from target-neutral front.ll
clang --target=x86_64-pc-windows-msvc -O2 -fuse-ld=lld -Wl,/OPT:REF `
  front.ll build/front-runtime.lib -lbcrypt -o flint.exe

# 3. Rebuild stage 2 and stage 3 natively with no Linux or Zig involvement
cd compiler
..\flint.exe --build
```

Because `lld-link` has no relocatable `-r` link for combining `.obj` files, package the precompiled host runtime on Windows as a static archive (`build/front-runtime.lib` and `build/front-library.lib` via `llvm-lib`). `lld-link` links only referenced archive members and COMDAT sections with `/OPT:REF`, matching Linux’s `-ffunction-sections -Wl,--gc-sections`.

**Release check:** Build stage 1 `flint.exe` from `front.ll` on Windows 10/11, self-build stages 2 and 3, verify normalized stage 2 and 3 LLVM output matches, and run `flint new`, `flint check`, `flint fmt`, `flint clean`, `flint build` and `flint run` on `receipt`, `batch` and `directory`, plus the C runtime unit tests (`runtime`, `bytes`, `string`, `fs`, `process`, `pool`, `task_map`, `task_scope`, `sqlite`).

## Phase 2: LSP, editors and `watch`

The VS Code ([extension.js](../editors/vscode/extension.js)) and Zed ([lib.rs](../editors/zed/src/lib.rs)) extensions already spawn `flint lsp` on `PATH` and work automatically when `front` is installed as `flint.exe`. Three targeted updates complete editor and watch support:

1. [editor_path.fl](../compiler/src/editor_path.fl): decode `file:///c%3A/proj/src/main.fl` and `file:///C:/proj/src/main.fl` to canonical forward-slash Windows paths (`C:/proj/src/main.fl`, normalizing drive-letter case so one workspace never registers twice), and encode Windows drive and UNC paths back to valid `file:///` URIs. Keeping forward slashes internally lets Win32 APIs in `fs_win.c` open paths directly while leaving `src/...` checks in `lsp.fl` unchanged.
2. [lsp.fl](../compiler/src/lsp.fl): stop `discover()` when `path.dirname(dir) == dir` instead of matching `"/"`, and compute relative offsets cleanly when `root` already ends with `"/"` (such as `"C:/"`). Non-blocking edit coalescing (`bytes.read_stdin_part(..., wait = False)`) works via Phase 1’s `PeekNamedPipe` support in `src/bytes.c`.
3. [main.fl](../compiler/src/main.fl): check `build/<name>.exe` (and `.dll`/`.dll.lib` for `--lib`) in `watch`’s missing-output check, and verify stale `.flint-old-*.exe` cleanup when rebuilding during a watch loop.

**Release check:** Run `tests/lsp.py` against `flint.exe` on Windows, exercise `flint watch` across broken and fixed saves, and verify live diagnostics, hover, go-to-definition, completion, formatting and cross-file rename in VS Code on Windows.

## Phase 3: DLL exports, Winsock2 networking and Windows CI

### Export Windows DLLs without `ld -r`

Replace the inline POSIX shell script (`mv -fT`, `ln -P`, `cmp -s`) and `ld -r` + `objcopy -L fl_*` pipeline in [link.fl](../compiler/src/link.fl) on Windows:

- Use `llvm-nm --undefined-only --just-symbol-name` on `build/front-library.lib` to feed [exports.fl](../compiler/src/exports.fl)’s reserved symbol check.
- Generate a `.def` export file listing only the user’s `@export(c, ...)` names and generated managed host functions (`<project>_runtime_*`, `<project>_context_drop`). COFF hides every other `fl_*` symbol by default, so no `objcopy` localization step is needed.
- Link `program.obj`, `adapters.obj` and `build/front-library.lib` with `lld-link /DLL /DEF:... /IMPLIB:build/<name>.dll.lib /OUT:build/<name>.dll`.
- Publish `build/<name>.dll`, `build/<name>.dll.lib` and `build/<name>.h` using direct `flint/fs` calls instead of `/bin/sh`.
- Add a Windows build recipe alongside [examples/clock/Makefile](../examples/clock/Makefile) so C hosts can build and run `clock` against `clock.dll` and `clock.dll.lib`.

### Port `examples/lookup` to Winsock2

The original plan moved raw `eventfd` writes out of the example's handwritten owner and driver and replaced `<endian.h>` conversions with portable shift helpers. The current [runtime reactor interface](../src/reactor.h) exposes `FL_IN`, `FL_OUT` and `fl_wake(FlSocket)`; the example keeps a matching [reactor.h](../examples/lookup/c/reactor.h). [Native owners](../src/native_owner.c) now belong to the runtime, while [lookup_shim.c](../examples/lookup/c/lookup_shim.c) owns the example's driver and uses the byte-order helpers in [platform.h](../examples/lookup/c/platform.h).

The Windows Winsock2 paths now live in the example's [loopback.c](../examples/lookup/c/loopback.c) and the shared runtime [reactor.c](../src/reactor.c), not an example-local reactor implementation (`ws2_32.lib`, initialized once via `InitOnceExecuteOnce` + `WSAStartup`): non-blocking sockets via `ioctlsocket(FIONBIO)` with `WSA_FLAG_NO_HANDLE_INHERIT`, and readiness polling via `select()` (with `FD_SETSIZE` raised to 512 before including `<winsock2.h>`) plus an internal loopback wake socket. Using `select()` avoids the pre-2004 Windows 10 `WSAPoll` failed-connect bug and requires no undocumented NT `AFD` ioctls. Keep these paths covered by the release check below.

### Speed up small builds and add Windows CI

- Update [compiler/emit.cpp](../compiler/emit.cpp) to call `_setmode(_fileno(stdout), _O_BINARY)` on `_WIN32` and use `LLVMRelocDefault` on Windows, so an optional `flint-llvm.exe` helper can bypass Clang driver startup for sub-4 MiB builds.
- Update [tests/](../tests) for `.exe` paths, PE/COFF assertions and Windows subprocess/signal behaviour.
- Add a `windows-latest` GitHub Actions job that fetches `front.ll` from the Linux build (or builds it), bootstraps stages 1–3 on Windows and runs the C runtime tests, `tests/bootstrap.py`, `tests/lsp.py`, `tests/gleam.py`, `clock`, `lookup` and `tiles`.

**Release check:** Run `examples/clock` (including DLL unload/reload and `SQLITE_ABORT` checks), `examples/lookup` (`ok=9 cancelled=1 live_statements=0`), `examples/tiles` and the `windows-latest` bootstrap and conformance suite green.

## Future work needs a concrete use case

- Add static `<name>.lib` symbol isolation for C hosts that link multiple Flint libraries simultaneously only when a concrete Windows host cannot use DLLs.
- Add Windows file-stamping and link caching in `build_cache.fl` (using `flint/fs` helpers rather than Unix coreutils) once baseline Windows build times are measured.
- Add `aarch64-windows-msvc` (Windows on ARM) once `x86_64-windows-msvc` is green on CI; `llvm.fl` is already architecture-neutral and only needs `arm64` runtime compilation and `fl_process_host_target()`.
- Revisit ThinLTO partition caching on `lld-link` (`/lldltocache:`) and completion-based IOCP (`CreateIoCompletionPort`) only when Windows link times or high-concurrency socket workloads justify them.
