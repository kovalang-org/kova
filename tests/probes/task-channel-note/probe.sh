#!/usr/bin/env bash
# needs: clang
set -euo pipefail
here=$(dirname -- "$(realpath -- "$0")")
if [[ $(uname -s) != Linux ]]; then exit 0; fi
clang -std=gnu11 -O2 -Wall -Wextra -Werror -I"$here/../../../lib" \
    "$here/handoff.c" -pthread -lm -o "$3/handoff"
timeout -k 2s 10s "$3/handoff"
