#!/usr/bin/env bash
# needs: clang readelf python3
# linux-only: Linux's epoll I/O backend and its fixtures (`sys/epoll.h`, `/proc`, GNU ld's `--wrap`)
set -euo pipefail
exec bash "$(dirname "$0")/check.sh" "$1"
