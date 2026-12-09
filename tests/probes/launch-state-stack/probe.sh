#!/usr/bin/env bash
# needs: python3
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -EB "$here/launch-state-stack.py" "$1" "$3"
