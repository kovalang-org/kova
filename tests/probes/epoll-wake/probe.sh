#!/usr/bin/env bash
# needs: clang
# linux-only: exercises the Linux epoll dispatcher's wake inbox
# c-check: relay.c -DKOVA_INTERNAL_IO_EPOLL -DKOVA_INTERNAL_IO_WORKERS=4
# variants: plain-1 plain-2 plain-4 tsan-1 tsan-2 tsan-4
# fast: plain-1 tsan-4
set -euo pipefail
here=$(dirname "$(realpath "$0")")
variant=$4
flags=()
if [[ $variant == tsan-* ]]; then
    flags+=(-fsanitize=thread -fno-omit-frame-pointer)
    # The source lock, not epoll or the eventfd, publishes the baton.
    export TSAN_OPTIONS=halt_on_error=1:atexit_sleep_ms=0:io_sync=0:exitcode=66
fi
timeout -k 2s 90s clang -std=gnu11 -O2 -Wall -Wextra -Werror -fno-optimize-sibling-calls \
    -fstack-clash-protection -ffp-contract=off -DKOVA_INTERNAL_IO_EPOLL -DKOVA_INTERNAL_IO_WORKERS="${variant##*-}" \
    -I"$here/../../../lib" "${flags[@]}" "$here/relay.c" -pthread -lm -o "$3/relay"
timeout -k 2s 15s "$3/relay"
