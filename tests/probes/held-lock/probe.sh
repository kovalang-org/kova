#!/usr/bin/env bash
# needs: cc cc:cc
# linux-only: interposes the C library from a `.so` preloaded with LD_PRELOAD (macOS: DYLD_INSERT_LIBRARIES, two-level names)
set -euo pipefail
output=$(dirname "$(realpath "$0")")/../../../tools/kova_output.py
kova=$(realpath "$1")
probe=$(realpath "$(dirname "$0")")
repo=$(realpath "$probe/../../..")
scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/kova-held-lock.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
export TMPDIR="$scratch" XDG_CACHE_HOME="$scratch/cache"
cc -O2 -fPIC -shared -o "$scratch/held-lock.so" "$probe/held-lock.c" -pthread -ldl
cp -r "$probe/scalar" "$repo/tests/cases/effects/main_plain" "$scratch/"
run() {
    local expect=$1 status=0
    shift
    timeout -k 1 5 env LD_PRELOAD="$scratch/held-lock.so" "$@" 2>"$scratch/report" || status=$?
    cat "$scratch/report" >&2
    printf '%s: %s\n' "$*" "$status"
    test "$status" -eq "$expect"
}
# The written control starts with a fresh exec; its compile does not test the lock.
mkdir "$scratch/bin"
(cd "$scratch/bin" && "$kova" build --out-dir=. "$scratch/main_plain/main.kova")
run 42 "$scratch/bin/main"
run 42 "$kova" run "$scratch/main_plain/main.kova"
test ! -s "$scratch/report"
run 0 "$kova" test "$scratch/scalar/native.test.kova" >"$scratch/test.out"
python3 -B "$output" "$scratch/test.out" counts 3 0

# The same memory route must work without any file-link tools or output paths.
status=0
env TMPDIR=/dev/null XDG_CACHE_HOME=/dev/null CC=/dev/null \
    "$kova" run "$scratch/main_plain/main.kova" -- 'two words' '' \
    >"$scratch/fileless.out" 2>"$scratch/fileless.err" || status=$?
test "$status" -eq 42
test ! -s "$scratch/fileless.out" && test ! -s "$scratch/fileless.err"
