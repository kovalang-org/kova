# Wide integers

One [scoreboard](../README.md) program takes `pidigits` or `mulhash`. All four ports run the same algorithms without a big-integer library, and print checksums followed by elapsed kernel nanoseconds. The scoreboard also measures whole-process CPU time. Neither input is in the headline set.

- **`pidigits`** runs the Benchmarks Game's unbounded π spigot for 5,000 digits, including the initial `3`. It keeps the rational interval `[n/t, (n+q)/t]` for the remaining digits. If the two endpoints have the same floor, it emits that digit `d` and updates `n = 10*(n - d*t)` and `q = 10*q`. Otherwise it takes the next term `k` (starting at 1): `n = (2*k+1)*n + (k-1)*q`, `q = k*q`, `t = (2*k+1)*t`. Leading limb prefixes bound the two floors cheaply; if they cannot decide, the port compares the full integers. All three big integers live in one growable array of little-endian limb triples, so each pass reads and updates them together. The checksum is FNV-1a over the numeric digits `0`–`9`, not their ASCII encodings.
- **`mulhash`** streams 100 million words from xorshift64 (shifts 13, 7, 17; seed `88172645463325252`). Each word is used as it is generated, without an input array. Multiply the word by the previous hash XOR a fixed constant and XOR the two halves of the 128-bit product to obtain the next hash. The two checksum fields are the final generator state and the final hash; the latter folds in every word.

| Lane | Big-integer limb arithmetic | Hash product |
|---|---|---|
| [Kova](kova/src/main.kova) | `List` of 32-bit limb triples, with `u64` intermediates and carries | `math::widening_mul` |
| [C](c/main.c) | Growable array of 64-bit limb triples, with `unsigned __int128` intermediates | `unsigned __int128` |
| [Go](go/main.go) | Slice of 64-bit limb triples, with `bits.Mul64`, `bits.Add64` and `bits.Sub64` | `bits.Mul64` |
| [Rust](rust/src/main.rs) | `Vec` of 64-bit limb triples, with `u128` intermediates | `u128` |

Kova has no integer type wider than 64 bits. In `pidigits`, 32-bit limbs take about twice as many limb updates as 64-bit limbs for the same digits, but the small factors let each update fit in one `u64` without splitting or recombining limbs. This was faster than using split 64-bit limbs in Kova. The Kova lane keeps release checks on; only operations that discard bits use wrapping forms.

To measure the cost of splitting arithmetic in C, build with `-DSPLIT_LIMBS` in addition to the usual flags. This matches Kova's 32-bit limbs, 64-bit intermediates and carries without adding Kova's safety checks. It also splits each hash product into four 32-bit partial products and a wrapping multiply. It is not a scoreboard lane.

From the repository root:

```sh
python3 bench/bench.py bench/out/wide-ints-check --kova "$(command -v kova)" --smoke --only wide_ints
```
