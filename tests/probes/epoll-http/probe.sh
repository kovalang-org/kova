#!/usr/bin/env bash
# needs: clang python3 loopback
# linux-only: Linux's epoll I/O backend and its fixtures (`sys/epoll.h`, `/proc`, GNU ld's `--wrap`)
# variants: release-1 release-2 release-4 asan-1 asan-2 asan-4 tsan-1 tsan-2 tsan-4
# fast: release-4 tsan-4
set -euo pipefail
exec bash "$(dirname "$0")/check.sh" "$1" "${4%-*}" "${4##*-}"
