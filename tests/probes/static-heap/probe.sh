#!/usr/bin/env bash
# requires: kova-threads
# needs: nm
# linux-only: runs what the static musl bundle (`kova-runtime/<arch>-linux-musl`) links, or the hosted runtime `.so`: Linux's alone
set -euo pipefail
kova=$1
bundle=$(dirname "$kova")/kova-runtime/$(uname -m)-linux-musl
here=$(dirname "$(realpath "$0")")

# If the Zig pin changes, do not accidentally link two allocation families.
# Require a strong definition of each fallback symbol in the override, and
# no independent allocator supplied by the (unmodified) musl archive.
family='^(malloc|calloc|realloc|reallocarray|free|aligned_alloc|posix_memalign|memalign|valloc|malloc_usable_size)$'
nm -g --defined-only "$bundle/libkova-heap.a" | awk -v f="$family" '$NF ~ f && $(NF-1) == "T" {n++} END {exit n != 10}'
nm -g --defined-only "$bundle/libzigc.a" | awk -v f="$family" '$NF ~ f && $(NF-1) != "W" {bad=1} END {exit bad}'
nm -g --defined-only "$bundle/libc.a" 2>"$3/libc.nm.log" | awk -v f="$family" '$NF ~ f {bad=1} END {exit bad}'

# Reuse a program with real argument processing and allocations.
mkdir "$3/src"
cp -R "$here/../../cases/effects/process_self" "$3/src/heap-program"
cd "$3"
export CC=/bin/false
unset MIMALLOC_VERBOSE
for tier in dev release; do
    flags=(); [[ $tier == dev ]] || flags+=(--release)
    "${kova%/*}/kova-threads" build --out-dir=. ${flags[@]+"${flags[@]}"} src/heap-program
    MIMALLOC_VERBOSE=1 ./process_self env >plain.out 2>plain.err
    grep -Fq 'mimalloc: v2.2.7 (built on Jan  1 1970, 00:00:00)' plain.err
    # The native linker must also retain and run the allocator's exit hook.
    grep -Fq 'mimalloc: process done:' plain.err
    "${kova%/*}/kova-threads" build --out-dir=. ${flags[@]+"${flags[@]}"} --internal-checked-heap src/heap-program
    MIMALLOC_VERBOSE=1 ./process_self env >checked.out 2>checked.err
    cmp plain.out checked.out
    test ! -s checked.err
    echo "static heap $tier: mimalloc plain, Zig backing checked"
done
