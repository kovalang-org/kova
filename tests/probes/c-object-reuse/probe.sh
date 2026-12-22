#!/usr/bin/env bash
# needs: gcc|clang
# linux-only: the cache of C objects needs a compiler's file accesses traced
set -euo pipefail
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -B "$here/probe.py" "$1" "$here/pkg" "$3"
