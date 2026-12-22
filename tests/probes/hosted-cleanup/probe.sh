#!/usr/bin/env bash
# needs: cc:cc
# linux-only: runs what the static musl bundle (`kova-runtime/<arch>-linux-musl`) links, or the hosted runtime `.so`: Linux's alone
# c-check: hosted-cleanup.c
# c-check: hosted-cleanup.c -DSTANDIN_SHARED_RUNTIME
# tier: full
# Check simulator turns, tty close and the channel cleanup ABI.
set -euo pipefail
output=$(dirname "$(realpath "$0")")/../../../tools/kova_output.py
kova=$(realpath "$1")
support="$(dirname "$kova")/kova-runtime"
here=$(realpath "$(dirname "$0")")
scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/kova-hosted-cleanup.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/pkg/src" "$scratch/written" "$scratch/out"
printf 'name = "hosted_cleanup"\nversion = "0.1.0"\n' >"$scratch/pkg/kova.toml"
cp "$here/hosted_cleanup.test.kova" "$here/hosted_turn.test.kova" "$scratch/pkg/src/"
cp "$here/hosted_cleanup_main.kova" "$scratch/written/written.kova"
read -r -a cc <<< "${CC:-cc}"

# Match the installed runtime's target and header order, without host C search paths.
arch=$(uname -m)
target=$arch-linux-musl
bundle=$support/$target
case $arch in
    x86_64) baseline=(-march=x86-64); linux=x86-linux-any ;;
    aarch64) baseline=(-march=armv8-a -mno-outline-atomics); linux=aarch64-linux-any ;;
    *) echo "unsupported musl target: $target" >&2; exit 1 ;;
esac
resource=$(clang --no-default-config -print-resource-dir)
includes=(-nostdinc -isystem "$resource/include")
for dir in "$target" generic-musl "$linux" any-linux-any; do
    includes+=(-isystem "$support/include/$dir")
done

for mode in dev release; do
    flags=(--internals=std::tty --internals=std::fs)
    opt=-O0
    if [[ $mode == release ]]; then
        flags+=(--release)
        opt=-O2
    fi
    (cd "$scratch/pkg" && CC=/dev/null "$kova" test "${flags[@]}") >"$scratch/native" 2>"$scratch/report" || { cat "$scratch/native" "$scratch/report" >&2; exit 1; }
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

    fixture=("$opt" -UNDEBUG -Wno-psabi -D_GNU_SOURCE -I "$here/../../../lib" "$here/hosted-cleanup.c" -pthread)
    "${cc[@]}" "${fixture[@]}" -lm -DSTANDIN_SHARED_RUNTIME -Wl,-rpath,"$support" \
        "$support/libkova-runtime-$mode.so" -o "$scratch/cleanup-hosted"
    env -i PATH="$PATH" clang --no-default-config --target="$target" "${baseline[@]}" "${includes[@]}" \
        -fno-pic -fno-pie -ffunction-sections -fdata-sections -c "${fixture[@]}" -o "$scratch/cleanup.o"
    ld.lld -static -nostdlib --gc-sections -o "$scratch/cleanup-static" "$bundle/crt1.o" "$scratch/cleanup.o" \
        "$bundle/libkova-runtime-$mode.a" "$bundle/libc.a" "$bundle/libzigc.a" "$bundle/libcompiler_rt.a"
    "$scratch/cleanup-hosted"
    "$scratch/cleanup-static"
done
printf 'hosted cleanup: simulator turns, tty close and channel cleanup pass in both tiers; written simulator and static cleanup passed\n'
