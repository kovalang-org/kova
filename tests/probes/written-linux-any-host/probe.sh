#!/usr/bin/env bash
# links-linux: builds a program for Linux on any host
# needs: python3
set -eu
exec python3 -EB "$(dirname -- "$(realpath -- "$0")")/written-linux-any-host.py" "$1" "$3"
