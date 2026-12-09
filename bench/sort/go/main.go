// Sort records by score, then id, with slices.SortFunc and a comparison function.
package main

import (
	"cmp"
	"fmt"
	"slices"
)

const (
	count  = 10_000_000
	scores = 1_000_000
)

// Record is a record to sort: its place in the input, and a score with many ties.
type Record struct {
	ID    uint32
	Score uint32
}

// Xorshift32 is Marsaglia's xorshift32: the same numbers, from the same seed, in every language.
type Xorshift32 struct{ state uint32 }

func (x *Xorshift32) Next() uint32 {
	x.state ^= x.state << 13
	x.state ^= x.state >> 17
	x.state ^= x.state << 5
	return x.state
}

// checksum is a polynomial hash of the ids in slice order, modulo a prime.
func checksum(records []Record) uint64 {
	const prime = 1_000_000_007
	var hash uint64
	for _, r := range records {
		hash = (hash*31 + uint64(r.ID)) % prime
	}
	return hash
}

func main() {
	random := Xorshift32{state: 2463534242}
	var records []Record
	for i := range count {
		records = append(records, Record{ID: uint32(i), Score: random.Next() % scores})
	}
	slices.SortFunc(records, func(a, b Record) int {
		return cmp.Or(cmp.Compare(a.Score, b.Score), cmp.Compare(a.ID, b.ID))
	})
	fmt.Println(checksum(records))
}
