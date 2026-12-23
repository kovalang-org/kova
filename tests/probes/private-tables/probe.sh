#!/usr/bin/env bash
# A check of a body reaches what the checker knows of types through the functions of src/tables alone, and
# code generation reaches the checked program and the plan through functions that note what they are asked:
# reading a table, or a part of a row, directly doesn't compile.
# needs: python3
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -EB "$here/private-tables.py" "$1"
