package main

import (
	"bytes"
	"fmt"
	"math"
	"os"
	"strconv"
	"time"
)

// Lines per input: prices read quickly, roundtrip slowly.
const (
	priceLines     = 4_000_000
	roundtripLines = 300_000
)

// xorshift32, the generator every program of the benchmark shares.
var state uint32 = 2463534242

func next() uint32 {
	state ^= state << 13
	state ^= state >> 17
	state ^= state << 5
	return state
}

func next64() uint64 {
	high := uint64(next())
	return high<<32 | uint64(next())
}

type row struct {
	int   int64
	float float64
}

func rows(roundtrip bool) []row {
	lines := priceLines
	if roundtrip {
		lines = roundtripLines
	}
	out := make([]row, 0, lines)
	for range lines {
		if roundtrip {
			i := int64(next64())
			bits := next64()
			for bits>>52&0x7FF == 0x7FF {
				bits = next64()
			}
			out = append(out, row{i, math.Float64frombits(bits)})
		} else {
			i := int64(next() % 1_000_000)
			out = append(out, row{i, float64(next()%100_000_000) / 100})
		}
	}
	return out
}

func fail(at int, line []byte) {
	fmt.Fprintf(os.Stderr, "line %d does not read back: %s\n", at+1, line)
	os.Exit(1)
}

func main() {
	want := rows(len(os.Args) > 1 && os.Args[1] == "roundtrip")
	start := time.Now()
	var text []byte
	for _, r := range want {
		text = strconv.AppendInt(text, r.int, 10)
		text = append(text, ',')
		text = strconv.AppendFloat(text, r.float, 'g', -1, 64)
		text = append(text, '\n')
	}
	written := time.Now()
	var intSum, floatSum uint64
	at := 0
	for rest := text; len(rest) > 0; at++ {
		var line []byte
		line, rest, _ = bytes.Cut(rest, []byte("\n"))
		a, b, ok := bytes.Cut(line, []byte(","))
		if !ok || at >= len(want) {
			fail(at, line)
		}
		i, err := strconv.ParseInt(string(a), 10, 64)
		if err != nil || i != want[at].int {
			fail(at, line)
		}
		f, err := strconv.ParseFloat(string(b), 64)
		if err != nil || math.Float64bits(f) != math.Float64bits(want[at].float) {
			fail(at, line)
		}
		intSum += uint64(i)
		floatSum += math.Float64bits(f)
	}
	read := time.Now()
	if at != len(want) {
		fail(at, nil)
	}
	fmt.Println(intSum, floatSum, written.Sub(start).Nanoseconds(), read.Sub(written).Nanoseconds())
}
