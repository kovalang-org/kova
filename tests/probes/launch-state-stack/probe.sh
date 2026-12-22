#!/usr/bin/env bash
# needs: python3
# linux-only: Linux's kernel or C library: a small inherited stack limit
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -EB "$here/launch-state-stack.py" "$1" "$3"
