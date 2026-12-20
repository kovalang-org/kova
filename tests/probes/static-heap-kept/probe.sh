#!/usr/bin/env bash
# requires: zig
# linux-only: runs what the static musl bundle (`kova-runtime/<arch>-linux-musl`) links, or the hosted runtime `.so`: Linux's alone
# The bundled heap's Kova patch (vendor/mimalloc/README.kova.md): churn, cross-thread free, thread exit
# and the trees placement (with the host's huge pages and with THP off), against the shipped archive and
# against the same vendored tree built with MI_DEBUG=3 (its internal assertions abort on a broken
# invariant). Rerun on every mimalloc bump.
set -euo pipefail
zig=$2 scratch=$3
here=$(dirname "$(realpath "$0")")
vendor=$here/../../../vendor/mimalloc
musl=$(uname -m)-linux-musl
bundle=$(dirname "$1")/kova-runtime/$musl
unset "${!MIMALLOC_@}"
cc=("$zig" cc -target "$musl" -mcpu=baseline -fno-pic -fno-pie)
for probe in heap_kept heap_start; do
    "${cc[@]}" -O2 -Wall -Wextra -Werror -fno-builtin -c "$here/$probe.c" -o "$scratch/$probe.o"
done
# build.zig's heapArchive defines, with mimalloc's own checks on.
"${cc[@]}" -O1 -ftls-model=local-exec -w -I "$vendor/include" -DMI_MALLOC_OVERRIDE -DMI_KOVA_LAZY_INIT \
    -UNDEBUG -DMI_DEBUG=3 -c "$vendor/src/static.c" -o "$scratch/heap-debug.o"
link() {
    "$zig" ld.lld -static -nostdlib --gc-sections -o "$scratch/$1" "$bundle/crt1.o" "$scratch/$2.o" "$3" \
        "$bundle/libc.a" "$bundle/libzigc.a" "$bundle/libcompiler_rt.a"
}
link shipped heap_kept "$bundle/libkova-heap.a"
link debug heap_kept "$scratch/heap-debug.o"
link startup heap_start "$bundle/libkova-heap.a"
link startup-debug heap_start "$scratch/heap-debug.o"
for exe in startup startup-debug; do
    err=$scratch/$exe.err
    MIMALLOC_VERBOSE=1 "$scratch/$exe" 2> "$err"
    [[ ! -s $err ]]
    MIMALLOC_VERBOSE=1 KOVA_HEAP_CONSTRUCTOR=1 "$scratch/$exe" 2> "$err"
    [[ $(grep -c 'mimalloc: process init:' "$err") == 1 ]]
    MIMALLOC_VERBOSE=1 "$scratch/$exe" fork 2> "$err"
    [[ $(grep -c 'mimalloc: process init:' "$err") == 2 ]]
    for mode in realloc aligned keys; do
        MIMALLOC_VERBOSE=1 "$scratch/$exe" "$mode" 2> "$err"
        [[ $(grep -c 'mimalloc: process init:' "$err") == 1 ]]
    done
    MIMALLOC_SHOW_ERRORS=1 MIMALLOC_PURGE_DELAY=invalid timeout 5 "$scratch/$exe" stderr 2> "$err"
    grep -q "mimalloc_purge_delay has an invalid value" "$err"
done
for mode in churn remote exit trees; do
    "$scratch/shipped" "$mode"
    "$scratch/debug" "$mode" small
done
"$scratch/shipped" trees-nothp
echo "static heap kept: shipped and MI_DEBUG=3"
