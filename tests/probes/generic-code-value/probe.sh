#!/usr/bin/env bash
# needs:
set -e
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/generic-code-value

mkdir "$work"
cp "$here/../../cases/generics/dev_generic_function_value/main.kova" "$work/main.kova"
cd "$work"
# A program of Kova alone links with no C compiler on Linux; macOS links every program through its `cc`.
[[ $(uname -s) != Linux ]] || export CC=/dev/null
for mode in dev release; do
    flags=(); [[ $mode == dev ]] || flags+=(--release)
    "$kova" build --out-dir=. ${flags[@]+"${flags[@]}"} main.kova
    status=0
    ./main || status=$?
    [[ $status == 42 ]]
done
