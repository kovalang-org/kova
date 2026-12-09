#!/usr/bin/env bash
# needs: cc:cc
# C-linked tests whose roots spawn tasks, beside a root that erases a code
# address to a void pointer: one system-linked image of every root passes in
# both native tiers.
set -euo pipefail
output=$(dirname "$(realpath "$0")")/../../../tools/kova_output.py
kova=$(realpath "$1")
here=$(realpath "$(dirname "$0")")
scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/kova-per-root-tasks.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/pkg/src"
printf 'name = "per_root"\nversion = "0.1.0"\n' >"$scratch/pkg/kova.toml"
cp "$here/per_root_tasks.test.kova" "$scratch/pkg/src/tasks.test.kova"
cp "$here/ptr_code_erasure.test.kova" "$scratch/pkg/src/"
for tier in dev release; do
    flags=(--sanitize) # Force the system-linked test path.
    [[ $tier == release ]] && flags+=(--release)
    "$kova" test "${flags[@]}" "$scratch/pkg" >"$scratch/native"
    python3 -B "$output" "$scratch/native" counts 3 0
done
