package main

import (
	"fmt"
	"os"
)

const gap int32 = 3

func substitution(x, y byte) int32 {
	if x == y {
		return 2
	}
	return -1
}

func align(a, b []byte, trace bool, check uint64) uint64 {
	width, rows := len(b)+1, 2
	if trace {
		rows = len(a) + 1
	}
	table := make([]int32, rows*width)
	for j := range width {
		table[j] = -gap * int32(j)
	}
	prev := 0
	for i := 1; i <= len(a); i++ {
		cur := (i % rows) * width
		table[cur] = -gap * int32(i)
		for j := 1; j < width; j++ {
			diagonal := table[prev+j-1] + substitution(a[i-1], b[j-1])
			up, left := table[prev+j]-gap, table[cur+j-1]-gap
			table[cur+j] = max(diagonal, up, left)
		}
		prev = cur
	}
	check = check*31 + uint64(table[prev+len(b)])
	if trace {
		i, j := len(a), len(b)
		for i > 0 || j > 0 {
			at := i*width + j
			score := table[at]
			switch {
			case i > 0 && j > 0 && score == table[at-width-1]+substitution(a[i-1], b[j-1]):
				i--
				j--
				check = check*31 + 1
			case i > 0 && score == table[at-width]-gap:
				i--
				check = check*31 + 2
			default:
				j--
				check = check*31 + 3
			}
		}
	}
	return check
}

func main() {
	if len(os.Args) != 2 || (os.Args[1] != "trace" && os.Args[1] != "score") {
		os.Exit(2)
	}
	trace := os.Args[1] == "trace"
	count, length := 1, 17000
	if trace {
		count, length = 10, 4000
	}
	state := uint32(7)
	var check uint64
	cells := 0
	for range count {
		a, b := make([]byte, length), make([]byte, 0, 2*length)
		for i := range a {
			state = state*1664525 + 1013904223
			base, extra := "ACGT"[state>>30], "ACGT"[(state>>28)&3]
			a[i] = base
			switch (state >> 24) & 15 {
			case 0:
			case 1:
				b = append(b, extra, base)
			case 2, 3:
				b = append(b, extra)
			default:
				b = append(b, base)
			}
		}
		check = align(a, b, trace, check)
		cells += len(a) * len(b)
	}
	fmt.Println(check, cells)
}
