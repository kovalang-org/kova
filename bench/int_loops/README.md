# Integer loops

One [scoreboard](../README.md) program with five inputs measures ordinary integer loops over slices, each written as a plain loop the way a user would write it. Each input is one kernel, named by the program's argument. Every lane makes the same data from xorshift32: 32,768 `i64`s and two runs of 32,768 `i32`s, each within ±10^6, and 262,144 bytes, all small enough to stay in a core's L2 cache. Each kernel then runs a fixed number of passes. Before each pass the lane flips the low bit of one input item, so every pass has a different result and no compiler can run a kernel once and reuse what it returned:

- `int_loops/sum`, 20,000 passes: the total of the `i64`s. The adds may run in any order, so a compiler may split the sum across several accumulators or vector lanes; in Kova each add is also checked for overflow.
- `int_loops/dot`, 10,000 passes: the dot product of the two `i32` runs, each product widened to `i64`. Adds a multiply, and an index into the second run that Kova and Go check, since nothing tells them the runs are the same length.
- `int_loops/histogram`, 1,000 passes: the count of each byte value in 256 `u32` counters. A load, add and store at an address read from the data, with the index and the counter's overflow checked in Kova.
- `int_loops/prefix`, 10,000 passes: copy the `i64`s into a second buffer, then replace each item with the sum of it and every item before it, in place. Each add needs the one before it, so no lane can split the loop across accumulators or vector lanes: it measures one chain of adds, checked in Kova, and a copy.
- `int_loops/adler`, 2,000 passes: Adler-32 of the bytes, reducing both sums modulo 65,521 every 5,552 bytes as zlib does. Two dependent `u32` adds per byte, both checked in Kova.

| Lane | Loops |
|---|---|
| [Kova](kova/src/main.kova) | `for x in xs`, `for i, x in xs` with `ys[i]`, `counts[usize(byte)] += 1`, `for x in mut xs`, `bytes.chunks(5_552)` |
| [C](c/main.c) | `for` over indexes |
| [Go](go/main.go) | `for range` |
| [Rust](rust/src/main.rs) | `iter().sum()`, `iter().zip(ys).map(…).sum()`, `for` over items and `chunks(5552)` |

No value overflows in any lane, so a lane's checks never fail and C's signed arithmetic stays defined: a sum of 32,768 items within ±10^6 stays within ±3.3 × 10^10, a dot product within ±3.3 × 10^16, a counter at most 262,144, and Adler-32's sums within a `u32` by zlib's block size. Kova's ordinary release semantics check integer `+` and `*` for overflow and indexes against their slices; the compiler can omit checks it proves won't fail. Rust's release profile wraps on overflow and checks indexes, Go wraps and checks indexes, and C checks nothing. Go's standard library has `hash/adler32`, but each lane writes the loop itself: the row measures loops, not libraries. The [Kova checks off lane](../README.md#layout-and-workloads) builds the same Kova package without those compiler checks.

Every lane prints a checksum of every pass's result, wrapping at 2^64, then the nanoseconds the passes took (monotonic clock). The scoreboard checks the checksum and measures the whole process, generating the data included, independently of the printed time. Work is items summed, multiplied or read.

From the repository root, check every input or run one kernel by hand:

```sh
python3 bench/bench.py bench/out/int-loops-check --kova "$(command -v kova)" --smoke --only int_loops
kova build --release --out-dir=out bench/int_loops/kova && out/int_loops sum
clang -O2 -o int-loops-c bench/int_loops/c/main.c && ./int-loops-c adler
```
