// LRU cache benchmark: a map from key to a node index, the nodes a doubly-linked list in a
// slice, most recently used at the head.
package main

import "fmt"

// none marks a missing neighbour, head or tail.
const none = -1

type node struct {
	key, value uint64
	prev, next int32
}

// LRU is a cache of at most capacity entries that evicts the least recently used.
type LRU struct {
	nodes      []node
	index      map[uint64]int32
	head, tail int32 // most and least recently used
	capacity   int
}

func NewLRU(capacity int) *LRU {
	return &LRU{
		nodes:    make([]node, 0, capacity),
		index:    make(map[uint64]int32, capacity),
		head:     none,
		tail:     none,
		capacity: capacity,
	}
}

func (c *LRU) Len() int { return len(c.nodes) }

// Get returns the value of key and marks it most recently used.
func (c *LRU) Get(key uint64) (uint64, bool) {
	i, ok := c.index[key]
	if !ok {
		return 0, false
	}
	c.moveToFront(i)
	return c.nodes[i].value, true
}

// Put sets the value of key; when the cache is full, a new key takes the slot of the least
// recently used.
func (c *LRU) Put(key, value uint64) {
	if i, ok := c.index[key]; ok {
		c.nodes[i].value = value
		c.moveToFront(i)
		return
	}
	var i int32
	if len(c.nodes) < c.capacity {
		c.nodes = append(c.nodes, node{key: key, value: value})
		i = int32(len(c.nodes) - 1)
	} else {
		i = c.tail
		c.unlink(i)
		delete(c.index, c.nodes[i].key)
		c.nodes[i].key = key
		c.nodes[i].value = value
	}
	c.index[key] = i
	c.pushFront(i)
}

func (c *LRU) moveToFront(i int32) {
	if c.head != i {
		c.unlink(i)
		c.pushFront(i)
	}
}

func (c *LRU) unlink(i int32) {
	prev, next := c.nodes[i].prev, c.nodes[i].next
	if prev != none {
		c.nodes[prev].next = next
	} else {
		c.head = next
	}
	if next != none {
		c.nodes[next].prev = prev
	} else {
		c.tail = prev
	}
}

func (c *LRU) pushFront(i int32) {
	c.nodes[i].prev = none
	c.nodes[i].next = c.head
	if c.head != none {
		c.nodes[c.head].prev = i
	} else {
		c.tail = i
	}
	c.head = i
}

// The suite's generator.
type xorshift32 uint32

func (x *xorshift32) next() uint32 {
	*x ^= *x << 13
	*x ^= *x >> 17
	*x ^= *x << 5
	return uint32(*x)
}

// 10 million operations on a cache of 100,000: 70% gets, 30% puts, keys uniform below
// 200,000. Each operation draws its key, then its kind; a put stores the operation's
// number. Checksum: hits + sum of the values found + entries left.
func main() {
	const capacity = 100_000
	const keys = 200_000
	const ops = 10_000_000
	prng := xorshift32(2463534242)
	cache := NewLRU(capacity)
	var hits, found uint64
	for i := uint64(0); i < ops; i++ {
		key := uint64(prng.next() % keys)
		if prng.next()%10 < 7 {
			if v, ok := cache.Get(key); ok {
				hits++
				found += v
			}
		} else {
			cache.Put(key, i)
		}
	}
	fmt.Println(hits + found + uint64(cache.Len()))
}
