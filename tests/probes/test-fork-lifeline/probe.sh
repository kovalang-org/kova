#!/usr/bin/env bash
# needs: python3 ps
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -EB "$here/test-fork-lifeline.py" "$1" "$3"
