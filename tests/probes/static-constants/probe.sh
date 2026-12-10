#!/usr/bin/env bash
# needs: python3
# A constant's storage is laid out once in a program, however many functions read it.
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
cp "$here/tables.kova" .
for tier in dev release; do
    flags=()
    [[ $tier == dev ]] || flags+=(--release)
    "$kova" build --out-dir=. ${flags[@]+"${flags[@]}"} tables.kova > build.out
    ./tables > out
    [[ $(cat out) == "6840123416578616835 2 17827499185209831483 19 constant-name-one" ]]
    # The first two items of `PRIMES`, little-endian, and the text of a `NAMES` item.
    python3 - tables <<'PY'
import sys
data = open(sys.argv[1], 'rb').read()
for needle in (bytes.fromhex('01eeffc00100ed5e02eeffc00100ed5e'), b'constant-name-three\0'):
    copies = data.count(needle)
    if copies != 1:
        sys.exit(f'{needle!r}: {copies} copies')
PY
    echo "static constants $tier: one copy of each constant"
done
