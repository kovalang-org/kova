#!/usr/bin/env bash
# needs: cc ar nm
# linux-only: checks local text symbols in ELF libraries with GNU nm
set -euo pipefail
kova=$1
cd "$3"
mkdir src
cat >kova.toml <<'TOML'
name = "series"
version = "0.1.0"
TOML

# Recursion keeps a body out of line. Give it the same name in both libraries
# but different results, so the host checks that each call binds locally.
for seed in 1 2; do
    cat >src/series.kova <<KOVA
export c fn series_$seed(n: u32) u32 {
    return fib(n)
}

fn fib(n: u32) u32 {
    if n < 2 {
        return $seed
    }
    return fib(n - 1) + fib(n - 2)
}
KOVA
    "$kova" build --release --out-dir="$seed" .
    for lib in "$seed"/libseries.{a,so}; do
        nm --defined-only "$lib" | grep ' t series::fib$'
    done
done

cat >host.c <<'C'
#include <stdint.h>
uint32_t series_1(uint32_t);
uint32_t series_2(uint32_t);
int main(void) {
    return series_1(5) != 8 || series_2(5) != 16;
}
C
cc host.c 1/libseries.a 2/libseries.a -pthread -lm -o host
./host
