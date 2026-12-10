#!/bin/sh
# Check a release archive on a machine of its platform, with nothing else installed: unpack it, then
# run a program and tests with its `kova` alone.
#
#   sh tools/release/check.sh ARCHIVE EXPECTED_VERSION [bare]
#
# EXPECTED_VERSION is the line `kova version` must print. `bare` first checks that no Zig and no C
# compiler is there: on Linux, none on the PATH; on a Mac, where /usr/bin always has `cc`, `clang`
# and `xcrun` (stubs that start Xcode's or the Command Line Tools' or ask to install them), no Zig on
# the PATH and no developer directory (`xcode-select -p` finds none). check_bare_mac.py makes a Mac
# so and fails a `kova` that starts any of them. Run from the repository root: the programs are
# tests/cases/programs/hello and lru. Needs only a POSIX shell, tar and gzip.
set -eu
archive=$1 expected=$2
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

if [ "${3-}" = bare ] && [ "$(uname -s)" = Darwin ]; then
    if command -v zig >/dev/null 2>&1 || xcode-select -p >/dev/null 2>&1; then
        echo "check: zig or a developer directory is there ($(command -v zig || xcode-select -p)); this check wants a Mac without them" >&2
        exit 1
    fi
    echo "no zig on the PATH, no Xcode or Command Line Tools"
elif [ "${3-}" = bare ]; then
    for tool in zig cc gcc clang; do
        if command -v "$tool" >/dev/null 2>&1; then
            echo "check: $tool is on the PATH ($(command -v "$tool")); this check wants a machine without it" >&2
            exit 1
        fi
    done
    echo "no zig, cc, gcc or clang on the PATH"
fi

tar xzf "$archive" -C "$work"
set -- "$work"/kova-*/kova
kova=$1
cp -R tests/cases/programs/hello tests/cases/programs/lru "$work/"
cd "$work"

# Each command, then what it printed; `want`, if not empty, a line its output must hold.
step() {
    want=$1
    shift
    echo "\$ $*"
    status=0
    "$@" >out.txt 2>&1 || status=$?
    cat out.txt
    [ "$status" = 0 ] || { echo "check: exit status $status" >&2; exit 1; }
    [ -z "$want" ] || grep -qxF -- "$want" out.txt || { echo "check: no line \"$want\" in the output" >&2; exit 1; }
}

step "$expected" "$kova" version
step 'hello, world' "$kova" run hello
step '4 tests: 4 passed, 0 failed' "$kova" test hello
step '6 tests: 6 passed, 0 failed' "$kova" test lru/lru.test.kova
step '' "$kova" build --release hello
step 'hello, world' ./hello/kova-out/release/hello
echo "check: $(basename "$archive") passed"
