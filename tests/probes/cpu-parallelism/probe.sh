#!/usr/bin/env bash
# needs: taskset python3
# linux-only: Linux's kernel or C library: `taskset` and CPU affinity
# c-check: library.c -DKOVA_LIBRARY=1
set -euo pipefail
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/src/cpu-parallelism
mkdir -p "$work"
cp "$here/main.kova" "$work/"

# Use CPU 0 when allowed, or the first CPU of the inherited mask in a cpuset.
mask=$(python3 -c 'import os; mask = os.sched_getaffinity(0); print(len(mask), min(mask))')
read -r expected first <<< "$mask"
for tier in dev release; do
    flags=()
    [[ $tier != release ]] || flags+=(--release)
    (cd "$3"; CC=/bin/false "$kova" build --out-dir=. ${flags[@]+"${flags[@]}"} "$work/main.kova")
    binary=$3/main
    count=$("$binary")
    narrowed=$(taskset -c "$first" "$binary")
    echo "$tier: inherited mask -> $count (expected $expected); taskset -c $first -> $narrowed (expected 1)"
    [[ $count == "$expected" && $narrowed == 1 ]]
done

# Q229 does not give export fn real Io yet. Test the library runtime scope directly.
read -r -a cc <<< "${CC:-cc}"
"${cc[@]}" -UNDEBUG -DKOVA_LIBRARY=1 -O2 -ffunction-sections -fdata-sections -Wl,--gc-sections -pthread \
    -I "$here/../../../lib" "$here/library.c" -o library
./library "$expected" "$first"
