#!/usr/bin/env bash
# needs: cc:cc sleep
# linux-only: runs what the static musl bundle (`kova-runtime/<arch>-linux-musl`) links, or the hosted runtime `.so`: Linux's alone
# c-check: hosted-rest.c -DSTANDIN_SHARED_RUNTIME
# c-check: hosted-rest.c -DSTANDIN_SHARED_RUNTIME -DKOVA_TRACE=1
# Check the hosted runtime ABI with a C caller.
set -euo pipefail
kova=$(realpath "$1")
here=$(realpath "$(dirname "$0")")
scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/kova-hosted-rest.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
read -r -a cc <<< "${CC:-cc}"
support="$(dirname "$kova")/kova-runtime"
for mode in dev release; do
    # Match the installed runtime's private task and simulated child layout.
    flags=(-O0 -DKOVA_TRACE=1)
    if [[ $mode == release ]]; then
        flags=(-O2)
    fi

    "${cc[@]}" "${flags[@]}" -DSTANDIN_SHARED_RUNTIME -Wno-psabi -D_GNU_SOURCE -I "$here/../../../lib" "$here/hosted-rest.c" -pthread -lm -Wl,-rpath,"$support" \
        "$support/libkova-runtime-$mode.so" -o "$scratch/runtime-hosted"
    "$scratch/runtime-hosted"
done
printf 'hosted rest: process launch, child signal, simulated arguments and signal wakeup, channel completion, deadline narrowing and terminal open run in both tiers\n'
