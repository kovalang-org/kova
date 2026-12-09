#!/usr/bin/env bash
# needs: clang
# c-check: waits.c -DKOVA_INTERNAL_IO_EPOLL
# variants: release asan tsan
# fast: release tsan
set -euo pipefail
exec bash "$(dirname "$0")/check.sh" "$1" "$4"
