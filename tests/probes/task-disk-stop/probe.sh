#!/usr/bin/env bash
# needs: clang python3
# linux-only: epoll, /proc and GNU ld's --wrap
# c-check: disk.c
# c-check: disk.c -DKOVA_INTERNAL_IO_EPOLL
# c-check: disk.c -DKOVA_LIBRARY
# c-check: open.c
# c-check: open.c -DKOVA_INTERNAL_IO_EPOLL
# c-check: open.c -DKOVA_LIBRARY
# c-check: now.c
# c-check: now.c -DKOVA_INTERNAL_IO_EPOLL
# c-check: now.c -DKOVA_LIBRARY
# c-check: print.c
# c-check: stdio.c
# c-check: stdio.c -DKOVA_INTERNAL_IO_EPOLL
# c-check: stdio.c -DKOVA_LIBRARY
# variants: threads epoll library
set -euo pipefail
here=$(dirname "$(realpath "$0")")
flags=()
case $4 in
    epoll) flags=(-DKOVA_INTERNAL_IO_EPOLL) ;;
    library) flags=(-DKOVA_LIBRARY) ;;
esac
clang -std=gnu11 -O2 -Wall -Wextra -Werror -I"$here/../../../lib" \
    "$here/stdio.c" ${flags[@]+"${flags[@]}"} -Wl,--wrap=open -pthread -lm -o "$3/stdio"
for gaps in {0..7}; do "$3/stdio" "$gaps"; done
if [[ $4 == threads ]]; then
    "$3/stdio" limit
    NO_DEV_NULL=1 "$3/stdio" 7
    clang -std=gnu11 -O0 -Wall -Wextra -Werror -I"$here/../../../lib" \
        "$here/print.c" -Wl,--wrap=openat -pthread -lm -o "$3/print"
    "$3/print"
fi
clang -std=gnu11 -O0 -Wall -Wextra -Werror -I"$here/../../../lib" \
    "$here/disk.c" ${flags[@]+"${flags[@]}"} -Wl,--wrap=flock,--wrap=readdir,--wrap=fstat -pthread -lm -o "$3/disk"
python3 -B "$here/check.py" "$3/disk"
clang -std=gnu11 -O2 -Wall -Wextra -Werror -I"$here/../../../lib" \
    "$here/open.c" ${flags[@]+"${flags[@]}"} -Wl,--wrap=openat,--wrap=flock,--wrap=close -pthread -lm -o "$3/open"
"$3/open"
clang -std=gnu11 -O2 -Wall -Wextra -Werror -I"$here/../../../lib" \
    "$here/now.c" ${flags[@]+"${flags[@]}"} -Wl,--wrap=openat,--wrap=syscall,--wrap=preadv2 -pthread -lm -o "$3/now"
mkdir "$3/files"
cd "$3/files"
timeout -k 2s 20s "$3/now"
