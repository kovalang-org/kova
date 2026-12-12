#!/usr/bin/env bash
# needs:
set -euo pipefail
output=$(dirname "$(realpath "$0")")/../../../tools/kova_output.py
here=$(dirname "$0")
exe="./local kova's"
pkg="./seed repro's \$(exit 88)"
ln -s "$1" "$exe"
mkdir -p "$pkg/src"
printf 'name = "replay"\nversion = "0.1.0"\n' > "$pkg/kova.toml"
cp "$here/replay.test.kova" "$pkg/src/"
printf 'test "another file must not run" {}\n' > "$pkg/src/other.test.kova"

run_failed() {
    local status=0
    "$exe" test "$@" "$pkg" >original 2>diagnostics || status=$?
    [[ $status == 1 ]]
}

run_failed --release --seed=17 "--name=stdout doesn't match"
grep -F 'panic: expect_equal failed:' original
grep -Fx '      seed: 17' original
replay=$(python3 -B "$output" original replay)
[[ $replay == *' test --release --name='* && $replay == *' --seed=17 '* && $replay == *"/src/replay.test.kova'" ]]
status=0
sh -c "$replay" >replayed || status=$?
[[ $status == 1 ]]
diff -u <(sed '$d' original) <(sed '$d' replayed)
[[ $(<replayed) != *'another file'* ]]

run_failed --internal-checked-heap --seed=41 --name='times out' --internal-test-timeout=1
grep -F 'test timed out' original
grep -Fx '      seed: 41' original
replay=$(python3 -B "$output" original replay)
[[ $replay != *--internal-* && $replay == *' --seed=41 '* && $replay == *"/src/replay.test.kova'" ]]

# A test without a World prints no seed, but its replay hashes with the run's.
run_failed --seed=7 --name='no world'
[[ $(<original) != *'seed:'* ]]
replay=$(python3 -B "$output" original replay)
[[ $replay == *" --name='no world' "* && $replay == *' --seed=7 '* ]]
status=0
sh -c "$replay" >replayed || status=$?
[[ $status == 1 ]]
diff -u <(sed '$d' original) <(sed '$d' replayed)
