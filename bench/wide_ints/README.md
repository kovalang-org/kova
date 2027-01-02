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

The Kova `pidigits` lane uses 32-bit limbs. They take about twice as many limb updates as 64-bit limbs for the same digits, but the small factors let each update fit in one `u64` without splitting or recombining limbs. This was faster than using split 64-bit limbs in Kova. The Kova lane keeps release checks on; only operations that discard bits use wrapping forms.

To measure the cost of splitting arithmetic in C, build with `-DSPLIT_LIMBS` in addition to the usual flags. This matches Kova's 32-bit limbs, 64-bit intermediates and carries without adding Kova's safety checks. It also splits each hash product into four 32-bit partial products and a wrapping multiply. It is not a scoreboard lane.

From the repository root:

```sh
python3 bench/bench.py bench/out/wide-ints-check --kova "$(command -v kova)" --smoke --only wide_ints
```

## Checking word arithmetic on another target

The `wide_words_*` cases in `tests/cases/native` fold each word of each result into a digest. `python3 bench/wide_ints/portable.py` computes the reference digests with Python integers. The cases cover every shift amount, values around powers of two, and 100,000 random pairs per width and sign. The cast matrix has separate expectations for 32-bit and 64-bit pointers.

For a full run, switch all four arithmetic cases to ten million pairs. Both expected digests are in each case. This command edits the iteration counts in the checkout; switch them back after running the target's case lane in development and release. For example, to run the full browser replay (Node, Chrome and Firefox):

```sh
python3 bench/wide_ints/portable.py --set-count 10000000
python3 bench/wide_ints/browser_words.py kova-out/compiler/bin/kova
python3 bench/wide_ints/portable.py --set-count 100000
```

To recompute the full reference digests instead of switching cases, run `python3 bench/wide_ints/portable.py 10000000`.

## Extended comparison

Selecting `--smoke --only wide_ints` also checks five ports of both the limb program above and a second program for fixed-width arithmetic. This does not add rows or weight to the scoreboard. An unfiltered scoreboard smoke run needs no extra dependencies. To check just the five ports, run `python3 bench/wide_ints/peers/run.py OUT` with a fresh output directory. Add `--v3` for x86-64-v3 or `--full` for the full pass counts. By default the limb inputs run in full and each fixed-width row runs three passes.

Use Clang 23.1.8 with libstdc++, Zig 0.17.1, Rust and Cargo 1.101.0, and Go 1.27.5 on `PATH`. Fetch the dependencies once:

```sh
git clone --branch v0.16.1 --single-branch https://github.com/chfast/intx.git bench/out/intx
export INTX_INCLUDE="$PWD/bench/out/intx/include"
cargo fetch --locked --manifest-path bench/wide_ints/peers/Cargo.toml
go -C bench/wide_ints/peers mod download github.com/holiman/uint256
```

The runner checks the intx header digest. Cargo locks ruint 1.21.1; Go pins holiman/uint256 v1.3.2. The [C++20 source](peers/main.cpp) builds twice with Clang `-O3`: once with `unsigned __int128` and `unsigned _BitInt(256)`, once with intx, including its double-width product and division. The latter also builds the limb program as C++ with `intx::uint128`. [Zig](peers/main.zig) uses `ReleaseFast` with explicit overflow checks on checked operations. [Rust](peers/main.rs) uses `cargo build --release`, native `u128`, and ruint for wider operations. [Go](peers/main.go) uses `go build`, `math/bits` for pairs of words and uint256 for wider products, division of those products and text at both widths. Each build targets baseline x86-64 unless `--v3` is given.

[The input generator and Python integer oracle](peers/cases.py) define every row. Each executable takes `OP BITS CHAINS PASSES`, reads 256 triples of little-endian integers from stdin followed by the interpreter bytecode, and prints a decimal checksum. Each pass traverses the same triples. A final state alone can forget almost all the work: for example, a quotient of zero resets a chain. Each chain also keeps a 64-bit trace, initially zero. For each result, multiply the trace by 33 and add all the result’s 64-bit words, wrapping. XOR the trace into the low word of the final state, then fold every word of every state, low word first, with the FNV-style checksum in the oracle. Timings include this work. The trace covers each trade’s reserve XOR, each interpreter output, each ledger group’s total XOR mean and every arithmetic or text result.

- `ledger`: 256 signed prices at six fractional places times positive quantities, then total and weighted mean in signed 128-bit arithmetic, division toward zero. Quantities are below a billion, so their sum fits one word. The next group uses the previous result's low 16 bits. Totals fit 38 decimal digits.
- `swap`: alternating directions in a constant-product pool, initially one million and two million tokens with 18 decimals. Each transfer pays 0.3% and rounds output down. Transfers are below 1,000 tokens. The product before division is exact. Both fee-adjusted amounts and reserves fit two words, as does the denominator; the product fits 256 bits. This exercises short operands, not a full 512-bit numerator.
- `evm`: a stack machine starts with the previous output and executes 21 instructions per triple, including wrapping ADD, MUL, left shift, unsigned DIV, MOD, less-than, and MULMOD with a 512-bit intermediate. The three random arguments occupy four words each. DIV and MOD often have a dividend below the divisor; MULMOD reduces a double-width product. Divisors are nonzero and shift counts are reduced modulo 256.
- `decimal`, `hex`: format an unsigned value without leading zeros, parse it back and add the digit count, excluding any prefix. Rust and Zig use standard formatting and parsing, intx and Go their library conversions. Clang's extended types have no standard conversion, so the port prints in word-sized groups and parses digits directly.
- Arithmetic loops: one dependency chain for latency or four interleaved chains for throughput, with equal operation counts. Each step XORs the first input into the state before the operation. `less` returns an all-ones or zero mask. `div64`, `div128` and `div256` describe the divisor's value range, not a different static type. `muldiv` and `mulmod` retain the full intermediate; `muldiv` inputs guarantee the quotient fits. Add, subtract, multiply and shift discard high bits. Separate `checked_` rows stop on overflow; their operands are bounded so the checks succeed. Checked addition uses two operands of at most width minus one bits. Checked subtraction sets the left top bit and clears the right one. Checked multiplication shifts the left operand down by half the width and reads a half-width value in a full-width field. Only the left bound is visible to the compiler. Compare lanes within a row, not checked times against wrapping times with different inputs.

### Division inputs

Each arithmetic row starts with uniform random full-width triples from the same fixed seed. The first field mixes with the previous output, so the dividend is not a fresh independent draw. The ordinary division rows truncate the second field to the named width. Actual divisor bit lengths in the 256 records:

| Row | 128-bit arithmetic | 256-bit arithmetic |
|---|---:|---:|
| `div64` | 56–64 | 52–64 |
| `div128` | 119–128 | 121–128 |
| `div256` | — | 249–256 |
| `muldiv` | 124–128 | 252–256 |
| `mulmod` | 121–128 | 246–256 |

Equal-width division gives zero on 134 of 256 records at 128 bits and 136 at 256 bits in each pass, with small quotients otherwise. Shorter divisors leave one or more high words zero and produce long quotients. The product rows multiply by a full-width field before reducing by another. `muldiv` uses the smaller field as multiplier and the larger as divisor; `mulmod` leaves them independent. Neither fixes the divisor across records.

### Signed fixed-width comparison

Use `python3 bench/wide_ints/peers/run.py OUT --signed` for the five peer lanes (add `--full` for full counts). Build and check the matching Kova executables with `python3 bench/wide_ints/fixed.py --signed KOVA bench/wide_ints/peers/cases.py OUT_KOVA`. For each `(op, bits, chains, passes)` from `cases.signed_rows()`, pass `passes` to `OUT_KOVA/{op}{bits}x{chains}` and `cases.fixture(op, bits)` on stdin. Compare its decimal output with `cases.oracle(op, bits, chains, passes)`.

The signed rows use one dependency chain, the same binary layout, trace and digest as the unsigned rows, and two’s-complement inputs. `sadd`, `ssub` and `smul` wrap, so peers without signed wrapping operators can use unsigned operations on the same bits. `sshift` shifts right with sign extension. `sless` returns all ones or zero. `sdiv` and `smuldiv` truncate toward zero. For `smuldiv`, the multiplier has the smaller magnitude and the divisor the larger, keeping the quotient of the exact product in range on this fixture. The existing `ledger` input completes the comparison.
