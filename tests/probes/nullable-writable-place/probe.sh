#!/usr/bin/env bash
# needs:
set -e
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/nullable-writable-place

mkdir -p "$work/src" "$work/out"
cp "$here/../../cases/memory/dev_nullable_writable_place/main.kova" "$work/src/main.kova"
cd "$work/out"
# A program of Kova alone links with no C compiler on Linux; macOS links every program through its `cc`.
[[ $(uname -s) != Linux ]] || export CC=/dev/null
for mode in dev release; do
    flags=(--internal-checked-heap)
    [[ $mode == dev ]] || flags+=(--release)
    "$kova" build --out-dir=. "${flags[@]}" "$work/src/main.kova"
    ./main
done
