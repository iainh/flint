# Windows counterpart of build-runtime.sh. Run from the source root with
# LLVM (clang, llvm-lib) and the Windows SDK or Visual Studio Build Tools.
# lld-link has no relocatable -r link, so each runtime is an llvm-lib
# archive. /OPT:REF in the final link drops unreferenced members and
# COMDAT sections, as --gc-sections does on Linux.
#
#   pwsh compiler/build-runtime.ps1 [destination]
#
# Rerun after changing the runtime, its headers or compiler/support.c.
param([string]$Root = ".")
$ErrorActionPreference = "Stop"
$dir = Join-Path $Root "build"
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$sources = @("compiler/support.c", "src/runtime.c", "src/bytes.c", "src/bit_array.c", "src/string.c",
    "src/fs_win.c", "src/path.c", "src/process_win.c", "src/batch.c", "src/pool.c", "src/task_map.c",
    "src/task_scope.c", "src/actor.c", "src/native_owner.c", "src/supervisor.c", "src/channel.c", "src/reactor.c", "src/timer_service.c", "src/task_race.c", "src/blocking_pool.c")

function Build-Runtime([string]$name, [string[]]$extra, [string[]]$files) {
    $stage = Join-Path $dir ".$name-objects"
    Remove-Item -Recurse -Force -ErrorAction SilentlyContinue $stage
    New-Item -ItemType Directory -Path $stage | Out-Null
    $objects = @()
    $i = 0
    foreach ($file in $files) {
        $object = Join-Path $stage "$i.obj"
        & clang --target=x86_64-pc-windows-msvc -O2 -ffunction-sections -fdata-sections -Isrc @extra -c $file -o $object
        if ($LASTEXITCODE) { throw "clang failed on $file" }
        $objects += $object
        $i++
    }
    # Publish with one rename, so a concurrent build never links a partial archive.
    $tmp = Join-Path $dir ".$name.lib.tmp"
    & llvm-lib "/out:$tmp" @objects
    if ($LASTEXITCODE) { throw "llvm-lib failed for $name" }
    Move-Item -Force $tmp (Join-Path $dir "$name.lib")
    Remove-Item -Recurse -Force $stage
}

Build-Runtime "front-runtime" @() $sources
Build-Runtime "front-library" @("-DFLINT_NO_MAIN") ($sources + "src/host.c")
