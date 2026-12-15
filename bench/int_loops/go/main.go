package main

import (
	"fmt"
	"os"
	"time"
)

// Items per kernel's input: each slice fits in a core's L2 cache.
const (
	items     = 32_768
	byteCount = 262_144
)

// Passes per kernel: each kernel takes 0.1 to 0.3 s in Kova.
const (
	sumPasses       = 20_000
	dotPasses       = 10_000
	histogramPasses = 1_000
	prefixPasses    = 10_000
	adlerPasses     = 2_000
)

// zlib's NMAX: the most bytes before Adler-32's sums must be reduced to stay within a uint32.
const (
	adlerBlock = 5_552
	adlerMod   = 65_521
)

// xorshift32, the generator every program of the benchmark shares.
var state uint32 = 2463534242

func next() uint32 {
	state ^= state << 13
	state ^= state >> 17
	state ^= state << 5
	return state
}

func sum(xs []int64) int64 {
	var total int64
	for _, x := range xs {
		total += x
	}
	return total
}

func dot(xs, ys []int32) int64 {
	var total int64
	for i, x := range xs {
		total += int64(x) * int64(ys[i])
	}
	return total
}

func histogram(bytes []byte) [256]uint32 {
	var counts [256]uint32
	for _, b := range bytes {
		counts[b]++
	}
	return counts
}

// prefix replaces each item with the sum of it and every item before it.
func prefix(xs []int64) {
	var total int64
	for i, x := range xs {
		total += x
		xs[i] = total
	}
}

func adler32(bytes []byte) uint32 {
	a, b := uint32(1), uint32(0)
	for len(bytes) > 0 {
		block := bytes[:min(len(bytes), adlerBlock)]
		bytes = bytes[len(block):]
		for _, c := range block {
			a += uint32(c)
			b += a
		}
		a %= adlerMod
		b %= adlerMod
	}
	return b<<16 | a
}

// mix folds one result into the checksum.
func mix(check, result uint64) uint64 {
	return check*31 + result
}

const usage = "usage: int_loops sum|dot|histogram|prefix|adler"

// main sum|dot|histogram|prefix|adler: runs that kernel its passes over the same inputs, then
// prints a checksum of every pass's result and the nanoseconds the passes took.
func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, usage)
		os.Exit(2)
	}
	values := make([]int64, items)
	xs := make([]int32, items)
	ys := make([]int32, items)
	for i := range items {
		values[i] = int64(next()%2_000_001) - 1_000_000
		xs[i] = int32(next()%2_000_001) - 1_000_000
		ys[i] = int32(next()%2_000_001) - 1_000_000
	}
	bytes := make([]byte, byteCount)
	for i := range bytes {
		bytes[i] = byte(next() >> 24)
	}
	var check uint64
	start := time.Now()
	// Each pass first flips the low bit of one input item, so no pass repeats another's work: no compiler can run a
	// kernel once and reuse its result.
	switch os.Args[1] {
	case "sum":
		for pass := range sumPasses {
			values[pass%items] ^= 1
			check = mix(check, uint64(sum(values)))
		}
	case "dot":
		for pass := range dotPasses {
			xs[pass%items] ^= 1
			check = mix(check, uint64(dot(xs, ys)))
		}
	case "histogram":
		for pass := range histogramPasses {
			bytes[pass%byteCount] ^= 1
			for _, count := range histogram(bytes) {
				check = mix(check, uint64(count))
			}
		}
	case "prefix":
		work := make([]int64, items)
		for pass := range prefixPasses {
			values[pass%items] ^= 1
			copy(work, values)
			prefix(work)
			check = mix(check, uint64(work[items-1]))
		}
	case "adler":
		for pass := range adlerPasses {
			bytes[pass%byteCount] ^= 1
			check = mix(check, uint64(adler32(bytes)))
		}
	default:
		fmt.Fprintln(os.Stderr, usage)
		os.Exit(2)
	}
	fmt.Println(check, time.Since(start).Nanoseconds())
}
