#!/usr/bin/env bash
# needs:
set -eu
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/written-admission

mkdir "$work"
cd "$work"
# A program of Kova alone links with no C compiler on Linux; macOS links every program through its `cc`.
[[ $(uname -s) != Linux ]] || export CC=/dev/null
for source in "$here/written_admission"/*.kova; do
    name=${source##*/}
    name=${name%.kova}
    mkdir -p src
    cp "$source" "src/$name.kova"
    for tier in dev release; do
        flags=(); [[ $tier == dev ]] || flags+=(--release)
        "$kova" build --out-dir=. --internal-checked-heap ${flags[@]+"${flags[@]}"} "src/$name.kova"
        "./$name"
    done
done
