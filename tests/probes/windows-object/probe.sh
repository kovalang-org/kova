#!/usr/bin/env bash
# needs: python3 clang lld-link
# The object of a program for Windows, which kova can't link yet, linked by lld-link and read back.
set -eu
exec python3 -E "$(dirname -- "$(realpath -- "$0")")/windows_object.py" "$1" "$3"
