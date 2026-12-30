#!/usr/bin/env bash
# needs: clang
# linux-only: glibc's b64_pton and TEMP_FAILURE_RETRY stand in for Bionic's
set -eu
here=$(dirname "$(realpath "$0")")
clang -D_GNU_SOURCE -std=gnu11 -O2 -Wall -Wextra -Werror -I"$here/../../../lib" "$here/store.c" -pthread -lm -lresolv -o store
./store
