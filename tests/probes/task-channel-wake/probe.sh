#!/usr/bin/env bash
# needs: clang taskset
# linux-only: Linux's kernel or C library: `taskset` and CPU affinity
set -euo pipefail
here=$(dirname -- "$(realpath -- "$0")")
if [[ $(uname -s) != Linux ]]; then exit 0; fi
clang -std=gnu11 -O2 -Wall -Wextra -Werror -I"$here/../../../lib" \
    "$here/after_drop.c" -pthread -lm -o "$3/after_drop"
# The first CPU this probe may run on, for the single-CPU runs.
cpu=$(taskset -pc $$ | sed 's/.*: //; s/[-,].*//')
for _ in 1 2 3; do timeout -k 2s 10s taskset -c "$cpu" "$3/after_drop" one; done
if [[ $(nproc) -gt 1 ]]; then timeout -k 2s 10s "$3/after_drop" many; fi
clang -std=gnu11 -O1 -g -fsanitize=thread -Wall -Wextra -Werror -I"$here/../../../lib" \
    "$here/after_drop.c" -pthread -lm -o "$3/after_drop_tsan"
timeout -k 2s 30s taskset -c "$cpu" "$3/after_drop_tsan" one
if [[ $(nproc) -gt 1 ]]; then timeout -k 2s 30s "$3/after_drop_tsan" many; fi
# Traffic on one CPU, where every wake decided under a lock waits for its release.
clang -std=gnu11 -O2 -Wall -Wextra -Werror -I"$here/../../../lib" \
    "$here/traffic.c" -pthread -lm -o "$3/traffic"
timeout -k 2s 20s taskset -c "$cpu" "$3/traffic" 4
clang -std=gnu11 -O1 -g -fsanitize=thread -Wall -Wextra -Werror -I"$here/../../../lib" \
    "$here/traffic.c" -pthread -lm -o "$3/traffic_tsan"
timeout -k 2s 30s taskset -c "$cpu" "$3/traffic_tsan" 1
