#!/usr/bin/env bash
# requires (dev-threaded release-threaded wire-threaded): kova-threads
# needs: clang python3 loopback
# linux-only: Linux's epoll I/O backend and its fixtures (`sys/epoll.h`, `/proc`, GNU ld's `--wrap`)
# c-check: races.c
# c-check: races.c -DKOVA_INTERNAL_IO_EPOLL
# variants: dev-threaded dev-plain dev-heap dev-asan dev-tsan
# variants: release-threaded release-plain release-heap release-asan release-tsan
# variants: wire-threaded wire-release wire-asan wire-tsan races-threaded races-release races-asan races-tsan
# fast: release-plain release-tsan wire-release wire-tsan races-release races-tsan
set -euo pipefail
here=$(dirname "$(realpath "$0")")
case $4 in
    wire-*|races-*) exec bash "$here/check.sh" "$1" "${4%-*}" "${4##*-}" ;;
    *) exec python3 -B "$here/../epoll-gate.py" lookup "$4" "$1" "$3/check" ;;
esac
