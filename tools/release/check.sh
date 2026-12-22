#!/bin/sh
# Check a release archive on a machine of its platform, with nothing else installed: unpack it, then
# run a program and tests with its `kova` alone, taking std's code and declarations from the archive,
# also with the archive read-only, and once each without the packs and without the declarations image.
#
#   sh tools/release/check.sh ARCHIVE EXPECTED_VERSION [bare]
#
# EXPECTED_VERSION is the line `kova version` must print. Without `bare`, it runs on a machine with a C
# compiler and the C library's headers, as most developers' are, which must take std from the archive
# as a bare one does. `bare` first checks that no Zig and no C
# compiler is there: on Linux, none on the PATH; on a Mac, where /usr/bin always has `cc`, `clang`
# and `xcrun` (stubs that start Xcode's or the Command Line Tools' or ask to install them), no Zig on
# the PATH and no developer directory (`xcode-select -p` finds none). check_bare_mac.py makes a Mac
# so and fails a `kova` that starts any of them. Run from the repository root: the programs are
# tests/cases/programs/hello and lru, and security/crypto_no_cache. Needs only a POSIX shell, tar and gzip.
set -eu
archive=$1 expected=$2 mode=${3-}
work=$(mktemp -d)
trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT

if [ "$mode" = bare ] && [ "$(uname -s)" = Darwin ]; then
    if command -v zig >/dev/null 2>&1 || xcode-select -p >/dev/null 2>&1; then
        echo "check: zig or a developer directory is there ($(command -v zig || xcode-select -p)); this check wants a Mac without them" >&2
        exit 1
    fi
    echo "no zig on the PATH, no Xcode or Command Line Tools"
elif [ "$mode" = bare ]; then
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
runtime=$(dirname "$kova")/kova-runtime
# A machine cache of the check's own: what a build adds to it is part of what this checks.
export XDG_CACHE_HOME="$work/cache"
# Where `run` and `test` write a program to start it, as on macOS: in this directory, the only one from which
# check_bare_mac.py lets a `kova` start programs.
mkdir "$work/tmp"
export TMPDIR="$work/tmp"
cp -R tests/cases/programs/hello tests/cases/programs/lru tests/cases/security/crypto_no_cache "$work/"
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

# Exercise std's C declarations too: a different header on the build runner can make
# the compiler silently fall back to source. Check linked fragments, not just files.
packed() {
    form=$1
    shift
    KOVA_INTERNAL_STD_PACK_STATS=1 step "$@"
    grep -qE "^std pack: $form linked=[1-9][0-9]*/" out.txt || {
        echo "check: no fragments linked from the $form std pack" >&2
        exit 1
    }
}

# std's declarations come from the archive's image: a build that had to produce them writes them
# into the machine cache, a cost every program's first build would pay.
installed_std() {
    if ls "$XDG_CACHE_HOME/kova/std-prefix" 2>/dev/null | grep -q '\.image$'; then
        echo "check: a build produced std's declarations instead of mapping $runtime/std-prefix.image" >&2
        exit 1
    fi
}

step "$expected" "$kova" version
packed hosted 'hello, world' "$kova" run hello
packed written '' "$kova" build hello
step 'hello, world' ./hello/kova-out/dev/hello
# std's own C, whose declarations the image and the packs hold too: the same with any headers installed.
packed hosted 'e3' "$kova" run crypto_no_cache/main.kova
packed written '' "$kova" build crypto_no_cache/main.kova
step 'e3' ./crypto_no_cache/kova-out/dev/main
step '4 tests: 4 passed, 0 failed' "$kova" test hello
step '6 tests: 6 passed, 0 failed' "$kova" test lru/lru.test.kova
step '' "$kova" build --release hello
step 'hello, world' ./hello/kova-out/release/hello
installed_std

# A read-only install: an unprivileged user's, or a package manager's.
chmod -R a-w "$(dirname "$kova")"
packed hosted 'hello, world' "$kova" run hello
installed_std
chmod -R u+w "$(dirname "$kova")"

# The packs and the declarations image are independent: each missing alone leaves the other in use.
mkdir "$work/aside"
mv "$runtime"/std-*.pack "$work/aside/"
KOVA_INTERNAL_STD_PACK_STATS=1 step 'hello, world' "$kova" run hello
grep -qE '^std pack: hosted linked=0/' out.txt || { echo "check: fragments linked with no std pack" >&2; exit 1; }
installed_std
mv "$work/aside"/std-*.pack "$runtime/"
mv "$runtime/std-prefix.image" "$work/aside/"
step 'hello, world' env KOVA_CACHE=0 "$kova" run hello
installed_std
# Produced here, the declarations match the packs, whatever C headers the machine has.
packed hosted 'hello, world' "$kova" run hello
ls "$XDG_CACHE_HOME/kova/std-prefix" 2>/dev/null | grep -q '\.image$' || {
    echo "check: without the installed image, the build left no std declarations in the machine cache" >&2
    exit 1
}
mv "$work/aside/std-prefix.image" "$runtime/"
echo "check: $(basename "$archive") passed"
