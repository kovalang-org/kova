#!/usr/bin/env bash
# needs:
set -e
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/ptr-read-bytes

mkdir "$work"
# ASan aborts in its allocator before Kova can report this deliberate OOM.
cp "$here/ptr_read_bytes_oom.kova" "$work/main.kova"
for mode in dev release; do
    flags=(); [[ $mode == dev ]] || flags+=(--release)
    for heap in normal checking; do
        heap_flags=(); [[ $heap == normal ]] || heap_flags+=(--internal-checked-heap)
        status=0
        CC=/dev/null "$kova" run ${flags[@]+"${flags[@]}"} ${heap_flags[@]+"${heap_flags[@]}"} "$work/main.kova" > "$work/oom.out" 2> "$work/oom.err" || status=$?
        [[ $status == 134 && ! -s "$work/oom.out" ]]
        grep -Fx "panic: out of memory at main.kova:6:26" "$work/oom.err"
    done
done
