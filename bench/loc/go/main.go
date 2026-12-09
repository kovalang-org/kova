package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"os"
	"runtime"
	"sort"
	"strings"
)

type job struct {
	path string
	lang language
}

type result struct {
	totals map[language]counts
	err    error
}

func walk(dir string, jobs chan<- job) error {
	entries, err := os.ReadDir(dir) // name order, as in the other ports
	if err != nil {
		return err
	}
	// filepath.Join would clean away symlink/.. instead of letting the OS resolve it.
	prefix := dir
	if !strings.HasSuffix(dir, "/") {
		prefix += "/"
	}
	for _, entry := range entries {
		name := entry.Name()
		if strings.HasPrefix(name, ".") {
			continue
		}
		if entry.IsDir() {
			if name != "node_modules" && name != "target" && name != "zig-out" {
				if err := walk(prefix+name, jobs); err != nil {
					return err
				}
			}
		} else if entry.Type().IsRegular() {
			if lang := languageOf(name); lang != "" {
				jobs <- job{prefix + name, lang}
			}
		}
	}
	return nil
}

func walkRoot(root string, jobs chan<- job) error {
	// Lstat must see a final symlink even when the argument ends with '/'.
	if root != "" {
		root = strings.TrimRight(root, "/")
		if root == "" {
			root = "/"
		}
	}
	info, err := os.Lstat(root)
	if err != nil {
		return err
	}
	if info.Mode()&fs.ModeSymlink != 0 {
		return nil
	}
	if !info.IsDir() {
		return fmt.Errorf("not a directory: %s", root)
	}
	return walk(root, jobs)
}

func worker(jobs <-chan job, results chan<- result) {
	r := result{totals: make(map[language]counts)}
	for j := range jobs {
		data, err := os.ReadFile(j.path)
		if err != nil {
			if r.err == nil {
				r.err = err
			}
			continue
		}
		sum := r.totals[j.lang]
		sum.add(count(j.lang, data))
		r.totals[j.lang] = sum
	}
	results <- r
}

type row struct {
	Language language `json:"language"`
	counts
}

func collect(roots []string, workers int) ([]row, error) {
	jobs, results := make(chan job, 256), make(chan result, workers)
	for i := 0; i < workers; i++ {
		go worker(jobs, results)
	}
	var err error
	for _, root := range roots {
		if err = walkRoot(root, jobs); err != nil {
			break
		}
	}
	close(jobs)
	totals := make(map[language]counts)
	for i := 0; i < workers; i++ {
		r := <-results
		if err == nil {
			err = r.err
		}
		for lang, c := range r.totals {
			sum := totals[lang]
			sum.add(c)
			totals[lang] = sum
		}
	}
	rows := make([]row, 0, len(totals)+1)
	var total counts
	for lang, c := range totals {
		rows = append(rows, row{lang, c})
		total.add(c)
	}
	sort.Slice(rows, func(i, j int) bool {
		a, b := rows[i], rows[j]
		if a.Code != b.Code {
			return a.Code > b.Code
		}
		return a.Language < b.Language
	})
	return append(rows, row{"Total", total}), err
}

func render(w io.Writer, rows []row, asJSON bool) error {
	if asJSON {
		return json.NewEncoder(w).Encode(rows)
	}
	out := bufio.NewWriter(w)
	fmt.Fprintln(out, "Language\tFiles\tBlank\tComment\tCode")
	for _, r := range rows {
		fmt.Fprintf(out, "%s\t%d\t%d\t%d\t%d\n", r.Language, r.Files, r.Blank, r.Comment, r.Code)
	}
	return out.Flush()
}

func run(args []string) int {
	var roots []string
	asJSON := false
	for _, arg := range args {
		if arg == "--json" {
			asJSON = true
		} else {
			roots = append(roots, arg)
		}
	}
	if len(roots) == 0 {
		fmt.Fprintln(os.Stderr, "usage: loc [--json] DIR…")
		return 2
	}
	rows, err := collect(roots, runtime.GOMAXPROCS(0))
	if err == nil {
		err = render(os.Stdout, rows, asJSON)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "loc:", err)
		return 1
	}
	return 0
}

func main() { os.Exit(run(os.Args[1:])) }
