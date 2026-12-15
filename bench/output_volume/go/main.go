package main

import (
	"bufio"
	"fmt"
	"os"
	"time"
)

const (
	lines          = 5_000_000
	printLines     = 1_000_000
	sequenceLines  = 4_096
	sequencePasses = 1_024
	seed           = 2463534242
	offset         = 14695981039346656037
)

var names = [...]string{"ash", "birch", "cedar", "dogwood", "elm", "fir", "hawthorn", "juniper"}

type record struct{ id, name, cents, count uint32 }

func next(state *uint32) uint32 {
	x := *state
	x ^= x << 13
	x ^= x >> 17
	x ^= x << 5
	*state = x
	return x
}

func mix(hash uint64, value uint32) uint64 {
	return (hash ^ uint64(value)) * 1099511628211
}

func check(err error) {
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func fasta() (int, uint64, time.Duration) {
	state := uint32(seed)
	input := make([][61]byte, sequenceLines)
	for i := range input {
		for j := range input[i][:60] {
			input[i][j] = "ACGT"[next(&state)%4]
		}
		input[i][60] = '\n'
	}
	start := time.Now()
	out := bufio.NewWriter(os.Stdout)
	for range sequencePasses {
		for i := range input {
			_, err := out.Write(input[i][:])
			check(err)
		}
	}
	check(out.Flush())
	elapsed := time.Since(start)
	digest := uint64(offset)
	for _, line := range input {
		for _, b := range line {
			digest = mix(digest, uint32(b))
		}
	}
	return sequencePasses * len(input) * len(input[0]), digest, elapsed
}

func formatted(plain bool) (int, uint64, time.Duration) {
	state := uint32(seed)
	n, width := lines, 33
	if plain {
		n, width = printLines, 12
	}
	input := make([]record, n)
	for i := range input {
		input[i] = record{
			id:    1_000_000 + next(&state)%9_000_000,
			name:  next(&state) % 8,
			cents: 10_000 + next(&state)%90_000,
			count: 100 + next(&state)%900,
		}
	}

	start := time.Now()
	if plain {
		for _, r := range input {
			_, err := fmt.Println(r.id, r.count)
			check(err)
		}
	} else {
		out := bufio.NewWriter(os.Stdout)
		for _, r := range input {
			_, err := fmt.Fprintf(out, "%8d %-12s %.2f %d\n", r.id, names[r.name], float64(r.cents)/100.0, r.count)
			check(err)
		}
		check(out.Flush())
	}
	elapsed := time.Since(start)
	digest := uint64(offset)
	for _, r := range input {
		digest = mix(mix(mix(mix(digest, r.id), r.name), r.cents), r.count)
	}
	return n * width, digest, elapsed
}

func main() {
	if len(os.Args) != 2 || (os.Args[1] != "lines" && os.Args[1] != "fasta" && os.Args[1] != "print") {
		fmt.Fprintln(os.Stderr, "usage: output_volume lines|fasta|print")
		os.Exit(2)
	}
	var bytes int
	var digest uint64
	var elapsed time.Duration
	if os.Args[1] == "fasta" {
		bytes, digest, elapsed = fasta()
	} else {
		bytes, digest, elapsed = formatted(os.Args[1] == "print")
	}
	fmt.Fprintln(os.Stderr, bytes, digest, elapsed.Nanoseconds())
}
