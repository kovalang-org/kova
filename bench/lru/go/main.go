// LRU cache benchmark: a map from key to an element of a container/list, most recently
// used at the front.
package main

import (
	"container/list"
	"fmt"
)

type entry struct {
	key, value uint64
}

// LRU is a cache of at most cap entries that evicts the least recently used.
type LRU struct {
	cap   int
	order *list.List // of *entry, most recently used first
	items map[uint64]*list.Element
}

func NewLRU(cap int) *LRU {
	return &LRU{cap: cap, order: list.New(), items: make(map[uint64]*list.Element, cap)}
}

// Get returns the value of key and marks it most recently used.
func (c *LRU) Get(key uint64) (uint64, bool) {
	el, ok := c.items[key]
	if !ok {
		return 0, false
	}
	c.order.MoveToFront(el)
	return el.Value.(*entry).value, true
}

// Put sets the value of key, evicting the least recently used entry when full.
func (c *LRU) Put(key, value uint64) {
	if el, ok := c.items[key]; ok {
		el.Value.(*entry).value = value
		c.order.MoveToFront(el)
		return
	}
	if c.order.Len() == c.cap {
		oldest := c.order.Back()
		c.order.Remove(oldest)
		delete(c.items, oldest.Value.(*entry).key)
	}
	c.items[key] = c.order.PushFront(&entry{key, value})
}

func (c *LRU) Len() int { return c.order.Len() }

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
