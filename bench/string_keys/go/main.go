package main

import (
	"cmp"
	"fmt"
	"os"
	"slices"
	"strings"
	"time"
)

const (
	vocabularySize = 100_000
	tokens         = 20_000_000
	sortPasses     = 8
	offset         = uint64(14695981039346656037)
)

type xorshift uint32

func (gen *xorshift) next() uint32 {
	*gen ^= *gen << 13
	*gen ^= *gen >> 17
	*gen ^= *gen << 5
	return uint32(*gen)
}

func vocabulary(gen *xorshift) []string {
	words := make([]string, vocabularySize)
	for rank := range words {
		minLen := 2
		if rank >= 17_576 {
			minLen = 4
		} else if rank >= 676 {
			minLen = 3
		}
		length := max(minLen, 2+int(gen.next()%13))
		word := make([]byte, length)
		code := rank
		for i := range word {
			if i < 4 {
				word[i] = 'a' + byte(code%26)
				code /= 26
			} else {
				word[i] = 'a' + byte(gen.next()%26)
			}
		}
		words[rank] = string(word)
	}
	return words
}

func (gen *xorshift) rank() int {
	band := uint32(1) << (gen.next() % 17)
	width := min(band, vocabularySize+1-band)
	return int(band - 1 + gen.next()%width)
}

func corpus(words []string, gen *xorshift) string {
	var text strings.Builder
	text.Grow(tokens * 15)
	for i := range tokens {
		text.WriteString(words[gen.rank()])
		if i%16 == 15 {
			text.WriteByte('\n')
		} else {
			text.WriteByte(' ')
		}
	}
	return text.String()
}

type entry struct {
	word  string
	count int
}

func countWords(text string) []entry {
	// Map values aren't addressable. Index the entries so a hit can change the count
	// without assigning a new key header that might keep the source text alive.
	slots := make(map[string]int, vocabularySize)
	entries := make([]entry, 0, vocabularySize)
	for word := range strings.FieldsSeq(text) {
		i, ok := slots[word]
		if !ok {
			i = len(entries)
			word = strings.Clone(word)
			slots[word] = i
			entries = append(entries, entry{word, 0})
		}
		entries[i].count++
	}
	return entries
}

func sortInput(words []string, gen *xorshift) []entry {
	counts := make([]int, len(words))
	order := make([]int, 0, len(words))
	for range tokens / sortPasses {
		rank := gen.rank()
		if counts[rank] == 0 {
			order = append(order, rank)
		}
		counts[rank]++
	}
	entries := make([]entry, 0, len(order))
	for _, rank := range order {
		entries = append(entries, entry{strings.Clone(words[rank]), counts[rank]})
	}
	return entries
}

func rankWords(entries []entry) {
	slices.SortFunc(entries, func(a, b entry) int {
		if a.count != b.count {
			return cmp.Compare(b.count, a.count)
		}
		return strings.Compare(a.word, b.word)
	})
}

func mix(hash, value uint64) uint64 {
	return (hash ^ value) * 1099511628211
}

func hashBytes(hash uint64, text string) uint64 {
	for i := range len(text) {
		hash = mix(hash, uint64(text[i]))
	}
	return hash
}

func hashEntries(hash uint64, entries []entry) uint64 {
	hash = mix(hash, uint64(len(entries)))
	for _, e := range entries {
		hash = mix(hash, uint64(len(e.word)))
		hash = hashBytes(hash, e.word)
		hash = mix(hash, uint64(e.count))
	}
	return hash
}

func main() {
	if len(os.Args) != 2 || (os.Args[1] != "count" && os.Args[1] != "sort") {
		fmt.Fprintln(os.Stderr, "usage: string_keys count|sort")
		os.Exit(2)
	}
	gen := xorshift(2463534242)
	words := vocabulary(&gen)
	input, output := offset, offset
	var elapsed time.Duration
	if os.Args[1] == "count" {
		text := corpus(words, &gen)
		start := time.Now()
		entries := countWords(text)
		elapsed = time.Since(start)
		input = hashBytes(input, text)
		rankWords(entries)
		output = hashEntries(output, entries)
	} else {
		var batches [sortPasses][]entry
		for i := range batches {
			batches[i] = sortInput(words, &gen)
			input = hashEntries(input, batches[i])
		}
		start := time.Now()
		for _, batch := range batches {
			rankWords(batch)
		}
		elapsed = time.Since(start)
		for _, batch := range batches {
			output = hashEntries(output, batch)
		}
	}
	fmt.Println(input, output, elapsed.Nanoseconds())
}
