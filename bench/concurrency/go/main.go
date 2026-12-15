package main

import (
	"bytes"
	"fmt"
	"hash/fnv"
	"os"
	"runtime"
	"slices"
	"sync"
	"time"
)

const rounds = 1_000_000
const tasks = 1_000_000
const batch = 1024
const adds = 1_000_000
const tile = 4096
const copies = 24_576

func pingpong() uint64 {
	ping, pong := make(chan uint64), make(chan uint64)
	var wg sync.WaitGroup
	wg.Go(func() {
		for range rounds {
			pong <- (<-ping) + 1
		}
	})
	var n uint64
	for range rounds {
		ping <- n
		n = <-pong
	}
	wg.Wait()
	return n
}

func increment(i int) uint64 {
	return uint64(i) + 1
}

func spawnJoin() uint64 {
	var total uint64
	var wg sync.WaitGroup
	results := make([]uint64, batch)
	for base := 0; base < tasks; base += batch {
		out := results[:min(batch, tasks-base)]
		for i := range out {
			wg.Go(func() { out[i] = increment(base + i) })
		}
		wg.Wait()
		for _, n := range out {
			total += n
		}
	}
	return total
}

func input() []byte {
	var pattern [tile]byte
	for i := range pattern {
		pattern[i] = byte(i)
	}
	return bytes.Repeat(pattern[:], copies)
}

func mapreduce(xs []byte, workers int) uint64 {
	width := (len(xs) + workers - 1) / workers
	var wg sync.WaitGroup
	results := make([]uint64, workers)
	i := 0
	for part := range slices.Chunk(xs, width) {
		out := &results[i]
		wg.Go(func() {
			var total uint64
			for _, b := range part {
				n := uint64(b)
				total += n*n + 3
			}
			*out = total
		})
		i++
	}
	wg.Wait()
	var total uint64
	for _, n := range results {
		total += n
	}
	return total
}

func lockedCount(workers int) uint64 {
	var wg sync.WaitGroup
	var mu sync.Mutex
	var counter uint64
	for i := range workers {
		count := adds / workers
		if i < adds%workers {
			count++
		}
		wg.Go(func() {
			for range count {
				mu.Lock()
				counter++
				mu.Unlock()
			}
		})
	}
	wg.Wait()
	return counter
}

func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: concurrency pingpong|spawn|mapreduce|lock")
		os.Exit(2)
	}
	kernel := os.Args[1]
	var xs []byte
	var inputDigest uint64
	if kernel == "mapreduce" {
		xs = input()
		hash := fnv.New64a()
		hash.Write(xs[:tile])
		inputDigest = hash.Sum64()
	}
	workers := runtime.NumCPU()
	start := time.Now()
	var total uint64
	switch kernel {
	case "pingpong":
		total = pingpong()
	case "spawn":
		total = spawnJoin()
	case "mapreduce":
		total = mapreduce(xs, workers)
	case "lock":
		total = lockedCount(workers)
	default:
		fmt.Fprintln(os.Stderr, "usage: concurrency pingpong|spawn|mapreduce|lock")
		os.Exit(2)
	}
	elapsed := time.Since(start).Nanoseconds()
	if kernel == "mapreduce" {
		fmt.Printf("%d %d %d\n", inputDigest, total, elapsed)
	} else {
		fmt.Printf("%d %d\n", total, elapsed)
	}
}
