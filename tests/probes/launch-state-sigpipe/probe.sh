#!/usr/bin/env bash
# needs: python3 cc
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -EB "$here/launch-state-sigpipe.py" "$1" "$3"
