#!/usr/bin/env bash
# needs:
# A body whose paths return constants chosen by one key reads them from a
# table in a release build; the result alone cannot show that it did.
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
unset KOVA_INTERNAL_OPT
cd "$3"
cp "$here/ops.kova" .
KOVA_INTERNAL_OPT_REPORT=1 "$kova" build --release --out-dir=. ops.kova >/dev/null 2>report || { cat report >&2; exit 1; }
# `Op.syntax` (an enum's literal records) and `class` (byte ranges).
if ! grep -Eq '^opt lookup-table: .*, tables ([2-9]|[1-9][0-9]+)$' report; then
    echo 'expected two lookup tables' >&2
    cat report >&2
    exit 1
fi
[[ $(./ops) == "4 */+-&|<<==!=<>&&?? 2 68 13" ]]
echo "lookup tables: built and read"
