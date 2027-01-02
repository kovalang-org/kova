# Global sequence alignment

One [scoreboard](../README.md) program aligns related DNA sequences in [Kova](kova/src/main.kova), [C](c/main.c), [Go](go/main.go) and [Rust](rust/src/main.rs). Each input starts with seed 7:

| Input | Pairs | Original length | Rows kept | Output: checksum and cells filled |
| --- | ---: | ---: | --- | --- |
| `trace` | 10 | 4,000 | all | `17163275108887095419 159996000` |
| `score` | 1 | 17,000 | two | `22187 288847000` |

For each original letter, advance `state = 1664525 * state + 1013904223` modulo 2³². The top two bits select the original letter from `ACGT`, the next two an extra letter. The next four bits tell how to make the second sequence: 0 deletes the original, 1 inserts the extra before it, 2 or 3 replaces it with the extra, and all other values copy it. The generator continues across pairs.

Each port runs one pair at a time on one thread. The two byte buffers have room for the original length and twice that length. A flat, row-major table holds signed 32-bit scores. The first row and column charge 3 per gap. Each interior cell takes the best of three scores: diagonal plus 2 for a match or minus 1 for a mismatch, above minus 3, left minus 3. Only interior cells count toward work. `score` alternates between two rows without copying. `trace` walks the full table back from the last cell to the origin, preferring diagonal (1), up (2), then left (3) on ties.

Starting at zero, fold in each pair’s final score followed by its traceback moves in walking order: `checksum = checksum * 31 + value` modulo 2⁶⁴. With one pair and no traceback the checksum is the score. Each program prints one line. Timing includes generation, allocation and output. Kova checks bounds and ordinary integer arithmetic, Go and release Rust check bounds, and C checks neither.

[The Python reference](reference.py) minimizes edit cost in one score row and saves moves instead of scores. Its cost is the number of letters consumed minus the alignment score: 0 for a match, 3 for a substitution and 4 for a gap. Run it separately to reproduce the answers.

```sh
python3 bench/alignment/reference.py
python3 bench/bench.py bench/out/alignment-check --kova "$(command -v kova)" --smoke --only alignment
```
