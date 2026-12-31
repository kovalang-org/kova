#!/usr/bin/env bash
# needs: clang
# Use the private linker output name with the object cache unavailable.
set -euo pipefail
kova=$1
work=$3/c-linked-program-names
export XDG_CACHE_HOME=$work/cache
mkdir -p "$XDG_CACHE_HOME/kova" "$work/src"
: >"$XDG_CACHE_HOME/kova/obj"
for name in program main; do
    printf 'fn main() {}\n' >"$work/src/$name.kova"
    "$kova" run --release --sanitize "$work/src/$name.kova"
    "$kova" run --release --sanitize "$work/src/$name.kova"
done
