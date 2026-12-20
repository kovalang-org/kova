#!/usr/bin/env bash
# requires: kova-threads
# needs: python3 cc:cc readelf
# linux-only: reads what only an ELF executable has or the built-in ELF linker writes (readelf, objdump of a symbol, `--internal-symbols`, GNU ld options)
set -eu
here=$(dirname -- "$(realpath -- "$0")")
# This probe deliberately stages a different sibling runtime.
if [[ -n ${KOVA_SELFHOST_STD_SNAPSHOT:-} ]]; then
    export KOVA_SELFHOST_STD_SOURCE=${KOVA_SELFHOST_STD_SOURCE:-$(dirname "$1")/kova-runtime/snapshot/lib/std}
fi
exec python3 -E "$here/paired-test-io.py" "$1"
