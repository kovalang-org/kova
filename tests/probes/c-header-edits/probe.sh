#!/usr/bin/env bash
# A header's line removed, repeated or changed is an error or a right program, never a crash of the compiler.
# needs: python3
set -eu
here=$(dirname -- "$(realpath -- "$0")")
python3 "$here/edits.py" "$1" "$3/c-header-edits" "$here/../../cases/c-abi"/{c_name_adapters,c_callbacks}
