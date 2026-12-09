#!/usr/bin/env bash
# needs: python3 cc:cc readelf
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -E "$here/paired-test-io.py" "$1"
