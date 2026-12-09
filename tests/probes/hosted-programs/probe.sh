#!/usr/bin/env bash
# needs: cc:cc
# linux-only: runs what the static musl bundle (`kova-runtime/<arch>-linux-musl`) links, or the hosted runtime `.so`: Linux's alone
# Check the hosted lookup ABI.
set -euo pipefail
kova=$(realpath "$1")
here=$(realpath "$(dirname "$0")")
scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/kova-hosted-programs.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
read -r -a cc <<< "${CC:-cc}"
# The hosted runtime whose layouts this compiler sees (`hosted-suffix.h`).
hosted=$("${cc[@]}" -E -P -I "$here/../../../lib" "$here/../static-runtime/hosted-suffix.h" | tr -d '[:space:]')
support="$(dirname "$kova")/kova-runtime"
for mode in dev release; do
    opt=-O0
    if [[ $mode == release ]]; then
        opt=-O2
    fi

    "${cc[@]}" "$opt" -Wno-psabi -I "$here/../../../lib" -D_GNU_SOURCE "$here/hosted-programs.c" -pthread -lm -Wl,-rpath,"$support" \
        "$support/libkova-runtime-$mode$hosted.so" -o "$scratch/runtime-hosted"
    "$scratch/runtime-hosted"
done
printf 'hosted programs: C callers can look up a program by String or slice in both tiers\n'
