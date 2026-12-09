#!/usr/bin/env bash
# needs: objdump
# x86-64-only: x86-64's square root instructions (`sqrtss`, `sqrtsd`)
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
cp "$here/root.kova" root.kova
for tier in dev release; do
    flags=()
    [[ $tier == dev ]] || flags+=(--release)
    "$kova" build --out-dir=. --internal-symbols ${flags[@]+"${flags[@]}"} root.kova
    ./root a b c
    objdump -d --disassemble=app::main root > main.asm
    for op in sqrtss sqrtsd; do
        if ! grep -Eq "[[:space:]]$op[[:space:]]" main.asm; then
            echo "$tier: app::main is missing $op" >&2
            exit 1
        fi
    done
    if grep -Eq '[[:space:]](callq?|jmpq?)[[:space:]].*<[^>]*sqrt' main.asm; then
        echo "$tier: a direct square root still calls a helper" >&2
        exit 1
    fi
done
