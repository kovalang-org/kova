#!/usr/bin/env bash
# needs: python3 cc
# linux-only: writable shared mappings and traced C objects
set -eu
exec python3 -EB "$(dirname -- "$0")/probe.py" "$1" "$3"
