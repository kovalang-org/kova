#!/usr/bin/env bash
# needs: python3 cc cc:cc
# serial
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -EB "$here/tty-fatal.py" "$1"
