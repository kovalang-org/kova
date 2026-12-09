#!/usr/bin/env bash
# needs: clang
# linux-only: Linux's epoll I/O backend and its fixtures (`sys/epoll.h`, `/proc`, GNU ld's `--wrap`)
set -euo pipefail
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3
cp -r "$here/blocks" "$work/"
for tier in dev release; do
    flags=(); [[ $tier == dev ]] || flags+=(--release)
    # Under epoll all six blocking calls hop to a helper thread.
    (cd "$work" && CC=clang "$kova" build --out-dir=. ${flags[@]+"${flags[@]}"} "$work/blocks")
    "$work/iterator_c_blocks" 2>"$work/blocks.err"
    grep -Fx 'hopped 6' "$work/blocks.err"
done
