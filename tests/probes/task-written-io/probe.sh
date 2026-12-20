#!/usr/bin/env bash
# requires: kova-threads
# needs:
# The case also covers hosted runs and the written-static lane. Pin
# strict written startup here, where a successful hosted run is not enough.
set -eu
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/written-io-taskgroup

mkdir -p "$work/src/written-cancel"
cp "$here/written_io_task_cancel.kova" "$work/src/written-cancel/written-cancel.kova"
cp -r "$here/../../cases/tooling/dev_taskgroup_limit_io_program" "$work/src/"
cd "$work"
# A program of Kova alone links with no C compiler on Linux; macOS links every program through its `cc`.
[[ $(uname -s) != Linux ]] || export CC=/dev/null
for tier in dev release; do
    flags=(); [[ $tier == dev ]] || flags+=(--release)
    for backend in auto threads; do
        compiler=$kova
        if [[ $backend == threads ]]; then compiler=${kova%/*}/kova-threads; fi
        "$compiler" build --out-dir=. --internal-checked-heap ${flags[@]+"${flags[@]}"} src/dev_taskgroup_limit_io_program/main.kova
        result=$(./main)
        printf "%s %s: %s\n" "$tier" "$backend" "$result"
        [[ $result == "$(printf "first\nsecond\nthird\njoined")" ]]
        "$compiler" build --out-dir=. --internal-checked-heap ${flags[@]+"${flags[@]}"} "$work/src/written-cancel/written-cancel.kova"
        ./written-cancel
    done
done
