#!/usr/bin/env bash
set -euo pipefail
fixture=$(dirname "$(realpath "$0")")
out=$(mktemp -d "${TMPDIR:-/var/tmp}/kova-epoll.XXXXXXXX")
trap 'rm -rf "$out"' EXIT
cd "$out"
export ASAN_OPTIONS=detect_leaks=1:detect_stack_use_after_return=1:halt_on_error=1
export UBSAN_OPTIONS=halt_on_error=1
# A wake fd is not a memory-publication primitive.
export TSAN_OPTIONS=halt_on_error=1:atexit_sleep_ms=0:io_sync=0:exitcode=66
modes=(release asan tsan)
if [[ -n ${2:-} ]]; then modes=("$2"); fi
for mode in "${modes[@]}"; do
    flags=()
    case $mode in
        asan) flags+=(-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer) ;;
        tsan) flags+=(-fsanitize=thread -fno-omit-frame-pointer) ;;
    esac
    timeout -k 2s 90s clang -std=gnu11 -O2 -Wall -Wextra -Werror -fstack-clash-protection \
        -fno-optimize-sibling-calls -ffp-contract=off -DKOVA_INTERNAL_IO_EPOLL -I"$fixture/../../../lib" \
        "$fixture/waits.c" ${flags[@]+"${flags[@]}"} -Wl,--wrap=epoll_wait,--wrap=poll,--wrap=getrandom -pthread -lm -o waits
    timeout -k 2s 15s ./waits
    echo "PASS $mode shared waits"
done
