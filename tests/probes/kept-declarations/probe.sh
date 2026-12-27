#!/usr/bin/env bash
# The declarations of `std` that kova keeps for another target than its machine's: when it writes them, and that a build
# with them, without them or beside another that writes them makes the same bytes, whatever lies there.
# links-linux: builds a program for Linux on any host
# needs: python3
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -EB "$here/kept-declarations.py" "$1" "$3"
