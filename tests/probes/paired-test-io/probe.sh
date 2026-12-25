#!/usr/bin/env bash
# requires: kova-threads
# needs: python3 cc:cc readelf
# linux-only: reads what only an ELF executable has or the built-in ELF linker writes (readelf, objdump of a symbol, `--internal-symbols`, GNU ld options)
set -eu
here=$(dirname -- "$(realpath -- "$0")")
# It runs copies of the compiler with nothing beside them but the runtime: `std` is the install's.
export KOVA_SELFHOST_STD_SOURCE=${KOVA_SELFHOST_STD_SOURCE:-$(dirname "$1")/kova-runtime/snapshot/lib/std}
exec python3 -E "$here/paired-test-io.py" "$1"
