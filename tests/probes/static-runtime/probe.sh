#!/usr/bin/env bash
# requires: zig
# needs: python3 readelf
# linux-only: runs what the static musl bundle (`kova-runtime/<arch>-linux-musl`) links, or the hosted runtime `.so`: Linux's alone
# c-check: tasks.c
# c-check: tasks.c -DCHILD_PANIC=1
# variants: exit42 tasks child_panic floats numeric_dns process
set -euo pipefail
here=$(dirname "$(realpath "$0")")
musl=$(uname -m)-linux-musl
bundle=${1%/*}/kova-runtime/$musl
zig=$2
name=$4
source=$name
flags=(-ffunction-sections -fdata-sections -funique-internal-linkage-names)
if [[ $name == child_panic ]]; then
    source=tasks
    flags+=(-DCHILD_PANIC=1)
fi
# Give private header definitions distinct names so assembly aliases bind to the archive entries.
# Use the pinned musl target and link explicitly with LLD; no driver inserts inputs.
"$zig" build-obj -target "$musl" -mcpu baseline -O ReleaseFast -lc -fno-PIC -fstrip \
    --cache-dir "$3/cache" -I "$here/../../../lib" -cflags "${flags[@]}" -- "$here/$source.c" -femit-bin=standin.o

link_check() {
    local exe=$1 mode=$2
    local gc=(--gc-sections) scope=() end_scope=()
    if [[ $exe == closure-* ]]; then
        gc=()
        scope=(--whole-archive)
        end_scope=(--no-whole-archive)
    fi
    "$zig" ld.lld -static -nostdlib --strip-debug ${gc[@]+"${gc[@]}"} -o "$exe" --why-extract="$exe.extract.tsv" \
        "$bundle/crt1.o" standin.o ${scope[@]+"${scope[@]}"} "$bundle/libkova-runtime-$mode.a" "$bundle/libkova-std.a" \
        ${end_scope[@]+"${end_scope[@]}"} "$bundle/libkova-heap.a" "$bundle/libc.a" "$bundle/libzigc.a" "$bundle/libcompiler_rt.a"
    python3 -B "$here/check.py" "$exe" "$exe.extract.tsv"
}

link_check "$name" dev
if [[ $name != child_panic ]]; then link_check "$name-release" release; fi
if [[ $name == exit42 ]]; then
    # Without section GC, even unused runtime and std entries must resolve.
    link_check closure-dev dev
    link_check closure-release release
fi
