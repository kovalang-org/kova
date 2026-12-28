#!/usr/bin/env bash
# needs: clang
# A frame past the displacement limit is refused before any link or run:
# tests, `run` and `build` alike, in both tiers.
set -e
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/decline-reason

mkdir -p "$work/tests/src" "$work/program/src" "$work/out"
for pkg in tests program; do
    printf 'name = "decline_%s"\nversion = "0.1.0"\n' "$pkg" >"$work/$pkg/kova.toml"
done
cp "$here/decline_reason.test.kova" "$here/decline_written.test.kova" "$here/oversized_frame.kova" "$work/tests/src/"
cp "$here/decline_program.kova" "$work/program/src/main.kova"
cp "$here/oversized_frame.kova" "$work/program/src/"
arch=x86-64
case $(uname -m) in
    aarch64 | arm64) arch=arm64 ;;
esac
expected() {
    sed -n "${1}s/x86-64/$arch/p" "$here/expected.txt"
}
frame=$(expected 1)

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

for runtime in --sanitize --internal-checked-heap; do
    for mode in dev release; do
        flags=()
        [[ $mode != release ]] || flags+=(--release)
        status=0
        (cd "$work/tests" && "$kova" test "$runtime" ${flags[@]+"${flags[@]}"}) >"$work/test.out" 2>"$work/test.err" || status=$?
        cat "$work/test.out" "$work/test.err"
        [[ $status == 1 ]] || fail "$mode $runtime test: expected the stack-frame limit (exit 1), got $status"
        [[ ! -s $work/test.out ]] || fail "$mode $runtime test: a test ran"
        [[ $(cat "$work/test.err") == "$frame" ]] || fail "$mode $runtime test: expected $frame"
        for command in run build; do
            status=0
            output_flags=(); [[ $command != build ]] || output_flags=(--out-dir=../out)
            (cd "$work/program" && "$kova" "$command" "$runtime" ${flags[@]+"${flags[@]}"} ${output_flags[@]+"${output_flags[@]}"}) >"$work/program.out" 2>&1 || status=$?
            cat "$work/program.out"
            [[ $status == 1 ]] || fail "$mode $runtime $command: expected the stack-frame limit (exit 1), got $status"
            [[ ! -e $work/out/decline_program ]] || fail "$mode $runtime $command: wrote an executable"
            [[ $(cat "$work/program.out") == "$frame" ]] || fail "$mode $runtime $command: expected $frame"
        done
    done
done

# Borrowing a record and cleaning up a List both need the native extent,
# even when no large stack slot is needed.
mkdir -p "$work/field_out"
line=1
for case in wide_field wide_item wide_tags; do
    line=$((line + 1))
    value=$(expected "$line")
    mkdir -p "$work/$case"
    cp "$here/$case.kova" "$work/$case/main.kova"
    for tier in dev release; do
        flags=()
        [[ $tier != release ]] || flags=(--release)
        status=0
        (cd "$work/field_out" && "$kova" build --out-dir=. ${flags[@]+"${flags[@]}"} "../$case/main.kova") >"$work/field.out" 2>&1 || status=$?
        cat "$work/field.out"
        [[ $status == 1 ]] || fail "$case $tier: expected the value limit (exit 1), got $status"
        [[ $(cat "$work/field.out") == "$value" ]] || fail "$case $tier: expected $value"
    done
done
