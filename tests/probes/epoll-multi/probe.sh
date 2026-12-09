#!/usr/bin/env bash
# needs: clang python3
# linux-only (dev-2-asan dev-4-asan release-2-asan release-4-asan whitebox-asan-2 whitebox-asan-4 whitebox-release-2 whitebox-release-4 whitebox-tsan-2 whitebox-tsan-4): Linux's epoll I/O backend and its fixtures (`sys/epoll.h`, `/proc`, GNU ld's `--wrap`)
# c-check: workers.c -DKOVA_INTERNAL_IO_EPOLL -DKOVA_INTERNAL_IO_WORKERS=2
# variants: dev-2-plain dev-2-heap dev-2-asan dev-2-tsan
# variants: dev-4-plain dev-4-heap dev-4-asan dev-4-tsan
# variants: release-2-plain release-2-heap release-2-asan release-2-tsan
# variants: release-4-plain release-4-heap release-4-asan release-4-tsan
# variants: whitebox-release-2 whitebox-release-4 whitebox-asan-2 whitebox-asan-4 whitebox-tsan-2 whitebox-tsan-4 ordered
# fast: release-4-plain release-4-tsan whitebox-release-4 whitebox-tsan-4 ordered
set -euo pipefail
here=$(dirname "$(realpath "$0")")
case $4 in
    ordered) exec bash "$here/check.sh" "$1" ordered ;;
    whitebox-*)
        variant=${4#whitebox-}
        exec bash "$here/check.sh" "$1" "${variant%-*}" "${variant##*-}" ;;
    *) exec python3 -B "$here/../epoll-gate.py" multi "$4" "$1" "$3/check" ;;
esac
