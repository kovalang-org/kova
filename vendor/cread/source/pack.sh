#!/bin/sh
# Zig uses cache paths for archive members and worker-dependent numbers for
# compiler-rt's local anonymous constants. Keep the symbol and section order.
set -eu
export LC_ALL=C
prefix=$1
set -- $("${prefix}ar" t raw.a)
test "$#" = 2 && test "${1##*/}" = kova_cread_zcu.o && test "${2##*/}" = compiler_rt.o || exit 1
"${prefix}ar" pP raw.a "$1" > kova_cread_zcu.o
"${prefix}ar" pP raw.a "$2" > support.o
"${prefix}nm" -p support.o | awk '$2 == "r" && $3 ~ /^\.L__anon_[0-9]+$/ { print $3, ".L__anon_" ++i }' > symbols
"${prefix}objdump" -h support.o | awk '$2 ~ /^\.rodata\.\.L__anon_[0-9]+$/ {
    print "--rename-section", $2 "=.rodata..L__anon_" ++i
}' > sections
"${prefix}objcopy" --redefine-syms=symbols @sections support.o compiler_rt.o
"${prefix}ar" rcsD libkova_cread.a kova_cread_zcu.o compiler_rt.o
