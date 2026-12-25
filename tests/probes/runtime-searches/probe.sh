#!/usr/bin/env bash
# needs: cc:cc
# The runtime's byte, substring and literal-set searches, its byte comparison, its byte moves and its byte fills agree
# with byte loops at every alignment, length and page edge and over random ranges. The tests
# (`lib/runtime/core/*_test.c`) compile those headers alone, with this processor's own versions, at the installed
# runtimes' -O2 and a sanitized development build's -O0.
set -euo pipefail
runtime=$(dirname -- "$(realpath -- "$0")")/../../../lib/runtime
case $(uname -m) in
    x86_64) arch=x86_64 ;;
    aarch64 | arm64) arch=arm64 ;;
    *) echo "no runtime searches for $(uname -m)" >&2; exit 1 ;;
esac
# The tests include the processor's file by a name of its own where the common header has the same one.
cp "$runtime"/arch/$arch/find_byte.h "$runtime"/core/{find,teddy,compare,move,fill}.h .
cp "$runtime"/arch/$arch/teddy.h teddy_arch.h
cp "$runtime"/arch/$arch/compare.h compare_arch.h
cp "$runtime"/arch/$arch/fill.h fill_arch.h
for name in find teddy compare move fill; do
    cp "$runtime/core/${name}_test.c" .
    for opt in -O0 -O2; do
        ${CC:-cc} -std=gnu11 $opt -Wall -Wextra -Werror -o "$name$opt" "${name}_test.c"
        "./$name$opt"
        echo "$name $opt: passed"
    done
done
