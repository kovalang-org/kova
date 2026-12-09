#!/usr/bin/env bash
# needs: clang
# linux-only: Linux's epoll I/O backend and its fixtures (`sys/epoll.h`, `/proc`, GNU ld's `--wrap`)
# c-check: readiness.c fallback.c
# c-check: readiness.c fallback.c -DKOVA_INTERNAL_IO_EPOLL -DKOVA_INTERNAL_IO_AUTO
# variants: threads epoll threads-tsan epoll-tsan
set -euo pipefail
here=$(dirname -- "$(realpath -- "$0")")
flags=()
case $4 in epoll*) flags+=(-DKOVA_INTERNAL_IO_EPOLL -DKOVA_INTERNAL_IO_AUTO);; esac
case $4 in *-tsan) flags+=(-fsanitize=thread -fno-omit-frame-pointer);; esac
export TSAN_OPTIONS=halt_on_error=1:atexit_sleep_ms=0:io_sync=0:exitcode=66
clang -std=gnu11 -O2 -Wall -Wextra -Werror -I"$here/../../../lib" \
    "$here/readiness.c" ${flags[@]+"${flags[@]}"} -Wl,--wrap=read,--wrap=preadv2 -pthread -lm -o "$3/readiness"
timeout -k 2s 5s "$3/readiness" "$3/fifo"
clang -std=gnu11 -O2 -Wall -Wextra -Werror -I"$here/../../../lib" \
    "$here/fallback.c" ${flags[@]+"${flags[@]}"} -Wl,--wrap=preadv2,--wrap=open -pthread -lm -o "$3/fallback"
timeout -k 2s 5s "$3/fallback"
