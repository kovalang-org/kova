package main

import (
	"fmt"
	"io"
	"os"
	"regexp"
	"runtime"
	"sort"
	"strconv"
	"strings"
)

const linePattern = `\A[!-~]+ [!-~]+ [!-~]+ \[[0-9]{2}/[A-Za-z]{3}/[0-9]{4}:(?P<hour>[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9] [+-][0-9]{4}\] "[!#$%&'*+.^_\x60|~0-9A-Za-z-]+ (?P<path>(?:[!#-\x5b\x5d-~]|\\[!-~])+) HTTP/[0-9]+\.[0-9]+" (?P<class>[1-5])[0-9]{2} (?P<bytes>[0-9]{1,10}|-) "(?:[ -!#-\x5b\x5d-~]|\\[ -~])*" "(?P<agent>(?:[ -!#-\x5b\x5d-~]|\\[ -~])*)"\z`
const botPattern = `(?i)bot|crawler|spider`

type totals struct {
	requests, bytes [6]uint64
	hours           [24]uint64
	paths           map[string]uint64
	bots, malformed uint64
}

type fields struct{ class, hour, bytes, path, agent int }

func scan(data string, line, bot *regexp.Regexp, f fields) totals {
	t := totals{paths: make(map[string]uint64)}
	for len(data) > 0 {
		text, rest, newline := strings.Cut(data, "\n")
		data = rest
		if newline {
			text = strings.TrimSuffix(text, "\r")
		}
		hit := line.FindStringSubmatch(text)
		if hit == nil {
			t.malformed++
			continue
		}
		class, _ := strconv.Atoi(hit[f.class])
		hour, _ := strconv.Atoi(hit[f.hour])
		size, _ := strconv.ParseUint(hit[f.bytes], 10, 64) // '-' means zero.
		t.requests[class]++
		t.bytes[class] += size
		t.hours[hour]++
		t.paths[hit[f.path]]++
		if bot.MatchString(hit[f.agent]) {
			t.bots++
		}
	}
	return t
}

func (t *totals) merge(part totals) {
	for i := range t.requests {
		t.requests[i] += part.requests[i]
		t.bytes[i] += part.bytes[i]
	}
	for i, n := range part.hours {
		t.hours[i] += n
	}
	for path, n := range part.paths {
		t.paths[path] += n
	}
	t.bots += part.bots
	t.malformed += part.malformed
}

func analyse(data string, workers int) totals {
	line, bot := regexp.MustCompile(linePattern), regexp.MustCompile(botPattern)
	f := fields{line.SubexpIndex("class"), line.SubexpIndex("hour"), line.SubexpIndex("bytes"), line.SubexpIndex("path"), line.SubexpIndex("agent")}
	if workers == 1 {
		return scan(data, line, bot, f)
	}
	parts := make(chan totals, workers)
	start, numParts := 0, 0
	for i := 1; i <= workers; i++ {
		end := i * len(data) / workers
		for end > 0 && end < len(data) && data[end-1] != '\n' {
			end++
		}
		if end > start {
			chunk := data[start:end]
			go func() { parts <- scan(chunk, line, bot, f) }()
			numParts++
			start = end
		}
	}
	t := totals{paths: make(map[string]uint64)}
	for range numParts {
		t.merge(<-parts)
	}
	return t
}

func report(t totals) {
	for i := 1; i < len(t.requests); i++ {
		fmt.Printf("status %dxx %d %d\n", i, t.requests[i], t.bytes[i])
	}
	paths := make([]string, 0, len(t.paths))
	for path := range t.paths {
		paths = append(paths, path)
	}
	sort.Slice(paths, func(i, j int) bool {
		a, b := paths[i], paths[j]
		if t.paths[a] != t.paths[b] {
			return t.paths[a] > t.paths[b]
		}
		return a < b
	})
	for _, path := range paths[:min(20, len(paths))] {
		fmt.Printf("path %s %d\n", path, t.paths[path])
	}
	for hour, n := range t.hours {
		fmt.Printf("hour %d %d\n", hour, n)
	}
	fmt.Printf("bots %d\nmalformed %d\n", t.bots, t.malformed)
}

func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: regex_logs FILE")
		os.Exit(2)
	}
	workers := runtime.NumCPU()
	if text, ok := os.LookupEnv("REGEX_LOGS_WORKERS"); ok {
		n, err := strconv.ParseUint(text, 10, 64)
		if err != nil || n < 1 || n > 65536 {
			fmt.Fprintln(os.Stderr, "REGEX_LOGS_WORKERS must be in 1..65536")
			os.Exit(2)
		}
		workers = int(n)
	}
	// Read into one string, then all chunks and captured keys are string views.
	var buf strings.Builder
	file, err := os.Open(os.Args[1])
	if err == nil {
		defer file.Close()
		var info os.FileInfo
		info, err = file.Stat()
		if err == nil {
			buf.Grow(int(info.Size()))
			_, err = io.Copy(&buf, file)
		}
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "regex_logs:", err)
		os.Exit(1)
	}
	report(analyse(buf.String(), workers))
}
