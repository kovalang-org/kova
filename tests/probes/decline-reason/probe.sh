#!/usr/bin/env bash
# needs: clang
# x86-64-only: x86-64's 2 GiB frame and value limits (arm64's frame limit is the compiler's for now, `error[not-supported]`)
# A frame or a value past what x86-64 code addresses is refused as a limit of
# the target, before any link or run: tests, `run` and `build` alike, in both
# tiers, with no test run and no executable written.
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
mapfile -t expected < "$here/expected.txt"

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
        [[ $status == 1 ]] || fail "$mode $runtime test: expected the x86-64 stack-frame limit (exit 1), got $status"
        [[ ! -s $work/test.out ]] || fail "$mode $runtime test: a test ran"
        [[ $(cat "$work/test.err") == "${expected[0]}" ]] || fail "$mode $runtime test: expected ${expected[0]}"
        for command in run build; do
            status=0
            output_flags=(); [[ $command != build ]] || output_flags=(--out-dir=../out)
            (cd "$work/program" && "$kova" "$command" "$runtime" ${flags[@]+"${flags[@]}"} ${output_flags[@]+"${output_flags[@]}"}) >"$work/program.out" 2>&1 || status=$?
            cat "$work/program.out"
            [[ $status == 1 ]] || fail "$mode $runtime $command: expected the x86-64 stack-frame limit (exit 1), got $status"
            [[ ! -e $work/out/decline_program ]] || fail "$mode $runtime $command: wrote an executable"
            [[ $(cat "$work/program.out") == "${expected[0]}" ]] || fail "$mode $runtime $command: expected ${expected[0]}"
        done
    done
done

# The large record is borrowed, so no large stack frame is needed; an export
# that takes it is still past the target's displacements in both tiers.
mkdir -p "$work/wide_field" "$work/field_out"
cp "$here/wide_field.kova" "$work/wide_field/main.kova"
for tier in dev release; do
    flags=()
    [[ $tier != release ]] || flags=(--release)
    status=0
    (cd "$work/field_out" && "$kova" build --out-dir=. ${flags[@]+"${flags[@]}"} ../wide_field/main.kova) >"$work/field.out" 2>&1 || status=$?
    cat "$work/field.out"
    [[ $status == 1 ]] || fail "$tier: expected the x86-64 value limit (exit 1), got $status"
    [[ $(cat "$work/field.out") == "${expected[1]}" ]] || fail "$tier: expected ${expected[1]}"
done
