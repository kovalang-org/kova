#!/usr/bin/env bash
# needs: python3 cc cc:cc
# linux-only: interposes the C library from a `.so` preloaded with LD_PRELOAD (macOS: DYLD_INSERT_LIBRARIES, two-level names)
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -E "$here/allocator-family.py" "$1"
