#!/usr/bin/env bash
# needs: cc:clang
# linux-only: Linux's kernel or C library: glibc's `program_invocation_name`
set -e
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/container-drop
read -r -a cc_words <<< "${CC:-}"
abi_cc=${cc_words[0]:-clang}

mkdir -p "$work/pkg"
cp "$here/container_drop.kova" "$work/pkg/main.kova"
"$abi_cc" -Wall -Wextra -Werror -shared -fPIC "$here/drop-stack.c" -o "$work/stack.so"
for tier in dev release; do
    flags=(); [[ $tier == dev ]] || flags+=(--release)
    LD_PRELOAD="$work/stack.so" "$kova" run --internal-checked-heap ${flags[@]+"${flags[@]}"} "$work/pkg/main.kova" 2>"$work/run.err" || { cat "$work/run.err" >&2; exit 1; }
    grep -Fx "drop stack: 512 KiB" "$work/run.err"
done
