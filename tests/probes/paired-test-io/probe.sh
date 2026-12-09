#!/usr/bin/env bash
# needs: python3 cc:cc readelf
# linux-only: reads what only an ELF executable has or the built-in ELF linker writes (readelf, objdump of a symbol, `--internal-symbols`, GNU ld options)
set -eu
here=$(dirname -- "$(realpath -- "$0")")
exec python3 -E "$here/paired-test-io.py" "$1"
