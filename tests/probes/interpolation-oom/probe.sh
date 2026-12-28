#!/usr/bin/env bash
# needs:
# linux-only: macOS doesn't enforce `ulimit -v`
#
# An interpolated string asks for its whole room at once. Where the system refuses, the program ends
# with the panic an append ends with, its trace included, and no signal but the abort's.
set -euo pipefail
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/interpolation-oom

mkdir -p "$work"
cp "$here/main.kova" "$work/"
cd "$work"
export CC=/dev/null
want="panic: out of memory at a value being formatted"
for mode in dev release; do
    flags=(); [[ $mode == dev ]] || flags+=(--release)
    "$kova" build --out-dir=. ${flags[@]+"${flags[@]}"} main.kova
    status=0
    # 1 GiB of text in 768 MiB of addresses. Suppress the shell's abort notice, not the program's stderr.
    { (ulimit -c 0; ulimit -v $((768 << 10)); exec ./main) >stdout 2>stderr || status=$?; } 2>/dev/null
    if [[ $status != 134 || $(cat stdout) != built || $(head -n 1 stderr) != "$want" ]]; then
        printf '%s: expected exit 134 and "%s"; got exit %s\n' "$mode" "$want" "$status" >&2
        cat stdout stderr >&2
        exit 1
    fi
done
