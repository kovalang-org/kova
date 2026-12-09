#!/usr/bin/env bash
# needs: diff
set -e
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/recursive-walk-hooks

mkdir -p "$work/pkg" "$work/bin"
cp "$here/recursive_walk_hooks.kova" "$work/pkg/main.kova"
cd "$work/bin"
# A program of Kova alone links with no C compiler on Linux; macOS links every program through its `cc`.
[[ $(uname -s) != Linux ]] || export CC=/dev/null
derived="Chain.Link{ next: Chain.Link{ next: Chain.Link{ next: Chain.End{ hook: Hook{ marker: 0 } }, hook: Hook{ marker: 0 } }, hook: Hook{ marker: 0 } }, hook: Hook{ marker: 0 } }"
for tier in dev release; do
    flags=(); [[ $tier == dev ]] || flags+=(--release)
    "$kova" build --out-dir=. --internal-checked-heap ${flags[@]+"${flags[@]}"} "$work/pkg/main.kova"
    (ulimit -s 512; ./main) > normal
    diff -u <(printf "custom %s %s\n" "$derived" "$derived") normal
    rc=0
    { (ulimit -s 512; exec ./main clone) > panic.out 2> panic.err || rc=$?; } 2>/dev/null
    [[ $rc == 134 && ! -s panic.out ]]
    grep -Fx "panic: inner hook cloned first at main.kova:12:9" panic.err
done
