#!/bin/sh
# Run from the source root. The destination is the root beside front and src/.
# Clang passes -r to ld to combine the same inputs as link.fl without adding
# startup code or libc. The final executable still gets those from its host.
set -eu
dir=${1:-.}/build
mkdir -p "$dir"
trap 'rm -f "$tmp"' EXIT
runtime() {
    name=$1
    shift
    tmp=$(mktemp "$dir/.front-runtime.XXXXXX")
    clang -O2 -pthread -fPIC -ffunction-sections -fdata-sections -Isrc -nostdlib -r -o "$tmp" compiler/support.c \
        src/runtime.c src/bytes.c src/bit_array.c src/string.c src/fs_posix.c src/path.c src/process_posix.c \
        src/batch.c src/pool.c src/task_map.c src/task_scope.c src/reactor.c src/timer_service.c \
        src/task_race.c src/blocking_pool.c src/channel.c src/actor.c src/native_owner.c src/supervisor.c "$@"
    chmod 644 "$tmp"
    mv -f "$tmp" "$dir/$name.o"
}
runtime front-runtime
runtime front-library -DFLINT_NO_MAIN src/host.c
