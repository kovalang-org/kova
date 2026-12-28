#!/usr/bin/env bash
# needs: cc:cc
# linux-only: signal contexts
# x86-64-only: single steps by the trap flag
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
cp -r "$here" once
# `ptr::read` copies once: whatever is read from the copy later, and whatever C's memory holds by then, the copy agrees
# with itself.
"$kova" build --out-dir=dev once
"$kova" build --release --out-dir=release once
for mode in dev release; do
    "./$mode/once" > "$mode.txt"
    [[ $(wc -l < "$mode.txt") == 30 ]]
    if grep -v ' changed=0$' "$mode.txt" >&2; then
        echo "$mode: a value read once from C's memory changed" >&2
        exit 1
    fi
done
