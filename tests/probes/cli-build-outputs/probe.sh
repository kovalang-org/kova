#!/usr/bin/env bash
# needs: python3 cc clang ar nm
# links-macos: builds a script for macOS
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -EB "$here/outputs.py" "$1" "$3"
