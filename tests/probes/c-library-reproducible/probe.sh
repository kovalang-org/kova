#!/usr/bin/env bash
# needs: cc
set -euo pipefail
kova=$1
cd "$3"
mkdir src
cat >kova.toml <<'TOML'
name = "repeat"
version = "0.1.0"
TOML
cat >src/repeat.kova <<'KOVA'
export fn answer() u32 {
    return 42
}
KOVA

export SOURCE_DATE_EPOCH=1700000000
(umask 022; "$kova" build --release --out-dir=out .)
mv out first
# Separate the timestamps even on a fast rebuild, and vary the object's mode through umask.
sleep 1
(umask 077; "$kova" build --release --out-dir=out .)
cmp first/librepeat.a out/librepeat.a
