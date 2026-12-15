package main

import (
	"bytes"
	"flag"
	"fmt"
	"os"
)

func main() {
	lines := flag.Bool("l", false, "count lines")
	words := flag.Bool("w", false, "count words")
	flag.Parse()
	if flag.NArg() != 1 {
		fmt.Fprintln(os.Stderr, "usage: startup_cli [-l] [-w] PATH")
		os.Exit(2)
	}
	data, err := os.ReadFile(flag.Arg(0))
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	if !*lines && !*words {
		*lines, *words = true, true
	}
	var lineCount, wordCount int
	if *lines {
		for range bytes.Lines(data) {
			lineCount++
		}
	}
	if *words {
		for range bytes.FieldsSeq(data) {
			wordCount++
		}
	}
	switch {
	case *lines && *words:
		fmt.Printf("lines=%d words=%d\n", lineCount, wordCount)
	case *lines:
		fmt.Printf("lines=%d\n", lineCount)
	default:
		fmt.Printf("words=%d\n", wordCount)
	}
}
