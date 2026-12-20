#!/usr/bin/env bash
# requires: linux:zig kova-threads
# needs: clang diff
set -euo pipefail
kova=$1 zig=$2 scratch=$3/overaligned
here=$(dirname "$(realpath "$0")")
fixture="$here/../../cases/c-abi/c_overaligned"
# Sanitized code and what the static musl bundle links run on Linux alone: macOS runs the checking heap's row alone.
linux=; [[ $(uname -s) != Linux ]] || linux=1
routes=(checked); [[ -z $linux ]] || routes+=(sanitized)
export CC=clang
mkdir -p "$scratch/panic/src"
cp "$fixture/"{c.h,wide.c,kova.toml} "$scratch/panic"
cp "$here/overaligned_panic.kova" "$scratch/panic/src/main.kova"
if [[ -n $linux ]]; then
    musl=$(uname -m)-linux-musl
    bundle="$(dirname "$kova")/kova-runtime/$musl"
    # zig cc -O2 defines NDEBUG: keep the asserts, they are the checks.
    "$zig" cc -target "$musl" -O2 -UNDEBUG -c "$here/overaligned_heap.c" -o "$scratch/heap.o"
fi
for tier in dev release; do
    flags=(); [[ $tier == dev ]] || flags+=(--release)
    for route in "${routes[@]}"; do
        mode=(--internal-checked-heap)
        [[ $route == checked ]] || mode=(--sanitize)
        rc=0
        "${kova%/*}/kova-threads" run ${flags[@]+"${flags[@]}"} "${mode[@]}" "$scratch/panic" >"$scratch/$route.out" 2>&1 || rc=$?
        cat "$scratch/$route.out"
        [[ $rc == 134 ]]
    done
    grep -Fx 'panic: wide stack panic at src/main.kova:8:9' "$scratch/checked.out"
    if [[ $tier == dev ]]; then
        grep -F 'in aligned_leaf src/main.kova:8:9' "$scratch/checked.out"
        grep -F 'in through_wide src/main.kova:13:5' "$scratch/checked.out"
        grep -F 'in main         src/main.kova:17:5' "$scratch/checked.out"
    fi
    [[ -n $linux ]] || continue
    diff -u <(grep -E '^(panic:|  in )' "$scratch/sanitized.out") <(grep -E '^(panic:|  in )' "$scratch/checked.out")
    # Match the two writer routes, including the Zig backing heap for checking.
    for route in plain checked; do
        heap=(); args=()
        if [[ $route == plain ]]; then heap=("$bundle/libkova-heap.a"); else args=(checked); fi
        "$zig" ld.lld -static -nostdlib --gc-sections -o "$scratch/heap" "$bundle/crt1.o" "$scratch/heap.o" \
            "$bundle/libkova-runtime-$tier.a" "$bundle/libkova-std.a" ${heap[@]+"${heap[@]}"} \
            "$bundle/libc.a" "$bundle/libzigc.a" "$bundle/libcompiler_rt.a"
        "$scratch/heap" 0 ${args[@]+"${args[@]}"}
    done
done
