#!/usr/bin/env bash
# needs: python3
# Code nested to the parser's limit (1024 levels, counting the expressions, blocks and types
# around the deepest point) builds and runs in both tiers. A long run of calls and a long line
# of constants, which aren't nesting, build too. nesting-limit-past checks code nested past it.
set -euo pipefail
kova=$1
work=$3/nesting-limit
here=$(dirname -- "$(realpath -- "$0")")

# write FORM N DIR: a package whose `run` nests FORM N deep, and a test of it.
write() {
    mkdir -p "$3/src"
    printf 'name = "deep"\nversion = "0.1.0"\n' >"$3/kova.toml"
    python3 "$here/nest.py" "$1" "$2" "$3/src"
}

# The deepest point of each at the limit: the function's block, then the levels below.
at_limit=(calls:1022 sums:1022 ifs:511 loops:1022 types:1021 chain:10000 constants:400)
for spec in "${at_limit[@]}"; do
    form=${spec%:*} n=${spec#*:}
    dir=$work/$form-$n
    write "$form" "$n" "$dir"
    # The development build formats the file, then the release build takes it as it is.
    for tier in dev release; do
        flags=(); [[ $tier == dev ]] || flags+=(--release)
        status=0
        "$kova" test ${flags[@]+"${flags[@]}"} "$dir" >"$dir/$tier.out" 2>&1 || status=$?
        if [[ $status != 0 ]] || ! grep -q '^1 test: 1 passed, 0 failed' "$dir/$tier.out"; then
            printf '%s %s at the limit, %s: expected the test to pass; got exit %s\n' "$form" "$n" "$tier" "$status" >&2
            cat "$dir/$tier.out" >&2
            exit 1
        fi
    done
done
