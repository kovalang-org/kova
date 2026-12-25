#!/usr/bin/env bash
# needs: python3 clang lld-link
# linux-only: a Mac has no lld-link, and the executables are the same bytes on every host
# The executables kova's own linker writes for Windows, read back beside lld-link's of the same inputs.
set -eu
exec python3 -E "$(dirname -- "$(realpath -- "$0")")/windows_image.py" "$1" "$3"
