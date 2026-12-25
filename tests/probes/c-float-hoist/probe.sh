#!/usr/bin/env bash
# needs: cc:cc ar
set -euo pipefail
kova=$1
unset KOVA_INTERNAL_OPT
cd "$3"
mkdir src
cat >kova.toml <<'TOML'
name = "float_loop"
version = "0.1.0"
TOML
cat >src/float_loop.kova <<'KOVA'
export c struct Terms {
    a: f64,
    b: f64,
    c: f64,
}

export c fn last_term(terms: Terms, passes: usize) f64 {
    var last: f64 = 7.0
    for _ in 0..<passes {
        last = (terms.a + terms.b) + terms.c
    }
    return last
}
KOVA

build_with_hoist() {
    local kind=$1
    KOVA_INTERNAL_OPT_REPORT=1 "$kova" build --release --out-dir="$kind" . 2>report || { cat report >&2; return 1; }
    # The result alone cannot distinguish a hoisted loop from an unchanged one.
    if ! grep -Eq '^opt hoist-invariants: .*, loads [1-9][0-9]*, arithmetic [1-9][0-9]*,' report; then
        printf 'No hoisted float loads and arithmetic in the %s build\n' "$kind" >&2
        cat report >&2
        return 1
    fi
}

build_with_hoist library
cat >host.c <<'C'
#include "float_loop.h"

int main(void) {
    Terms terms = {1e20, -1e20, 1.0};
    return last_term(terms, 4) != 1.0 || last_term(terms, 0) != 7.0;
}
C
read -r -a cc <<< "${CC:-cc}"
"${cc[@]}" -Ilibrary host.c library/libfloat_loop.a -pthread -lm -o host
./host

cat >c.h <<'C'
#include <stddef.h>
static inline size_t passes(void) { return 4; }
C
cat >src/main.kova <<'KOVA'
import c

#c(never_blocks)
fn main() u8 {
    let terms = Terms{ a: 1e20, b: -1e20, c: 1.0 }
    if last_term(terms, c::passes()) != 1.0 || last_term(terms, 0) != 7.0 {
        return 1
    }
    return 0
}
KOVA
build_with_hoist program
./program/float_loop
