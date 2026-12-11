#!/usr/bin/env bash
# needs: clang diff ar
# linux-only: builds its C library under the sanitizer too, which kova makes for Linux alone
set -e
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/c-ring

cp -r "$here/../../cases/c-abi/c_ring" "$work"
export CC=clang
for tier in dev release; do
    flags=(); [[ $tier == dev ]] || flags+=(--release)
    "$kova" test ${flags[@]+"${flags[@]}"} --sanitize "$work" >"$work/sanitized.tests"
    "$kova" test ${flags[@]+"${flags[@]}"} --internal-checked-heap "$work" >"$work/native.tests"
    diff -u "$work/sanitized.tests" "$work/native.tests"
    mkdir -p "$work/$tier/sanitized" "$work/$tier/native"
    for route in sanitized native; do (
        cd "$work/$tier/$route"
        if [[ $route == sanitized ]]; then
            mode=(--sanitize)
            sanitize=(-fsanitize=address,undefined -fno-sanitize-recover=all)
        else
            # The install has no runtime for a library under the checking heap: refused.
            status=0
            "$kova" build --out-dir=. ${flags[@]+"${flags[@]}"} --internal-checked-heap "$work" >refused.out 2>&1 || status=$?
            [[ $status == 1 ]]
            grep -q 'error\[not-supported\]: kova builds no C library' refused.out
            mode=()
            sanitize=()
        fi
        "$kova" build --out-dir=. ${flags[@]+"${flags[@]}"} ${mode[@]+"${mode[@]}"} "$work"
        clang ${sanitize[@]+"${sanitize[@]}"} -Wall -Wextra -Werror -I. "$work/host.c" ./libring.a -pthread -lm -o host
        ./host >host.out 2>host.err
    ); done
    for file in ring.h host.out host.err; do
        diff -u "$work/$tier/sanitized/$file" "$work/$tier/native/$file"
    done
done
