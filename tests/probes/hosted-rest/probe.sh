#!/usr/bin/env bash
# needs: cc:cc sleep
# linux-only: runs what the static musl bundle (`kova-runtime/<arch>-linux-musl`) links, or the hosted runtime `.so`: Linux's alone
# c-check: hosted-rest.c
# c-check: hosted-rest.c -DKOVA_TRACE=1
# Check the hosted runtime ABI with a C caller.
set -euo pipefail
kova=$(realpath "$1")
here=$(realpath "$(dirname "$0")")
scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/kova-hosted-rest.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
read -r -a cc <<< "${CC:-cc}"
# The hosted runtime whose layouts this compiler sees (`hosted-suffix.h`).
hosted=$("${cc[@]}" -E -P -I "$here/../../../lib" "$here/../static-runtime/hosted-suffix.h" | tr -d '[:space:]')
support="$(dirname "$kova")/kova-runtime"
for mode in dev release; do
    # Match the installed runtime's private task and simulated child layout.
    flags=(-O0 -DKOVA_TRACE=1)
    if [[ $mode == release ]]; then
        flags=(-O2)
    fi

    "${cc[@]}" "${flags[@]}" -Wno-psabi -D_GNU_SOURCE -I "$here/../../../lib" "$here/hosted-rest.c" -pthread -lm -Wl,-rpath,"$support" \
        "$support/libkova-runtime-$mode$hosted.so" -o "$scratch/runtime-hosted"
    "$scratch/runtime-hosted"
done
printf 'hosted rest: process launch, child signal, simulated arguments and signal wakeup, channel completion, deadline narrowing and terminal open run in both tiers\n'
