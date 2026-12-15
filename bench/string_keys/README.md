# String keys

One [scoreboard](../README.md) program takes either `count` or `sort`. All four ports generate the same 100,000 distinct words of 2–14 lowercase ASCII letters with xorshift32 (seed 2463534242). The first four letters (or all letters of a shorter word) encode the word's rank. A draw chooses one of 17 logarithmic rank bands uniformly, then a rank uniformly in that band, giving common words roughly inverse-rank frequencies.

- **`string_keys/count`** builds text of 20 million word draws (173,573,112 bytes), with a newline after every 16th token and a space after every other one. It then times splitting the text and counting by word in a fresh, pre-sized map, including creating the map and taking ownership of new keys. Ranking the result for the checksum is outside the timer.
- **`string_keys/sort`** prepares eight lists of owned words and counts, each from the next 2.5 million draws. The generator tallies by rank and emits the distinct words in first-seen order, so there is no text scan or map lookup in this kernel. It times only the sorts: descending count, then ascending word in byte order. Each list is fresh and sorted once, for 793,180 entries in total.

| Lane | Count | Sort |
|---|---|---|
| [Kova](kova/src/main.kova) | `.words()` yields views; `Map->get` borrows the key and updates the count in place. Only misses clone the key. | `sort_by` |
| [C](c/main.c) | Scan by byte; FNV-1a and linear probing. Hits compare the byte run as is; misses allocate and copy a NUL-terminated key. | `qsort` with `strcmp` on ties |
| [Go](go/main.go) | `strings.FieldsSeq` yields substrings. A `map[string]int` indexes counters in a slice, so only a miss inserts a cloned key and a hit never stores a substring of the corpus. | `slices.SortFunc` |
| [Rust](rust/src/main.rs) | `split_ascii_whitespace` yields `&str`; `HashMap<String, u32>::get_mut` borrows it. The map uses its default hasher, and only misses make an owned `String`. | `sort_unstable_by` |

Kova's sort is stable; the other APIs do not guarantee stability. Every word in a list is distinct, so the word tie-breaker fixes the output order even when counts match. The row compares the ordinary sorting APIs, not identical sort algorithms.

No lane allocates or copies word bytes on a hit. Each prints an input digest, a result digest, and elapsed kernel nanoseconds on one line. The input digest covers the corpus bytes for `count` or all unsorted lists for `sort`. The result digest covers every sorted entry. Both use an FNV-1a-style fold, mixing list length, word length, word bytes and count when hashing a list. The scoreboard checks the digests and accounts for CPU time of the whole process separately from the printed kernel time.

From the repository root:

```sh
python3 bench/bench.py bench/out/string-keys-check --kova "$(command -v kova)" --smoke --only string_keys
kova build --release --out-dir=out bench/string_keys/kova && out/string_keys count
clang -O2 -o string-keys-c bench/string_keys/c/main.c && ./string-keys-c sort
```
