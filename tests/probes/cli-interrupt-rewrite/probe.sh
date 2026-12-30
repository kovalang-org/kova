#!/usr/bin/env bash
# needs: python3
set -eu
exec python3 -EB "$(dirname "$0")/rewrite.py" "$1" "$3"
