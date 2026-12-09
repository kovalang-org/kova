#!/usr/bin/env bash
# needs: python3
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -E "$here/helper-protocol.py" "$1"
