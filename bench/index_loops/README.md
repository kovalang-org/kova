# Index loops

One [scoreboard](../README.md) program with three inputs measures loops whose indexes a compiler can't easily prove in range: an index one less than a counter, a neighbour of a cell in a flat grid, and an index read from the data. Each input is one kernel, named by the program's argument, written the way a user would write it, over flat lists and slices. Every lane makes the same data from xorshift32, then times the passes, including the selection of substrings or sources and any scratch allocation:

- `index_loops/edit`: the Levenshtein distance of 10 pairs of runs taken from a 64 KiB random text over four letters, each run 2,000 to 5,000 bytes long, about 111 million table cells in all. Each distance keeps two rows of the table and fills a cell from `prev[j - 1]`, `prev[j]` and `cur[j - 1]`; each cell needs the one before it.
- `index_loops/life`: 30 generations of Conway's Game of Life on a 1,024 × 1,024 grid of bytes with a dead border, half its cells alive at the start. A cell's eight neighbours are read at `i - width - 1` up to `i + width + 1` of the flat grid, and its next state is written to a second grid; the two swap each generation. The width is a parameter of the step, as for a grid of any size.
- `index_loops/bfs`: a breadth-first search from 2 random sources over a random graph in compressed sparse row form: 1,048,576 nodes, each with 0 to 16 edges to random nodes, 8,386,048 edges in all. Node `u`'s edges are `targets[offsets[u]..offsets[u + 1]]`, and each edge reads `dist[v]` at a node read from `targets`, in a 4 MiB array. The queue has room for one `u32` per node in every lane.

No pass reuses another's result: each pair of runs, each generation and each source is new input.

| Lane | Loops |
|---|---|
| [Kova](kova/src/main.kova) | `for j in 1..=b.len()` with `math::min`; `for x in 1..<(width - 1)` over a `List<u8>`; `for v in targets[a..<b]` with a `List<u32>` queue |
| [C](c/main.c) | `for` over indexes; a queue array of every node |
| [Go](go/main.go) | `for` over indexes with `min`; `range` over a slice of `targets`, `append` to the queue |
| [Rust](rust/src/main.rs) | `for j in 1..=b.len()` with `.min()`; `for &v in &targets[a..b]`, `Vec::push` to the queue |

Kova checks indexes and integer `+`, `-` and `*` unless it can prove them safe. This includes the sum of eight neighbour bytes and the index arithmetic `i - width - 1`. Rust's release profile checks indexes and wraps on overflow, Go checks indexes and wraps, and C checks nothing. The kernels cannot overflow: an edit distance is at most 5,000, a neighbour count at most 8, and even the sum of all BFS distances is below the square of the number of nodes (2^40). The scoreboard's **Kova checks off** lane builds the same source with `[release]` `checks = false` to measure the effect of disabling Kova's checks.

Every lane prints a checksum of every result, wrapping at 2^64, then the nanoseconds the kernel took (monotonic clock). The scoreboard checks the checksum and measures the whole process, making the data included, independently of the printed time. Work is table cells filled (`edit`), cells stepped (`life`) and edges scanned from the two sources (`bfs`, 8,383,393 each; unreachable nodes' edges are not scanned).

From the repository root, check every input or run one kernel by hand:

```sh
python3 bench/bench.py bench/out/index-loops-check --kova "$(command -v kova)" --smoke --only index_loops
kova build --release --out-dir=out bench/index_loops/kova && out/index_loops life
clang -O2 -o index-loops-c bench/index_loops/c/main.c && ./index-loops-c bfs
```
