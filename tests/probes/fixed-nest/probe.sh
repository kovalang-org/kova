#!/usr/bin/env bash
# needs:
# The inner counter folds one access but leaves many operations; the outer one folds none.
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
unset KOVA_INTERNAL_OPT
cd "$3"
cp "$here/nest.kova" .
KOVA_INTERNAL_OPT_REPORT=1 "$kova" build --release --no-cache --out-dir=. nest.kova >/dev/null 2>report || { cat report >&2; exit 1; }
grep -Eq '^opt unroll-fixed: .*, loops 2$' report || { cat report >&2; exit 1; }
./nest abcdefghijkl
echo 'fixed nest: both loops written out'
