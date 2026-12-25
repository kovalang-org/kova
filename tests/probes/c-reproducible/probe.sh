#!/usr/bin/env bash
# needs: cc
# Two builds of the same C library or program with C are the same bytes, at once, from other
# temporary directories and into other output directories.
set -euo pipefail
kova=$1
cd "$3"
mkdir -p library/src program/src
cat >library/kova.toml <<'TOML'
name = "repeat"
version = "0.1.0"
TOML
cat >library/src/repeat.kova <<'KOVA'
export c fn answer() u32 {
    return 42
}
KOVA
cat >program/kova.toml <<'TOML'
name = "program"
version = "0.1.0"

[c]
sources = ["src/twice.c"]
TOML
cat >program/c.h <<'C'
int twice(int n);
static inline int thrice(int n) { return 3 * n; }
C
cat >program/src/twice.c <<'C'
#include "../c.h"
int twice(int n) { return 2 * n; }
C
cat >program/src/main.kova <<'KOVA'
import c

#c(never_blocks)
fn main() {
    if c::twice(3) != c::thrice(2) {
        panic("wrong")
    }
}
KOVA

export SOURCE_DATE_EPOCH=1700000000
build() { # NAME PACKAGE FLAG...: its own output and temporary directory
    local name=$1 package=$2
    shift 2
    mkdir -p "tmp-$name"
    TMPDIR=$PWD/tmp-$name "$kova" build --no-cache "$@" --out-dir="$PWD/out-$name" "$package"
}
twice() { # NAME PACKAGE FLAG...
    local name=$1
    shift
    (umask 022; build "$name-1" "$@") &
    # A later second, so that a time written shows, while the first may still run.
    sleep 1
    (umask 077; build "$name-2" "$@")
    wait $!
    diff -r "out-$name-1" "out-$name-2"
}
twice library library --release
twice library-dev library
twice program program --release
twice program-dev program
# Debug information names files, directories and, on macOS, each object by its path and time.
export CC='cc -g'
twice library-debug library
twice program-debug program
