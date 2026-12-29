#!/usr/bin/env bash
# needs:
# Panic terminates the process. Check the borrowed owner up to the point of panic.
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
unset KOVA_INTERNAL_OPT
ulimit -c 0
cd "$3"
cp "$here/items.kova" .
for tier in '' --release; do
    "$kova" build $tier --internal-checked-heap --no-cache --out-dir=. items.kova >/dev/null
    if ./items >log 2>&1; then
        echo 'expected comparator panic' >&2
        exit 1
    fi
    grep -F 'panic: stopped inside sort' log >/dev/null || { cat log >&2; exit 1; }
done
echo 'sort: comparator panic preserves the current item'
