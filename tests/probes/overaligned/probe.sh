#!/usr/bin/env bash
# requires: kova-threads
# needs: clang diff
set -euo pipefail
kova=$1 scratch=$3/overaligned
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
    # Match the installed runtime's baseline and header order without host search paths.
    arch=$(uname -m)
    target=$arch-linux-musl
    support=$(dirname "$kova")/kova-runtime
    bundle=$support/$target
    case $arch in
        x86_64) baseline=(-march=x86-64); linux_headers=x86-linux-any ;;
        aarch64) baseline=(-march=armv8-a -mno-outline-atomics); linux_headers=aarch64-linux-any ;;
        *) echo "unsupported musl target: $target" >&2; exit 1 ;;
    esac
    resource=$(clang --no-default-config -print-resource-dir)
    cc=(env -i PATH="$PATH" clang --no-default-config --target="$target" "${baseline[@]}"
        -fno-pic -fno-pie -ffunction-sections -fdata-sections -UNDEBUG -nostdinc -isystem "$resource/include")
    for dir in "$target" generic-musl "$linux_headers" any-linux-any; do
        cc+=(-isystem "$support/include/$dir")
    done
    "${cc[@]}" -O2 -c "$here/overaligned_heap.c" -o "$scratch/heap.o"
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
        ld.lld -static -nostdlib --gc-sections -o "$scratch/heap" "$bundle/crt1.o" "$scratch/heap.o" \
            "$bundle/libkova-runtime-$tier.a" "$bundle/libkova-std.a" ${heap[@]+"${heap[@]}"} \
            "$bundle/libc.a" "$bundle/libzigc.a" "$bundle/libcompiler_rt.a"
        "$scratch/heap" 0 ${args[@]+"${args[@]}"}
    done
done
