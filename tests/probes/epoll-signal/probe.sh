#!/usr/bin/env bash
# needs: clang
# linux-only: Linux's epoll I/O backend and its fixtures (`sys/epoll.h`, `/proc`, GNU ld's `--wrap`)
# variants: release tsan
set -euo pipefail
fixture=$(dirname "$(realpath "$0")")
# The probe runner's cache, whose C objects the run's probes share; standalone, a private one.
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$3/cache}"
export TSAN_OPTIONS=halt_on_error=1:atexit_sleep_ms=0:io_sync=0:exitcode=66
cc='clang -Wall -Wextra -Werror -D_GNU_SOURCE -DKOVA_INTERNAL_IO_EPOLL'
if [[ $4 == tsan ]]; then cc+=' -fsanitize=thread -fno-omit-frame-pointer'; fi
cd "$3"
# ThreadSanitizer through $CC reaches the runtime only if the build compiles it from source, not
# the install's object.
export KOVA_INTERNAL_RUNTIME_SOURCE=1
CC=$cc timeout -k 2s 90s "$1" build --out-dir=. --release "$fixture"
timeout -k 2s 60s ./epoll_signal
echo "PASS $4 SIGTERM during fiber switches requests its stop"
