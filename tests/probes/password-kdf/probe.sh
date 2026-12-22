#!/usr/bin/env bash
# needs: cc:cc
# linux-only: counts allocations and wipes through GNU ld's --wrap
# std's password hash: RFC 9106's vector, the bounds refused before any allocation, a failed allocation, and that the
# working memory and every tag are wiped before they go.
set -euo pipefail
here=$(dirname -- "$(realpath -- "$0")")
std=$here/../../../lib/std
${CC:-cc} -std=gnu11 -O2 -Wall -Wextra -Werror -I "$std" -Wl,--wrap=malloc,--wrap=free,--wrap=crypto_wipe -o kdf \
    "$here/probe.c" "$std/password_kdf/glue.c" "$std/password_kdf/monocypher/monocypher.c"
./kdf
echo 'password hash: passed'
