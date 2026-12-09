#!/usr/bin/env bash
# needs: cc:cc
# linux-only: runs what the static musl bundle (`kova-runtime/<arch>-linux-musl`) links, or the hosted runtime `.so`: Linux's alone
# tier: full
# Check simulator turns, tty close and the channel cleanup ABI.
set -euo pipefail
output=$(dirname "$(realpath "$0")")/../../../tools/kova_output.py
kova=$(realpath "$1")
zig=$(realpath "$2")
here=$(realpath "$(dirname "$0")")
scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/kova-hosted-cleanup.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/pkg/src" "$scratch/written" "$scratch/out"
printf 'name = "hosted_cleanup"\nversion = "0.1.0"\n' >"$scratch/pkg/kova.toml"
cp "$here/hosted_cleanup.test.kova" "$here/hosted_turn.test.kova" "$scratch/pkg/src/"
cp "$here/hosted_cleanup_main.kova" "$scratch/written/written.kova"
read -r -a cc <<< "${CC:-cc}"
# The hosted runtime whose layouts this compiler sees (`hosted-suffix.h`).
hosted=$("${cc[@]}" -E -P -I "$here/../../../lib" "$here/../static-runtime/hosted-suffix.h" | tr -d '[:space:]')

for mode in dev release; do
    flags=(--internals=std::tty --internals=std::fs)
    opt=-O0
    if [[ $mode == release ]]; then
        flags+=(--release)
        opt=-O2
    fi
    (cd "$scratch/pkg" && CC=/dev/null "$kova" test "${flags[@]}") >"$scratch/native" 2>"$scratch/report" || { cat "$scratch/report" >&2; exit 1; }
    python3 -B "$output" "$scratch/native" counts 3 0

    (
        cd "$scratch/out"
        written_flags=()
        [[ $mode == release ]] && written_flags+=(--release)
        CC=/dev/null "$kova" build --out-dir=. ${written_flags[@]+"${written_flags[@]}"} "$scratch/written/written.kova"
        status=0
        ./written || status=$?
        [[ $status == 42 ]]
    )

    support="$(dirname "$kova")/kova-runtime"
    fixture=("$opt" -Wno-psabi -D_GNU_SOURCE -I "$here/../../../lib" "$here/hosted-cleanup.c" -pthread -lm)
    "${cc[@]}" "${fixture[@]}" -Wl,-rpath,"$support" \
        "$support/libkova-runtime-$mode$hosted.so" -o "$scratch/cleanup-hosted"
    "$zig" cc -target "$(uname -m)-linux-musl" -static "${fixture[@]}" \
        "$support/$(uname -m)-linux-musl/libkova-runtime-$mode.a" -o "$scratch/cleanup-static"
    "$scratch/cleanup-hosted"
    "$scratch/cleanup-static"
done
printf 'hosted cleanup: simulator turns, tty close and channel cleanup pass in both tiers; written simulator and static cleanup passed\n'
