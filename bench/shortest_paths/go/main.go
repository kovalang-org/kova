package main

import (
	"container/heap"
	"fmt"
	"math"
	"os"
)

const (
	side    = 256
	nodes   = side * side
	queries = 16
)

type random uint32

func (r *random) next() uint32 {
	*r ^= *r << 13
	*r ^= *r >> 17
	*r ^= *r << 5
	return uint32(*r)
}

type edge struct{ to, cost uint32 }
type graph struct {
	offsets []uint32
	edges   []edge
}

func grid(r *random) graph {
	g := graph{make([]uint32, nodes+1), make([]edge, 0, 5*nodes)}
	road := func(to uint32) {
		x := r.next()
		if x%8 != 0 {
			g.edges = append(g.edges, edge{to, 1 + (x>>3)%30})
		}
	}
	for u := uint32(0); u < nodes; u++ {
		if u%side != 0 {
			road(u - 1)
		}
		if u%side != side-1 {
			road(u + 1)
		}
		if u >= side {
			road(u - side)
		}
		if u+side < nodes {
			road(u + side)
		}
		if r.next()%256 == 0 {
			g.edges = append(g.edges, edge{r.next() % nodes, 100})
		}
		g.offsets[u+1] = uint32(len(g.edges))
	}
	return g
}

type queue interface {
	push(uint64)
	pop() (uint64, bool)
}

type hand struct {
	heap []uint64
	size int
}

func (q *hand) push(key uint64) {
	q.size++
	i := q.size
	for i > 1 && key < q.heap[i/2] {
		q.heap[i] = q.heap[i/2]
		i /= 2
	}
	q.heap[i] = key
}
func (q *hand) pop() (uint64, bool) {
	if q.size == 0 {
		return 0, false
	}
	heap := q.heap
	top, last := heap[1], heap[q.size]
	q.size--
	size := q.size
	i := 1
	for 2*i <= size {
		c := 2 * i
		if c < size && heap[c+1] < heap[c] {
			c += 1
		}
		if last <= heap[c] {
			break
		}
		heap[i] = heap[c]
		i = c
	}
	heap[i] = last
	return top, true
}

type library []uint64

func (q library) Len() int           { return len(q) }
func (q library) Less(i, j int) bool { return q[i] < q[j] }
func (q library) Swap(i, j int)      { q[i], q[j] = q[j], q[i] }
func (q *library) Push(x any)        { *q = append(*q, x.(uint64)) }
func (q *library) Pop() any {
	i := len(*q) - 1
	x := (*q)[i]
	*q = (*q)[:i]
	return x
}
func (q *library) push(key uint64) { heap.Push(q, key) }
func (q *library) pop() (uint64, bool) {
	if len(*q) == 0 {
		return 0, false
	}
	return heap.Pop(q).(uint64), true
}

func search(g graph, sources []uint32, q queue) (uint64, uint64) {
	var checksum, settled uint64
	for _, source := range sources {
		dist := make([]uint32, nodes)
		for i := range dist {
			dist[i] = math.MaxUint32
		}
		dist[source] = 0
		q.push(uint64(source))
		for {
			key, ok := q.pop()
			if !ok {
				break
			}
			u, d := uint32(key), uint32(key>>32)
			if d != dist[u] {
				continue
			}
			settled++
			checksum = checksum*31 + key
			for _, e := range g.edges[g.offsets[u]:g.offsets[u+1]] {
				next := d + e.cost
				if next < dist[e.to] {
					dist[e.to] = next
					q.push(uint64(next)<<32 | uint64(e.to))
				}
			}
		}
	}
	return checksum, settled
}

func main() {
	if len(os.Args) != 2 {
		os.Exit(2)
	}
	r := random(2463534242)
	g := grid(&r)
	sources := make([]uint32, queries)
	for i := range sources {
		sources[i] = r.next() % nodes
	}
	capacity := len(g.edges) + 1
	var q queue
	switch os.Args[1] {
	case "hand":
		q = &hand{heap: make([]uint64, capacity+1)}
	case "std":
		h := make(library, 0, capacity)
		q = &h
	default:
		os.Exit(2)
	}
	fmt.Println(search(g, sources, q))
}
