#!/usr/bin/env bash
# needs:
set -e
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/iterator-written

mkdir -p "$work/input" "$work/output"
cp "$here/iterator_written.kova" "$work/input/main.kova"
cd "$work/output"
# A program of Kova alone links with no C compiler on Linux; macOS links every program through its `cc`.
[[ $(uname -s) != Linux ]] || export CC=/dev/null
for tier in dev release; do
    flags=(); [[ $tier == dev ]] || flags+=(--release)
    "$kova" build --out-dir=. --internal-checked-heap ${flags[@]+"${flags[@]}"} ../input/main.kova
    ./main
    rm ./main
done
