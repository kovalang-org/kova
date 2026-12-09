#!/usr/bin/env bash
# needs: python3
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -EB "$here/cli-init.py" "$1" "$3"
