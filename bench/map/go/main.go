// The map benchmark in Go: N random uint64 keys put into a built-in map, 2N lookups of which
// half miss, half of the keys removed, then every key looked up again.
package main

import "fmt"

const keyCount = 2_000_000

// xorshift32, the generator every program of the benchmark shares.
type xorshift struct{ state uint32 }

func (r *xorshift) next() uint32 {
	r.state ^= r.state << 13
	r.state ^= r.state >> 17
	r.state ^= r.state << 5
	return r.state
}

// nextU64 builds a uint64 from two draws, the high half first.
func (r *xorshift) nextU64() uint64 {
	high := uint64(r.next())
	return high<<32 | uint64(r.next())
}

func main() {
	random := xorshift{state: 2463534242}
	keys := make([]uint64, keyCount)
	// Each key's value is its top 24 bits, so the sum of the values found stays exact in JS.
	m := make(map[uint64]uint64)
	for i := range keys {
		keys[i] = random.nextU64()
		m[keys[i]] = keys[i] >> 40
	}

	// What the lookups found: how many hit, and the sum of their values.
	var hits, found uint64
	lookUp := func(key uint64) {
		if v, ok := m[key]; ok {
			hits++
			found += v
		}
	}

	// Every key, each followed by a fresh random one, which is almost surely not in the map.
	for _, key := range keys {
		lookUp(key)
		lookUp(random.nextU64())
	}

	// The keys at even positions go, and every key is looked for again.
	for i := 0; i < len(keys); i += 2 {
		delete(m, keys[i])
	}
	for _, key := range keys {
		lookUp(key)
	}

	fmt.Println(hits + found + uint64(len(m)))
}
