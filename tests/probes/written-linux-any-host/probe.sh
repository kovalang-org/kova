#!/usr/bin/env bash
# needs: python3
set -eu
exec python3 -EB "$(dirname -- "$(realpath -- "$0")")/written-linux-any-host.py" "$1" "$3"
