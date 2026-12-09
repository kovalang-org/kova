#!/usr/bin/env bash
# needs: python3
# linux-only: runs what the static musl bundle (`kova-runtime/<arch>-linux-musl`) links, or the hosted runtime `.so`: Linux's alone
set -eu
exec python3 "$(dirname "$0")/static-bundle.py" "$1" "$3"
