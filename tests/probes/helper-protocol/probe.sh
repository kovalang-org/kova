#!/usr/bin/env bash
# needs: python3
# linux-only: Linux's kernel or C library: sealed memfd files
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -E "$here/helper-protocol.py" "$1"
