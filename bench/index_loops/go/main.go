package main

import (
	"fmt"
	"math"
	"os"
	"time"
)

// edit: pairs of runs of a random text over four letters, each run 2,000 to 5,000 bytes long.
const (
	textBytes = 65_536
	pairs     = 10
	runMin    = 2_000
	runSpread = 3_001
)

// life: a square grid of bytes, 1 alive and 0 dead, with a dead border.
const (
	side        = 1_024
	generations = 30
)

// bfs: each node has 0 to 16 edges to random nodes, 8 on average.
const (
	nodes     = 1_048_576
	maxDegree = 16
	sources   = 2
	unseen    = math.MaxUint32
)

// xorshift32, the generator every program of the benchmark shares.
var state uint32 = 2463534242

func next() uint32 {
	state ^= state << 13
	state ^= state >> 17
	state ^= state << 5
	return state
}

// distance is the Levenshtein distance: the fewest byte insertions, deletions and substitutions that turn a into b,
// from two rows of the table.
func distance(a, b []byte) uint {
	prev := make([]uint, len(b)+1)
	cur := make([]uint, len(b)+1)
	for j := range prev {
		prev[j] = uint(j)
	}
	for i, ca := range a {
		cur[0] = uint(i) + 1
		for j := 1; j <= len(b); j++ {
			left := j - 1
			var cost uint = 1
			if ca == b[left] {
				cost = 0
			}
			cur[j] = min(min(prev[j], cur[left])+1, prev[left]+cost)
		}
		prev, cur = cur, prev
	}
	return prev[len(b)]
}

// step runs one generation of Conway's Game of Life: it writes grid's next generation into next and returns how
// many cells are alive in it. Cells on the border stay dead.
func step(grid, next []byte, width int) uint {
	var alive uint
	for y := 1; y < len(grid)/width-1; y++ {
		row := y * width
		for x := 1; x < width-1; x++ {
			i := row + x
			neighbours := grid[i-width-1] + grid[i-width] + grid[i-width+1] + grid[i-1] + grid[i+1] +
				grid[i+width-1] + grid[i+width] + grid[i+width+1]
			var cell byte
			if neighbours == 3 || (neighbours == 2 && grid[i] == 1) {
				cell = 1
			}
			next[i] = cell
			alive += uint(cell)
		}
	}
	return alive
}

// bfs is a breadth-first search of a graph in compressed sparse row form: node u's edges go to
// targets[offsets[u]:offsets[u+1]]. It returns the sum of the distances from source to every node it reaches.
func bfs(offsets, targets []uint32, source uint32) uint64 {
	dist := make([]uint32, len(offsets)-1)
	for i := range dist {
		dist[i] = unseen
	}
	dist[source] = 0
	queue := make([]uint32, 1, len(dist))
	queue[0] = source
	var total uint64
	for head := 0; head < len(queue); head++ {
		u := queue[head]
		d := dist[u] + 1
		for _, v := range targets[offsets[u]:offsets[u+1]] {
			if dist[v] == unseen {
				dist[v] = d
				total += uint64(d)
				queue = append(queue, v)
			}
		}
	}
	return total
}

// mix folds one result into the checksum.
func mix(check, result uint64) uint64 {
	return check*31 + result
}

const usage = "usage: index_loops edit|life|bfs"

// main edit|life|bfs: makes that kernel's input, runs it, then prints a checksum of every result and the
// nanoseconds the kernel took.
func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, usage)
		os.Exit(2)
	}
	var check uint64
	var elapsed time.Duration
	// No result is reused: each pair of runs, each generation and each source is new input.
	switch os.Args[1] {
	case "edit":
		text := make([]byte, textBytes)
		for i := range text {
			text[i] = 'a' + byte(next()%4)
		}
		start := time.Now()
		for range pairs {
			aLen := runMin + int(next()%runSpread)
			bLen := runMin + int(next()%runSpread)
			aAt := int(next()) % (textBytes - aLen)
			bAt := int(next()) % (textBytes - bLen)
			check = mix(check, uint64(distance(text[aAt:aAt+aLen], text[bAt:bAt+bLen])))
		}
		elapsed = time.Since(start)
	case "life":
		grid := make([]byte, side*side)
		nextGrid := make([]byte, side*side)
		for y := 1; y < side-1; y++ {
			for x := 1; x < side-1; x++ {
				grid[y*side+x] = byte(next() >> 31)
			}
		}
		start := time.Now()
		for range generations {
			check = mix(check, uint64(step(grid, nextGrid, side)))
			grid, nextGrid = nextGrid, grid
		}
		elapsed = time.Since(start)
	case "bfs":
		offsets := make([]uint32, 1, nodes+1)
		targets := make([]uint32, 0, nodes*(maxDegree/2))
		for range nodes {
			degree := next() % (maxDegree + 1)
			for range degree {
				targets = append(targets, next()%nodes)
			}
			offsets = append(offsets, uint32(len(targets)))
		}
		start := time.Now()
		for range sources {
			check = mix(check, bfs(offsets, targets, next()%nodes))
		}
		elapsed = time.Since(start)
	default:
		fmt.Fprintln(os.Stderr, usage)
		os.Exit(2)
	}
	fmt.Println(check, elapsed.Nanoseconds())
}
