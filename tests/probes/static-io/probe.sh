#!/usr/bin/env bash
# requires: linux:kova-threads
# needs: python3
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -E "$here/static-io.py" "$1"
