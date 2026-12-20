#!/usr/bin/env bash
# Linux x86-64, from the repository root: overflow.sh ZIG_KOVA RELEASE_KOVA
# Pin the initial stack between the two recursion thresholds that the old
# server frames gave. Without setarch and a small, fixed environment the
# kernel's stack gap and the caller's environment can hide the difference.
set -eu
zig=$(realpath "$1")
port=$(realpath "$2")
bin=$(dirname "$zig")
std=$PWD/lib/std
id=$(od -An -v -tx1 -j8 -N32 "$bin/kova-runtime/x86_64-linux-musl/runtime-dev.idx" | tr -d ' \n')
work=$(mktemp -d)
case_dir=$PWD/tests/cases/tooling/dev_trace_overflow
trap 'rm -rf "$work"' EXIT
# Keep the fixed-size I/O fiber for this exact stack comparison. The case
# normally uses a CPU worker, whose thread stack also contains native TLS
# and therefore has a different usable size in each compiler.
cp "$case_dir/deep.kova" "$work/"
sed '/let cpu = io.cpu()/d; s/taskgroup (cpu)/taskgroup (io)/' \
    "$case_dir/deep.test.kova" >"$work/deep.test.kova"
cd "$work"
ulimit -Ss 8192
frames() { awk '/in depth .*deep.kova:10:12/ {print $NF}' "$1"; }
for compiler in "$zig" "$port"; do
    status=0
    env -i HOME="$HOME" PATH=/usr/bin PAD="$(printf '%2048s' '')" \
        KOVA_SELFHOST_RUNTIME_ID="$id" KOVA_SELFHOST_RUNTIME_BIN="$bin" \
        KOVA_SELFHOST_STD_SOURCE="$std" KOVA_SELFHOST_STD_PREFIX="$bin/kova-runtime/std-prefix.image" \
        setarch -R "$compiler" test deep.test.kova >out || status=$?
    test "$status" = 1
    diff -u <(frames "$case_dir/expected.txt") <(frames out)
done
