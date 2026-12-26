#!/usr/bin/env bash
# needs: python3 cc
set -eu
exec python3 -EB "$(dirname "$0")/interrupt.py" "$1" "$3"
