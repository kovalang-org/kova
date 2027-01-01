# Shortest paths

One [scoreboard](../README.md) program runs Dijkstra’s algorithm from 16 sources. It finds the distance to every reachable node, starting with a fresh distance array for each source. Only the priority queue changes:

- `hand`: a one-based binary min-heap in a flat array in [Kova](kova/src/main.kova), [C](c/main.c), [Rust](rust/src/main.rs) and [Go](go/main.go). Push moves parents down. Pop takes out the root, moves the smaller child up until the last key fits, then fills the gap.
- `std`: Kova’s `std::MinHeap`, Rust’s `BinaryHeap<Reverse<u64>>` and Go’s `container/heap` over a slice. C has no standard priority queue.

Each port uses xorshift32 seeded with 2463534242 to generate the graph once, then draw the sources. The 256 × 256 grid has 65,536 nodes. In row order, try each neighbour to the left, right, above and below, skipping directions off the grid. Omit one directed road in eight on average and give the rest costs from 1 to 30. After each node, with probability 1/256 add a link to a random node at cost 100. This gives 228,408 local roads and 278 extra links. A flat array of `(destination, cost)` pairs holds each node’s outgoing edges together, indexed by an array of offsets. Offsets, node IDs, costs and distances are unsigned 32-bit integers.

The queue holds unsigned 64-bit keys: distance in the high half, node ID in the low half. Smaller IDs settle first at equal distance. Push on each strict improvement and skip stale keys on removal. Before the first search, each port reserves queue storage for the source and one entry per edge. That suffices because each settled node scans its edges once. The searches reuse that storage. The hand heap has one extra slot for index zero.

Kova and Rust use a generic search. Go takes a queue interface in both modes, with typed `uint64` keys. In `std`, Go’s `container/heap` also calls through an interface and boxes keys as `any` on push and pop. That can allocate even with the slice reserved. Kova and Rust store and pass keys by value; Rust’s `Reverse` changes the comparison order without changing the key’s size.

Each port runs the searches sequentially on one worker. Kova keeps its release checks, including bounds and integer overflow. Rust and Go check bounds but wrap unsigned arithmetic; C checks neither. The checksum folds each settled key in order with `checksum * 31 + key` modulo 2⁶⁴. Every port prints one line, `16582095645835774060 1048288`: the checksum and the total nodes settled, which is the work count. The scoreboard times the whole process, including graph generation.

```sh
python3 bench/bench.py bench/out/paths-check --kova "$(command -v kova)" --smoke --only shortest_paths
```
