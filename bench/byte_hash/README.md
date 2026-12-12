# Byte-order hash

A four-lane multiply-rotate hash (xxHash64's round) over 5,000 records of 1 KiB, 5 MB in all, each 32-byte block read as four little-endian `u64` words. It measures how a word read from bytes compiles: `main order` reads each word with `u64.from_little_endian(block[k..<k + 8])`, `main shifts` builds it from its bytes by hand. Each prints the checksum of every record's hash and the nanoseconds of one pass over the 5 MB, the mean of 50.

[`c/main.c`](c/main.c) is its twin, with the same output: `order` reads each word with one unaligned load (`memcpy`, as Zig's `std.mem.readInt` and Rust's `u64::from_le_bytes` do), `shifts` by hand. It is not a scoreboard row: `bench.py` doesn't run it.

```sh
kova build --release --out-dir=out bench/byte_hash/kova && out/byte_hash order
cc -O2 -o hash-c bench/byte_hash/c/main.c && ./hash-c order
```
