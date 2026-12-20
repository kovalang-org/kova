#!/usr/bin/env bash
# needs: python3 cc cc:cc
# linux-only: interposes the C library from a `.so` preloaded with LD_PRELOAD (macOS: DYLD_INSERT_LIBRARIES, two-level names)
set -eu
here=$(dirname -- "$(realpath -- "$0")")
# This probe deliberately stages a different sibling runtime.
if [[ -n ${KOVA_SELFHOST_STD_SNAPSHOT:-} ]]; then
    export KOVA_SELFHOST_STD_SOURCE=${KOVA_SELFHOST_STD_SOURCE:-$(dirname "$1")/kova-runtime/snapshot/lib/std}
fi
exec python3 -E "$here/allocator-family.py" "$1"
