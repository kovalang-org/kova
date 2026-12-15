# Transcendental math

One [scoreboard](../README.md) program takes `blackscholes`, `softmax` or `trig`. Kova uses `std::math`, C uses `<math.h>` and the system libm (Clang `-O2`, no fast math), Go uses `math`, and Rust uses the `f64` methods. None of these inputs is in the headline set.

Each port builds the same batch of `f64` inputs before timing and walks it repeatedly, so input generation is not part of the kernel time and the batch fits in cache. Each draw uses xorshift32 (shifts 13, 17, 5; seed `0x12345678`), divided by `2^32` to give a value in `[0, 1)`. The input digest XORs each raw 32-bit draw into the 64-bit FNV-1a offset basis and multiplies the running value by the FNV prime, wrapping at 64 bits.

| Input | Timed work | Two checksum sums |
|---|---|---|
| `blackscholes` | Price calls and puts over 8,192 contracts for 1,220 passes (~10 million contract pairs). Spot and strike are in `[50, 150)`, years in `[0.25, 4.25)`, rate 5% and volatility 20%. The normal CDF uses PARSEC's polynomial and an `exp`, not `erf`. | Call and put price totals, rounded to whole units. |
| `softmax` | 32 rows of 1,000 logits in `[-10, 10)` for 1,600 passes (51.2 million `exp` calls). Subtract each row's maximum before taking `exp`, sum the weights, then multiply by the reciprocal of their sum. Reuse one row of scratch space. | Total probability mass and the sum of squared probabilities. The latter checks more than the invariant that each row sums to one. |
| `trig` | 8,192 argument pairs for 2,800 passes (~46 million calls). Both arguments are drawn from `[-scale, scale)`; the scale cycles through 0.5, 1,000 and 1,000,000 by pair. Sine and cosine get independent arguments, so no lane can share their argument reduction. | Separate sine and cosine totals. |

For the softmax row maximum, Kova uses `row.max()`, C reduces with `fmax`, Rust uses `Iterator::reduce(f64::max)`, and Go uses a plain comparison loop (faster here than `slices.Max`). The logits are finite, so differences in how these forms handle NaN are not exercised. Clang and rustc can vectorize these reductions without fast math or explicit SIMD.

`softmax` and `trig` round their totals to three decimal places and print them as integer thousandths. All lanes print the input digest, both rounded results and elapsed kernel nanoseconds on one line. The shared oracle ignores last-bit differences in the functions, not differences in the rounded sums. The scoreboard also measures whole-process CPU time, which includes setup.

From the repository root:

```sh
python3 bench/bench.py bench/out/math-fns-check --kova "$(command -v kova)" --smoke --only math_fns
```

## Compare the same libm

On x86-64 Linux, build the C port twice with the same compiler flags. The second build takes `exp`, `log`, `sin` and `cos` from the exact archive that the same Kova installation links into the pure benchmark executable. No libm code is rebuilt. The system C library and the C port's `sqrt` and `fmax` are unchanged. This is a whole-kernel diagnostic, not a scoreboard lane or an isolated timing of the math functions.

```sh
bindir=$(dirname "$(realpath "$(command -v kova)")")
scratch=$(mktemp -d)
set -- --no-default-config -march=x86-64 -std=gnu11 -O2 -ffp-contract=off
clang "$@" bench/math_fns/c/main.c -lm -o "$scratch/math_fns_system"
clang "$@" -DKOVA_LIBM bench/math_fns/c/main.c \
  "$bindir/kova-runtime/x86_64-linux-musl/libkova-std.a" -lm -o "$scratch/math_fns_bundled"
"$scratch/math_fns_system" trig
"$scratch/math_fns_bundled" trig
```
