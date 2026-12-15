package main

import (
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/rivo/uniseg"
	"golang.org/x/text/cases"
)

const (
	lines   = 200_000
	words   = 32
	columns = 40
	offset  = 14695981039346656037
	prime   = 1099511628211
)

var (
	ascii      = [8]string{"ALPHA", "Harbor", "NORTH", "Garden", "DELTA", "River", "SIGNAL", "Forest"}
	mixed      = [8]string{"Straße", "ÉTÉ", "ΟΔΟΣ", "МИР", "東京", "中文", "👩‍💻", "🇯🇵"}
	substitute = [8]string{"CAPITAL", "Morning", "BOUNDARY", "Winter", "MARKET", "Island", "DEVELOPMENT", "Mountain"}
)

func input(extra [8]string) string {
	var text strings.Builder
	text.Grow(lines * words * 8)
	x := uint32(0x12345678)
	for range lines {
		for j := range words {
			if j != 0 {
				text.WriteByte(' ')
			}
			x ^= x << 13
			x ^= x >> 17
			x ^= x << 5
			i := x & 7
			if x&8 == 0 {
				text.WriteString(ascii[i])
			} else {
				text.WriteString(extra[i])
			}
		}
		text.WriteByte('\n')
	}
	return text.String()
}

func hashBytes(hash uint64, text string) uint64 {
	for i := range len(text) {
		hash = (hash ^ uint64(text[i])) * prime
	}
	return hash
}

func fold(text string) uint64 {
	caser := cases.Fold()
	hash := uint64(offset)
	for line := range strings.SplitSeq(strings.TrimSuffix(text, "\n"), "\n") {
		hash = (hashBytes(hash, caser.String(line)) ^ '\n') * prime
	}
	return hash
}

func graphemes(text string) uint64 {
	hash := uint64(offset)
	for line := range strings.SplitSeq(strings.TrimSuffix(text, "\n"), "\n") {
		hash = (hash ^ uint64(uniseg.GraphemeClusterCount(line))) * prime
	}
	return hash
}

func width(text string) uint64 {
	hash := uint64(offset)
	for line := range strings.SplitSeq(strings.TrimSuffix(text, "\n"), "\n") {
		var total, prefix int
		state := -1
		for len(line) != 0 {
			var cluster string
			var w int
			cluster, line, w, state = uniseg.FirstGraphemeClusterInString(line, state)
			total += w
			if total <= columns {
				prefix += len(cluster)
			}
		}
		hash = (hash ^ uint64(total)) * prime
		hash = (hash ^ uint64(prefix)) * prime
	}
	return hash
}

func main() {
	var kernel func(string) uint64
	if len(os.Args) >= 2 {
		switch os.Args[1] {
		case "fold":
			kernel = fold
		case "graphemes":
			kernel = graphemes
		case "width":
			kernel = width
		}
	}
	if kernel == nil || len(os.Args) > 3 || (len(os.Args) == 3 && os.Args[2] != "ascii") {
		fmt.Fprintln(os.Stderr, "usage: unicode_text fold|graphemes|width [ascii]")
		os.Exit(2)
	}
	extra := mixed
	if len(os.Args) == 3 {
		extra = substitute
	}
	text := input(extra)
	inputHash := hashBytes(offset, text)
	start := time.Now()
	result := kernel(text)
	elapsed := time.Since(start).Nanoseconds()
	fmt.Printf("%d %d %d\n", inputHash, result, elapsed)
}
