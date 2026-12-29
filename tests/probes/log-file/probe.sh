#!/usr/bin/env bash
# needs: python3 strace
# linux-only: checks RWF_NOWAIT and descriptor replacement on Linux
set -eu
here=$(dirname -- "$(realpath -- "$0")")
"$1" build --out-dir="$3" "$here"
exec python3 -EB "$here/check.py"
