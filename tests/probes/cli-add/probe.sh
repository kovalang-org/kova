#!/usr/bin/env bash
# needs: git python3
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -EB "$here/cli-add.py" "$1" "$3"
