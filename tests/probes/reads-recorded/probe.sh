#!/usr/bin/env bash
# What a check records of a program is the same in another directory and after another program in
# one process, and tells after an edit whose results may differ.
# needs: python3
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -EB "$here/reads-recorded.py" "$1"
