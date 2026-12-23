#!/usr/bin/env bash
# What a check leaves for later ones: one file per project, whole or not there, and never a message.
# needs: python3
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -EB "$here/check-reuse-file.py" "$1"
