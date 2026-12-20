#!/usr/bin/env bash
# requires (threaded): kova-threads
# needs: clang python3 loopback
# linux-only: Linux's epoll I/O backend and its fixtures (`sys/epoll.h`, `/proc`, GNU ld's `--wrap`)
# variants: release threaded dev asan tsan
# fast: release tsan
set -euo pipefail
exec bash "$(dirname "$0")/check.sh" "$1" "$4"
