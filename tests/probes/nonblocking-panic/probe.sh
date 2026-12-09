#!/usr/bin/env bash
# needs: python3 cc:cc
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -EB "$here/nonblocking-panic.py" "$1"
