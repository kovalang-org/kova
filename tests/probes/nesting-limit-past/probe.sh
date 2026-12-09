#!/usr/bin/env bash
# needs: python3
# Code nested one level past the parser's limit (1024 levels, counting the expressions, blocks
# and types around the deepest point) is the `nesting` error, and far more is the same error,
# never a crash; nesting-limit checks code at the limit. The tests/cases/expressions/err_nesting
# case shows each error.
set -euo pipefail
kova=$1
work=$3/nesting-limit-past
here=$(dirname -- "$(realpath -- "$0")")/../nesting-limit

# write FORM N DIR: a package whose `run` nests FORM N deep, and a test of it.
write() {
    mkdir -p "$3/src"
    printf 'name = "deep"\nversion = "0.1.0"\n' >"$3/kova.toml"
    python3 "$here/nest.py" "$1" "$2" "$3/src"
}

# One level past the limit, and far past it: the error, not a crash.
past=(calls:1023 calls:100000 sums:1023 sums:100000 ifs:512 ifs:5000 loops:1023 loops:5000 types:1023 types:100000
    defers:100000 iflets:100000 leaves:100000 elses:100000)
for spec in "${past[@]}"; do
    form=${spec%:*} n=${spec#*:}
    dir=$work/$form-$n
    write "$form" "$n" "$dir"
    status=0
    "$kova" check "$dir" >"$dir/check.out" 2>&1 || status=$?
    if [[ $status != 1 ]] || ! grep -q 'error\[nesting\]: this [a-z]* is nested more than 1024 levels deep' "$dir/check.out"; then
        printf '%s %s past the limit: expected exit 1 and error[nesting]; got exit %s\n' "$form" "$n" "$status" >&2
        head -c 2000 "$dir/check.out" >&2
        exit 1
    fi
done

# A run of lines that each have an error, which isn't nesting: the errors, not a crash.
dir=$work/externs
write externs 100000 "$dir"
status=0
"$kova" check "$dir" >"$dir/check.out" 2>&1 || status=$?
if [[ $status != 1 ]] || ! grep -q 'error\[c-habit\]' "$dir/check.out"; then
    printf 'externs 100000: expected exit 1 and error[c-habit]; got exit %s\n' "$status" >&2
    head -c 2000 "$dir/check.out" >&2
    exit 1
fi
