package main

import (
	"errors"
	"fmt"
	"os"
	"strings"
	"time"
)

const (
	seed     uint32 = 2463534242
	offset   uint64 = 14695981039346656037
	keys            = 50_000
	batches         = 12
	items           = 4
	wordLen         = 12
	rows            = 32_768
	passes          = 100
	rejected uint64 = 11400714819323198485
)

func next(state *uint32) uint32 {
	x := *state
	x ^= x << 13
	x ^= x >> 17
	x ^= x << 5
	*state = x
	return x
}

func mix(hash, value uint64) uint64 {
	return (hash ^ value) * 1099511628211
}

func hashWord(hash uint64, word string) uint64 {
	for i := range len(word) {
		hash = mix(hash, uint64(word[i]))
	}
	return hash
}

func nested() {
	state, digest := seed, offset
	pool := make([]string, keys)
	for i := range pool {
		var word [wordLen]byte
		code := i
		for j := range 4 {
			word[j] = 'a' + byte(code%26)
			code /= 26
		}
		for j := 4; j < wordLen; j++ {
			word[j] = 'a' + byte(next(&state)%26)
		}
		pool[i] = string(word[:])
		digest = hashWord(digest, pool[i])
	}
	picks := make([][items]int, batches*keys)
	for i := range picks {
		for j := range items {
			picks[i][j] = int(next(&state) % keys)
			digest = mix(digest, uint64(picks[i][j]))
		}
	}
	var build, read time.Duration
	var result uint64
	start := time.Now()
	for batch := range batches {
		before := time.Now()
		m := make(map[string][]string, keys)
		for i, row := range picks[batch*keys : (batch+1)*keys] {
			list := make([]string, 0, items)
			for _, k := range row {
				list = append(list, strings.Clone(pool[k]))
			}
			m[strings.Clone(pool[i])] = list
		}
		built := time.Now()
		for key, list := range m {
			h := hashWord(offset, key)
			for _, word := range list {
				h = hashWord(h, word)
			}
			result += h
		}
		build += built.Sub(before)
		read += time.Since(built)
	}
	elapsed := time.Since(start)
	fmt.Printf("%d %d %d %d %d 0\n", digest, result, elapsed.Nanoseconds(), build.Nanoseconds(), read.Nanoseconds())
}

type payload interface {
	[7]uint64 | [15]uint64 | [31]uint64
}

type record[P payload] struct {
	code    uint32
	index   uint32
	payload P
}

var errMissingCode = errors.New("missing code")

func decode[P payload](r *record[P]) (record[P], bool) {
	if r.code&31 == 0 {
		return record[P]{}, false
	}
	row := *r
	row.code >>= 5
	return row, true
}

func parse[P payload](r *record[P]) (record[P], error) {
	row, ok := decode(r)
	if !ok {
		return row, errMissingCode
	}
	return row, nil
}

func normalize[P payload](r *record[P]) (record[P], error) {
	row, err := parse(r)
	if err == nil {
		row.code ^= row.code >> 11
	}
	return row, err
}

func translate[P payload](r *record[P]) (record[P], error) {
	row, err := normalize(r)
	if err == nil {
		row.code ^= row.code << 7
	}
	return row, err
}

func prepare[P payload](r *record[P]) (record[P], error) {
	row, err := translate(r)
	if err == nil {
		row.code ^= row.code >> 3
	}
	return row, err
}

func recordInput[P payload](state *uint32, digest *uint64) []record[P] {
	input := make([]record[P], rows)
	for i := range input {
		r := &input[i]
		r.code = next(state)
		r.index = r.code % uint32(len(r.payload))
		*digest = mix(mix(*digest, uint64(r.code)), uint64(r.index))
		for j := range len(r.payload) {
			r.payload[j] = uint64(next(state))
			*digest = mix(*digest, r.payload[j])
		}
	}
	return input
}

func foldRecords[P payload](input []record[P]) uint64 {
	var sum uint64
	for range passes {
		for i := range input {
			row, err := prepare(&input[i])
			if err != nil {
				sum += rejected
				continue
			}
			sum += uint64(row.code) ^ row.payload[row.index]
		}
	}
	return sum
}

func records() {
	state, digest := seed, offset
	small := recordInput[[7]uint64](&state, &digest)
	medium := recordInput[[15]uint64](&state, &digest)
	large := recordInput[[31]uint64](&state, &digest)
	start := time.Now()
	result := foldRecords(small) + foldRecords(medium) + foldRecords(large)
	elapsed := time.Since(start)
	fmt.Printf("%d %d %d\n", digest, result, elapsed.Nanoseconds())
}

func main() {
	if len(os.Args) == 2 && os.Args[1] == "nested" {
		nested()
	} else if len(os.Args) == 2 && os.Args[1] == "records" {
		records()
	} else {
		fmt.Fprintln(os.Stderr, "usage: ownership_churn nested|records")
		os.Exit(2)
	}
}
