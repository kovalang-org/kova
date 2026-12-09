#!/usr/bin/env bash
# needs: cc:cc sh
set -e
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/child-pid-detach

mkdir "$work"
cp "$here/child_pid_detach.test.kova" "$work/"
"$kova" test --release --internal-checked-heap "$work/child_pid_detach.test.kova" >"$work/hosted.out"
"$kova" test --release --sanitize "$work/child_pid_detach.test.kova" >"$work/system.out"
diff -u "$work/system.out" "$work/hosted.out"
cat "$work/system.out"
