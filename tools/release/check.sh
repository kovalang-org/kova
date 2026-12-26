#!/bin/sh
# Check a release archive on a machine of its platform, with nothing else installed: unpack it, then
# run a program and tests with its `kova` alone, taking std's code and declarations from the archive,
# also with the archive read-only, and that a missing or damaged file is refused with a line that says to reinstall.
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
# tests/cases/programs/hello, lru and kvserver, and security/crypto_no_cache. Needs only a POSIX shell, tar and gzip.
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
cp -R tests/cases/programs/hello tests/cases/programs/lru tests/cases/programs/kvserver tests/cases/security/crypto_no_cache "$work/"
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
    if [ -n "$(ls "$XDG_CACHE_HOME/kova/std-prefix" 2>/dev/null)" ]; then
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
# The release pack offers only std's large functions, and hello reaches none.
packed written '' "$kova" build --release kvserver
installed_std

# A read-only install: an unprivileged user's, or a package manager's.
chmod -R a-w "$(dirname "$kova")"
packed hosted 'hello, world' "$kova" run hello
packed written '' "$kova" build --release --no-cache kvserver
installed_std
chmod -R u+w "$(dirname "$kova")"

# A published install is whole or refused: a command that needs a missing or damaged file ends there and says to
# reinstall, never compiles std's source instead.
refused() {
    want=$1
    shift
    echo "\$ $*"
    status=0
    "$@" >out.txt 2>&1 || status=$?
    cat out.txt
    [ "$status" != 0 ] || { echo "check: a damaged install was used" >&2; exit 1; }
    grep -qxF -- "$want" out.txt || { echo "check: no line \"$want\" in the output" >&2; exit 1; }
    installed_std
}
mkdir "$work/aside"
for file in std-prefix.image std-written.pack std-hosted.pack std-release.pack; do
    damaged="error: damaged installation file \`$file\`; reinstall Kova"
    needs=run
    [ "$file" != std-release.pack ] || needs='build --release'
    mv "$runtime/$file" "$work/aside/"
    refused "$damaged" "$kova" $needs hello
    refused "$damaged" "$kova" verify
    head -c 5000 "$work/aside/$file" >"$runtime/$file"
    refused "$damaged" "$kova" $needs hello
    refused "$damaged" "$kova" verify
    mv -f "$work/aside/$file" "$runtime/"
done
mv "$runtime"/libkova-runtime-dev* "$work/aside/"
refused "error: the runtime library in \`kova-runtime/\` is missing or doesn't load; reinstall Kova" "$kova" run hello
mv "$work/aside"/libkova-runtime-dev* "$runtime/"
case "$(uname -s) $(uname -m)" in
    Darwin*) bundle=aarch64-macos first=libkova-runtime-dev-threads.a ;;
    *) bundle=$(uname -m)-linux-musl first=crt1.o ;;
esac
mv "$runtime/$bundle" "$work/aside/"
refused "note: kova checked this code but can't build it without \`kova-runtime/$bundle/$first\`; reinstall Kova" "$kova" build hello
mv "$work/aside/$bundle" "$runtime/"

# Whole again, and no command above changed it.
step '' "$kova" verify
packed hosted 'hello, world' "$kova" run hello

# A package can select Windows itself. Checking it needs no runtime, linking it does.
missing_kit() {
    refused "$missing" "$kova" build "$@"
    [ "$status" = 2 ] || { echo "check: expected exit 2, got $status" >&2; exit 1; }
}
for cpu in x86_64 arm64; do
    target=windows-$cpu
    # A successful cross-build caches declarations for its target. Test each refusal with a fresh cache.
    XDG_CACHE_HOME=$work/cache-$target
    case $cpu in
        x86_64) kit=x86_64-windows machine=6486 ;;
        arm64) kit=aarch64-windows machine=64aa ;;
    esac
    cp -R hello "$target"
    echo "targets = [\"$target\"]" >>"$target/kova.toml"
    mv "$runtime/$kit" "$work/aside/"
    missing="error: \`kova build\` makes no program for \`$target\` here: this install has no runtime for it, \`kova-runtime/$kit/\`; \`kova check --target=$target\` checks for it"
    missing_kit "$target"
    missing_kit "--target=$target" hello
    step '' "$kova" check "$target"
    mv "$work/aside/$kit" "$runtime/"
    step '' "$kova" build "$target"
    # The DOS header points to the PE signature and two-byte machine code.
    exe="$target/kova-out/$target/dev/hello.exe"
    offset=$(od -An -tu4 -j60 -N4 "$exe" | tr -d '[:space:]')
    header=$(od -An -tx1 -j"$offset" -N6 "$exe" | tr -d '[:space:]')
    [ "$header" = "50450000$machine" ] || { echo "check: wrong PE header for $target: $header" >&2; exit 1; }
done

# A page needs only the archive, even on a machine without a C toolchain.
step '' "$kova" build --target=browser-wasm --out-dir=page hello
for file in index.html app.js app.wasm; do
    test -s "page/$file" || { echo "check: missing or empty page/$file" >&2; exit 1; }
done
echo "check: $(basename "$archive") passed"
