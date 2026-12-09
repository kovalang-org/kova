#!/usr/bin/env bash
set -euo pipefail
fixture=$(dirname "$(realpath "$0")")
kova=$(realpath "${1:-$fixture/../../../zig-out/bin/kova}")
out=$(mktemp -d "${TMPDIR:-/var/tmp}/kova-epoll.XXXXXXXX")
trap 'rm -rf "$out"' EXIT
cd "$out"
export ASAN_OPTIONS=detect_leaks=1:detect_stack_use_after_return=1:halt_on_error=1
export UBSAN_OPTIONS=halt_on_error=1
# Eventfd notification must not stand in for C memory publication.
export TSAN_OPTIONS=halt_on_error=1:atexit_sleep_ms=0:io_sync=0:exitcode=66
if [[ ${2:-} != ordered ]]; then
    modes=(release asan tsan)
    if [[ -n ${2:-} ]]; then modes=("$2"); fi
    workers_list=(2 4)
    if [[ -n ${3:-} ]]; then workers_list=("$3"); fi
    for mode in "${modes[@]}"; do
        flags=()
        case $mode in
            asan) flags+=(-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer) ;;
            tsan) flags+=(-fsanitize=thread -fno-omit-frame-pointer) ;;
        esac
        for workers in "${workers_list[@]}"; do
            cc=(clang -std=gnu11 -D_GNU_SOURCE -O2 -Wall -Wextra -Werror -fstack-clash-protection -fno-optimize-sibling-calls \
                -ffp-contract=off -DKOVA_INTERNAL_IO_EPOLL -DKOVA_INTERNAL_IO_WORKERS="$workers" ${flags[@]+"${flags[@]}"} -pthread)
            timeout -k 2s 90s "${cc[@]}" -I"$fixture/../../../lib" "$fixture/workers.c" -Wl,--wrap=epoll_wait -lm -o workers
            timeout -k 2s 15s ./workers
            echo "PASS $mode $workers workers: cross-owner parks, queue drain, and cleanup"
        done
    done
fi

if [[ -z ${2:-} || $2 == ordered ]]; then
    mkdir ordered
    cp "$fixture/ordered.test.kova" ordered/
    timeout -k 2s 45s "$kova" test --release ordered/ordered.test.kova
fi
