#!/usr/bin/env bash
# needs:
# Shared regex table entries must never take part in a widened field comparison.
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
unset KOVA_INTERNAL_OPT
# The optimisation report compiles the search bodies from source, bypassing installed packs.
cd "$3"
cp "$here"/*.kova .
check() {
    local name=$1 orders=$2
    KOVA_INTERNAL_OPT_REPORT=1 "$kova" build --release --no-cache --out-dir=. "$name.kova" > /dev/null 2>report || { cat report >&2; exit 1; }
    if ! grep -Eq "^opt combine-loads: .*, orders $orders\$" report; then
        echo "unexpected field comparison count for $name" >&2
        cat report >&2
        exit 1
    fi
    "./$name"
}
check searches 0
check records '[1-9][0-9]*'
echo 'field comparison: records, not regex tables'
