#!/usr/bin/env bash
# needs: clang python3
# linux-only: epoll, /proc and GNU ld's --wrap
# c-check: disk.c
# c-check: disk.c -DKOVA_INTERNAL_IO_EPOLL
# c-check: disk.c -DKOVA_LIBRARY
# c-check: open.c
# c-check: open.c -DKOVA_INTERNAL_IO_EPOLL
# c-check: open.c -DKOVA_LIBRARY
# variants: threads epoll library
set -euo pipefail
here=$(dirname "$(realpath "$0")")
flags=()
case $4 in
    epoll) flags=(-DKOVA_INTERNAL_IO_EPOLL) ;;
    library) flags=(-DKOVA_LIBRARY) ;;
esac
clang -std=gnu11 -O0 -Wall -Wextra -Werror -I"$here/../../../lib" \
    "$here/disk.c" ${flags[@]+"${flags[@]}"} -Wl,--wrap=flock,--wrap=readdir,--wrap=fstat -pthread -lm -o "$3/disk"
python3 -B "$here/check.py" "$3/disk"
clang -std=gnu11 -O2 -Wall -Wextra -Werror -I"$here/../../../lib" \
    "$here/open.c" ${flags[@]+"${flags[@]}"} -Wl,--wrap=openat,--wrap=flock,--wrap=close -pthread -lm -o "$3/open"
"$3/open"
