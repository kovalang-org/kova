#!/usr/bin/env bash
# needs: taskset clang
# linux-only: Linux's kernel or C library: `taskset` and CPU affinity
# c-check: scope.c -DKOVA_LIBRARY=1
# variants: kova mixed-world foreign scope ping-pong wake-producer
set -eu
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
variant=$4
case_dir="$here/../../cases/concurrency"
# Prefer CPU 0, but allow running in a restricted cpuset.
allowed=$(taskset -pc "$$")
allowed=${allowed##*: }
first=${allowed%%[-,]*}
case "$variant" in
    kova)
        work=$3/src/cpu-running-slots
        mkdir -p "$work"
        cp "$case_dir/taskgroup_cpu_slots/main.kova" "$work/"
        target=$work/main.kova
        binary=main
        cc=/bin/false
        ;;
    mixed-world)
        work=$3/src/cpu-mixed-world
        mkdir -p "$work"
        cp "$here/mixed-world.kova" "$work/main.kova"
        target=$work/main.kova
        binary=main
        cc=/bin/false
        ;;
    foreign)
        work=$3/src/cpu_foreign
        mkdir -p "$work"
        cp -r "$case_dir/taskgroup_cpu_slots_foreign/." "$work/"
        target=$work
        binary=cpu_foreign
        cc=clang
        ;;
    scope|ping-pong|wake-producer)
        cd "$3"
        for mode in plain tsan; do
            flags=()
            [[ $variant != scope ]] || flags+=(-DKOVA_LIBRARY=1)
            [[ $mode != tsan ]] || flags+=(-fsanitize=thread)
            clang -O2 -ffunction-sections -fdata-sections -Wl,--gc-sections -pthread \
                ${flags[@]+"${flags[@]}"} -I "$here/../../../lib" "$here/$variant.c" -o "$variant"
            export TSAN_OPTIONS=atexit_sleep_ms=0:halt_on_error=1
            timeout -k 2s 10s taskset -c "$first" "./$variant"
            if [[ $variant != scope ]]; then
                timeout -k 2s 10s "./$variant"
            fi
        done
        exit
        ;;
esac

cd "$3"
CC=$cc "$kova" build --out-dir=. --release "$target"
timeout -k 2s 10s taskset -c "$first" "./$binary"
"$kova" build --out-dir=. --release --sanitize=thread "$target"
timeout -k 2s 10s taskset -c "$first" "./$binary"
