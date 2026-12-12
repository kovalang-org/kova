# Byte-order hash

One [scoreboard](../README.md) program with two inputs measures how a word read from bytes compiles. Both run a four-lane multiply-rotate hash (xxHash64's round) over 5,000 records of 1 KiB. Each 32-byte block supplies four little-endian `u64` words.

- `byte_hash/order` reads each word with `u64.from_little_endian` in [Kova](kova/src/main.kova), `memcpy` on the little-endian targets in [C](c/main.c), `binary.LittleEndian.Uint64` in [Go](go/main.go) and `u64::from_le_bytes` in [Rust](rust/src/main.rs).
- `byte_hash/shifts` builds each word from its eight bytes with shifts and bitwise OR in all four languages.

Each program generates the same records from a fixed seed, makes 50 passes and prints `12146181511007890542` (the checksum of all 250,000 record hashes) followed by the mean nanoseconds per pass. The scoreboard checks the checksum and measures the whole process, including input generation, independently of the printed time. Work is bytes hashed: 256,000,000 per run.

From the repository root, check both inputs or run a single mode by hand:

```sh
python3 bench/bench.py bench/out/hash-check --kova "$(command -v kova)" --smoke --only byte_hash
kova build --release --out-dir=out bench/byte_hash/kova && out/byte_hash order
clang -O2 -o hash-c bench/byte_hash/c/main.c && ./hash-c shifts
```
