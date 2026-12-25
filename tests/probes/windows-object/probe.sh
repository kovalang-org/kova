#!/usr/bin/env bash
# needs: python3 clang lld-link
# linux-only: a Mac has no lld-link, and the object is the same bytes on every host
# The object of a program for Windows, which kova can't link yet, linked by lld-link and read back.
set -eu
exec python3 -E "$(dirname -- "$(realpath -- "$0")")/windows_object.py" "$1" "$3"
