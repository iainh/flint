# Windows counterpart of the Makefile. Run flint build --lib --header first;
# it leaves build/clock.dll, build/clock.dll.lib and build/clock.h.
# Then build/host.exe prints hours=9,17,17 destroyed=3. CC defaults to
# clang; CPPFLAGS and LDFLAGS locate SQLite (for example from vcpkg), and
# sqlite3.dll must be on PATH when the host runs.
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot
$cc = if ($env:CC) { $env:CC } else { 'clang' }
$flags = { param($name) ([Environment]::GetEnvironmentVariable($name) -split '\s+') | Where-Object { $_ } }
foreach ($file in 'build/clock.h', 'build/clock.dll', 'build/clock.dll.lib') {
    if (-not (Test-Path $file)) { throw "$file is missing: run flint build --lib --header first" }
}
& $cc --target=x86_64-pc-windows-msvc -std=c11 (& $flags CPPFLAGS) (& $flags CFLAGS) -Ibuild host.c `
    build/clock.dll.lib (& $flags LDFLAGS) -lsqlite3 -o build/host.exe
if ($LASTEXITCODE) { exit $LASTEXITCODE }
