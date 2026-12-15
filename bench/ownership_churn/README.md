# Ownership churn

One [scoreboard](../README.md) program takes `nested` or `records`. Each lane generates the same inputs in memory with xorshift32 (seed 2463534242), before starting its kernel clock.

- **`nested`** makes twelve fresh maps of 50,000 distinct string keys, each with a list of four strings. All strings are 12 bytes; the first four letters encode the word's rank and the remaining eight are random. Each batch pairs the keys with a fresh selection of items from the shared input pool. The map owns a separate copy of each key and each item, even when two items use the same pool word. The kernel builds each map, reads every entry once and releases it. The result adds one hash per entry, so different map iteration orders produce the same checksum.
- **`records`** runs 100 passes over each of three arrays of 32,768 records, for 9,830,400 attempts. A record has a 32-bit code, a 32-bit payload index and 7, 15 or 31 `u64` payload words, for 64, 128 or 256 bytes with no heap storage in the record. Five functions decode, parse, normalize, translate and prepare the record. Each borrows the unchanged input and returns a record by value on success. Decode reports absence when the code's low five bits are zero; parse converts that to a missing-code error, and the next three layers propagate it. The caller folds the final code and the indexed payload word on success, or a fixed sentinel on failure. The index is chosen during input generation. No lane forces or forbids inlining.

| Lane | Nested map | Fallible records |
|---|---|---|
| [Kova](kova/src/main.kova) | `Map<String, List<String>>`, cloning pool words; scope exit drops the map | Read-only input borrows; owned `?Record` and `Record!ParseError` returns, propagated with `try` |
| [C](c/main.c) | Linear-probing index over dense entries; separately allocated lists and fixed-length string copies | `const` pointer inputs, struct returns, presence and error out-parameters |
| [Go](go/main.go) | `map[string][]string` with `strings.Clone`; instance becomes unreachable after its read | Pointer inputs, `(record, bool)` and `(record, error)` returns with a shared sentinel error |
| [Rust](rust/src/main.rs) | `HashMap<String, Vec<String>>` with cloned strings, followed by `drop` | Shared-reference inputs, `Option` and `Result` returns with `?` |

The two digests on stdout cover all generated input and the kernel's result, followed by elapsed kernel nanoseconds. The scoreboard checks the digests and accounts for whole-process CPU time separately. On the same line, `nested` then reports build, read and synchronous drop nanoseconds. Kova and C walk dense entries in insertion order; Go and Rust walk their hash tables. Each lane uses its normal allocator and map hash. Go reports zero in the drop column: its total includes GC work during the kernel, but does not wait for the last map's memory to be reclaimed. Compare that total as the cost of building, reading and discarding the maps under normal GC, not as a synchronous drop measurement. Neither kernel is in the headline set.

From the repository root:

```sh
python3 bench/bench.py bench/out/ownership-churn-check --kova "$(command -v kova)" --smoke --only ownership_churn
kova build --release --out-dir=out bench/ownership_churn/kova && out/ownership_churn records
```
