#!/usr/bin/env bash
# needs: python3
# linux-only: Linux's kernel or C library: the stack limit `start.zig` raises before `main`
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -EB "$here/launch-state-stack.py" "$1" "$3"
