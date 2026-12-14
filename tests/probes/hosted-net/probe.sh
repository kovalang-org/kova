#!/usr/bin/env bash
# needs: cc:cc
# linux-only: runs what the static musl bundle (`kova-runtime/<arch>-linux-musl`) links, or the hosted runtime `.so`: Linux's alone
# c-check: hosted-net.c -DSTANDIN_SHARED_RUNTIME
# Check the hosted network ABI.
set -euo pipefail
kova=$(realpath "$1")
here=$(realpath "$(dirname "$0")")
scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/kova-hosted-net.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
read -r -a cc <<< "${CC:-cc}"
support="$(dirname "$kova")/kova-runtime"

for tier in dev release; do
    opt=-O0
    if [[ $tier == release ]]; then
        opt=-O2
    fi

    args=("$opt" -Wno-psabi -D_GNU_SOURCE -I "$here/../../../lib" "$here/hosted-net.c" -pthread -lm)
    "${cc[@]}" "${args[@]}" -DSTANDIN_SHARED_RUNTIME -Wl,-rpath,"$support" "$support/libkova-runtime-$tier.so" -o "$scratch/net-hosted"
    "$scratch/net-hosted"
done
printf 'hosted net: loopback round trip, watch lifetime and refused status run in both tiers\n'
