#!/usr/bin/env bash
# requires (threaded): kova-threads
# needs: awk python3 taskset loopback
# linux-only: Linux's epoll I/O backend and its fixtures (`sys/epoll.h`, `/proc`, GNU ld's `--wrap`)
# variants: threaded normal error trace-build
set -euo pipefail
here=$(dirname "$(realpath "$0")")
mkdir pkg
cp "$here/main.kova" pkg/epoll_live.kova
flags=(--release --internal-checked-heap)
kova=$1
case $4 in
    threaded) kova=${kova%/*}/kova-threads ;;
    trace-build) flags=() ;;
esac
timeout -k 2s 75s "$kova" build --out-dir=. ${flags[@]+"${flags[@]}"} pkg/epoll_live.kova
# The driver checks the one-worker registration layout.
one_cpu=$(awk '/^Cpus_allowed_list:/ {split($2, a, /[-,]/); print a[1]}' /proc/self/status)
# Above the driver's own program deadline plus its separate reap budget after a panic.
timeout -k 2s 20s taskset -c "$one_cpu" python3 -B "$here/drive.py" ./epoll_live "$4"
