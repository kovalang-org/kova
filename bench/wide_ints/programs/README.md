# Wide values in a program

Each port accepts `NAME SEED ROUNDS` and prints one decimal integer. Run one program per process. The seed and round counts below keep all checked arithmetic in range. These are separate from the microbenchmarks and the scoreboard.

- `invoices`: sum charges on non-void lines in 1/10000 cents, retaining fractional cents for later rounding. A different price ticks up by one cent each round. The charge uses checked 128-bit arithmetic.
- `bitmap`: filter 256-row pages by intersecting two bitmaps and excluding tombstones. One deletion request per round (setting a bit twice is harmless). The checksum sums the nonempty results modulo 2²⁵⁶.
- `vesting`: compute each grant's cumulative entitlement at each block and pay only new units. The result counts all tokens paid. The rate is a 64-bit number of atomic units; payments and entitlements are checked 128-bit values.
- `evm`: a small EVM interpreter for DUP1, PUSH1, MUL, ADD and XOR. Each invocation executes 128 straight-line fragments `x = x XOR (34*x + i)` with EVM word arithmetic, retaining the final stack word for the next invocation. An even multiplier keeps the update reversible: the low bits of `x` determine the next bit of `34*x + i`. No MULMOD.

Build the four single-file drivers in separate output locations. For Rust use a Cargo binary with `main.rs` as its path, edition 2024, `ruint = "=1.21.1"` and `[profile.release] overflow-checks = true`. For C++ supply the include directory containing `intx/intx.hpp`.

```sh
kova build --release --out-dir=out main.kova
clang++ -std=c++20 -O3 -I"$INTX_INCLUDE" main.cpp -o cpp
zig build-exe -lc -O ReleaseSafe -mcpu=baseline -femit-bin=zig-programs main.zig
```

For seed `88172645463325252`:

| Name | Rounds | Result |
|---|---:|---|
| invoices | 16384 | 145681177671091454047459164800 |
| bitmap | 16384 | 89983420184444713129137746048746885847873978530313075989997198454260972100036 |
| vesting | 16384 | 1433108802679437408023040 |
| evm | 8192 | 106479182680774669051913670425583386401439360166881530249495230415032679365188 |

## As-of joins and signed marks

The separate `queries` drivers also accept `NAME SEED ROUNDS`. They need no third-party libraries:

```sh
kova build --release --out-dir=out queries.kova
clang++ -std=c++20 -O3 queries.cpp -o cpp-queries
rustc --edition 2024 -O -C overflow-checks=yes queries.rs -o rust-queries
zig build-exe -lc -O ReleaseSafe -mcpu=baseline -femit-bin=zig-queries queries.zig
```

- `asof` finds the last revision no later than each pseudorandom event timestamp. Sum each timestamp times its matched revision time in `u128`.
- `ordered` runs the **same search** on successive timestamps, cycling through the table. Report both: Kova's branchless search speeds up random lookups but slowed down ordered lookups on both x86-64 and arm64. With predictable branches the processor can start the next lookup step before the comparison finishes.
- `mark` accumulates signed changes in portfolio value. Each tick supplies a new 32-bit unsigned price and a signed 32-bit position. Widen before subtracting prices; the difference can be negative.

For seed `964`:

| Name | Rounds | Result |
|---|---:|---:|
| asof | 460000 | 459434727464208 |
| ordered | 460000 | 439046922397548 |
| mark | 6000000 | 397158750660552311014 |
