#!/usr/bin/env bash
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
"${cc[@]}" -O2 -Wall -Wextra -Werror -fno-builtin-malloc -fno-builtin-free -c "$here/heap_kept.c" -o "$scratch/probe.o"
# build.zig's bundleHeap defines, with mimalloc's own checks on.
"${cc[@]}" -O1 -ftls-model=local-exec -w -I "$vendor/include" -DMI_MALLOC_OVERRIDE -UNDEBUG -DMI_DEBUG=3 \
    -c "$vendor/src/static.c" -o "$scratch/heap-debug.o"
link() {
    "$zig" ld.lld -static -nostdlib --gc-sections -o "$scratch/$1" "$bundle/crt1.o" "$scratch/probe.o" "$2" \
        "$bundle/libc.a" "$bundle/libzigc.a" "$bundle/libcompiler_rt.a"
}
link shipped "$bundle/libkova-heap.a"
link debug "$scratch/heap-debug.o"
for mode in churn remote exit trees; do
    "$scratch/shipped" "$mode"
    "$scratch/debug" "$mode" small
done
"$scratch/shipped" trees-nothp
echo "static heap kept: shipped and MI_DEBUG=3"
