#!/usr/bin/env bash
# needs: cc:cc
read -r -a cc_words <<< "${CC:-}"
set -- "$1" "${cc_words[0]:-cc}"
output=$(dirname "$(realpath "$0")")/../../../tools/kova_output.py
# Run the same guarded call directly and through Clang's sanitizers. A local
# strlen replacement or a preload (which can sit behind the sanitizer) runs:
# the compiled code keeps no copied receiver that a trusted strlen reads.
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
fixture=$here/../../cases/c-abi/c_pointers
scratch=$(mktemp -d "$TMPDIR"/kova-guarded-strlen.XXXXXX)
trap 'rm -rf "$scratch"' EXIT
pkg=$scratch/pkg
mkdir -p "$pkg/src"
cp "$fixture/c.h" "$fixture/kova.toml" "$pkg/"
cp "$fixture/src/handles.test.kova" "$pkg/src/"
cat >"$scratch/replace.c" <<'C'
#include <stddef.h>
// Interposition can reach this function before the sanitizer initializes.
#ifdef __clang__
__attribute__((disable_sanitizer_instrumentation))
#endif
size_t strlen(const char *p) {
    const volatile char *s = p;
    size_t n = 0;
    while (s[n]) ++n;
    return n;
}
C
"${2:-cc}" -shared -fPIC -fno-builtin -o "$scratch/replace.so" "$scratch/replace.c"
args=(test --seed=7 '--internal-test=a lock mut lets C change the handle, and a lock reads it')
expect_pass() {
    "$@" >"$scratch/out" 2>"$scratch/err" || { cat "$scratch/out" "$scratch/err"; return 1; }
    python3 -B "$output" "$scratch/out" counts 1
}
runtimes=('' --internal-checked-heap)
if command -v clang >/dev/null; then
    runtimes+=(--sanitize --sanitize=thread)
fi
for tier in dev release; do
    flags=()
    [[ $tier != release ]] || flags+=(--release)
    for runtime in "${runtimes[@]}"; do
        cmd=("$kova" "${args[@]}" ${flags[@]+"${flags[@]}"})
        [[ -z $runtime ]] || cmd+=("$runtime")
        cmd+=("$pkg")
        expect_pass env LD_PRELOAD="$scratch/replace.so" "${cmd[@]}"
        cp "$scratch/replace.c" "$pkg/replace.c"
        printf '\n[c]\nsources = ["replace.c"]\n' >>"$pkg/kova.toml"
        expect_pass "${cmd[@]}"
        cp "$fixture/kova.toml" "$pkg/"
        rm "$pkg/replace.c"
    done
done
