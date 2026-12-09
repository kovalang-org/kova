#!/usr/bin/env bash
# needs: python3
set -eu
exec python3 "$(dirname "$0")/static-bundle.py" "$1" "$3"
