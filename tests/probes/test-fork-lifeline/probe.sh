#!/usr/bin/env bash
# needs: python3 ps
set -euo pipefail
here=$(dirname -- "$(realpath -- "$0")")
python3 -EB "$here/test-fork-lifeline.py" "$1" "$3"

if [[ $(uname -s) == Linux ]]; then
    cp "$here/heap-start.test.kova" "$3/heap-start.test.kova"
    cd "$3"
    # A reservation option makes each test report its own allocator startup.
    # Exercise the huge-page option without using the pool.
    for reserve in mimalloc_reserve_os_memory=1M MIMALLOC_RESERVE_HUGE_OS_PAGES=0; do
        status=0
        env mimalloc_verbose=1 "$reserve" "$1" test heap-start.test.kova > heap.out || status=$?
        [[ $status == 1 ]]
        [[ $(grep -c 'mimalloc: process init:' heap.out) == 2 ]]
        grep -Fq '2 tests: 0 passed, 2 failed' heap.out
    done
fi
