#!/bin/sh
# Run from the source root. The destination is the root beside front and src/.
# Clang passes -r to ld to combine the same inputs as link.fl without adding
# startup code or libc. The final executable still gets those from its host.
set -eu
dir=${1:-.}/build
mkdir -p "$dir"
tmp=$(mktemp "$dir/.front-runtime.XXXXXX")
trap 'rm -f "$tmp"' EXIT
clang -O2 -pthread -fPIC -ffunction-sections -fdata-sections -Isrc -nostdlib -r -o "$tmp" compiler/support.c \
    src/runtime.c src/bytes.c src/bit_array.c src/string.c src/fs.c src/path.c src/process.c \
    src/batch.c src/pool.c src/task_map.c
chmod 644 "$tmp"
mv -f "$tmp" "$dir/front-runtime.o"
