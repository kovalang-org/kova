// Command regex_go_diff writes what Go's own regexp answers for a corpus of patterns and texts,
// the differential std::regex's tests compare with. tools/regex_testdata.py runs it, with Go's
// src/regexp directory of the release std::regex is translated from as its argument:
//
//	go run tools/regex_go_diff.go DIR > records
//
// The corpus: the patterns and texts of Go's tests (re2-search.txt, the Fowler files read as
// Perl syntax, find_test.go, all_test.go) and seeded random patterns over texts of ASCII,
// accented and CJK letters, digits, spaces and line feeds. Left out is what std::regex reads
// otherwise than Go on purpose: `\s` and `\S` (Unicode's White_Space there), `{,n}` (refused
// there), verbose mode, a group name used twice, a Unicode name holding `_`, broken UTF-8.
// `\w`, `\W`, `\b` and `\B` are Unicode's there, Go's ASCII's: a pattern that holds one is
// checked on texts all ASCII, where the two agree, and again as `(?-u:PATTERN)`, which reads them
// as Go does, on every text. A pattern with `(?i` is checked as `(?-u:PATTERN)` too, on texts all
// ASCII, where folding ASCII letters alone agrees with Go's folding.
//
// Each pattern is a line `p "PATTERN"`, or `p! "PATTERN"` where Go refuses it; each text after
// it a line of tab-separated fields, every string quoted as Go's strconv.QuoteToASCII does:
//
//	t "TEXT"  f=MATCH  l=MATCH  w=MATCH  a=ALL  s=PIECES  r="REPLACED"  R="EXPANDED"  m=AT
//
// MATCH is a match and its groups, `a-b` or `-` for a group that took no part, separated by
// spaces, or `-` for no match: f leftmost-first, l leftmost-longest, w of the whole text
// (`\A(?:…)\z`). ALL is every match with its groups, as FindAllStringSubmatchIndex gives them,
// each a MATCH, separated by `;`. PIECES is Split(-1), each piece quoted. REPLACED is
// ReplaceAllLiteralString with `<$1>`, EXPANDED ReplaceAllString with `<$1>`: group 1 between
// `<` and `>`. AT, only for a pattern with none of `^`, `\A`, `\b`, `\B`, which look behind a
// position, is `i:MATCH` for each position i between characters, separated by `;`: the
// leftmost-first match of `\A(?:…)` from i, with its groups.
package main

import (
	"bufio"
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"math/rand"
	"os"
	"path/filepath"
	"regexp"
	"regexp/syntax"
	"strconv"
	"strings"
	"unicode/utf8"
)

type item struct {
	pattern string
	texts   []string
}

var corpus []item
var seen = map[string]int{}

func add(pattern string, texts ...string) {
	i, ok := seen[pattern]
	if !ok {
		i = len(corpus)
		seen[pattern] = i
		corpus = append(corpus, item{pattern: pattern})
	}
	for _, t := range texts {
		dup := false
		for _, u := range corpus[i].texts {
			if u == t {
				dup = true
			}
		}
		if !dup && len(corpus[i].texts) < 12 {
			corpus[i].texts = append(corpus[i].texts, t)
		}
	}
}

var defaultTexts = []string{"", "a", "abc", "xabcx", "aaa bbb\nccc", "日本語 abc 123", "_a-b.c"}

func main() {
	dir := os.Args[1]
	readRE2(filepath.Join(dir, "testdata/re2-search.txt"))
	for _, f := range []string{"basic", "nullsubexpr", "repetition"} {
		readFowler(filepath.Join(dir, "testdata", f+".dat"))
	}
	readGo(filepath.Join(dir, "find_test.go"), map[string][2]int{"findTests": {0, 1}})
	readGo(filepath.Join(dir, "all_test.go"), map[string][2]int{
		"goodRe": {0, -1}, "replaceTests": {0, 2}, "replaceLiteralTests": {0, 2}, "splitTests": {1, 0},
	})
	random(rand.New(rand.NewSource(2893)), 1500)
	w := bufio.NewWriter(os.Stdout)
	defer w.Flush()
	for _, it := range corpus {
		if kept(it.pattern) {
			continue
		}
		re, err := regexp.Compile(it.pattern)
		if err != nil {
			fmt.Fprintf(w, "p! %s\n", strconv.QuoteToASCII(it.pattern))
			continue
		}
		if dupNames(re) {
			continue
		}
		texts := it.texts
		if len(texts) == 0 {
			texts = defaultTexts
		}
		word, fold := wordy(it.pattern), folds(it.pattern)
		if word {
			record(w, it.pattern, it.pattern, asciiOnly(texts))
		} else {
			record(w, it.pattern, it.pattern, texts)
		}
		if strings.Contains(it.pattern, `\Q`) {
			// `\Q` quotes to the end, so the group around it would be text.
			continue
		}
		if fold {
			record(w, "(?-u:"+it.pattern+")", it.pattern, asciiOnly(texts))
		} else if word {
			record(w, "(?-u:"+it.pattern+")", it.pattern, texts)
		}
	}
}

// wordy reports a pattern with `\w`, `\W`, `\b` or `\B`, which std::regex reads by Unicode's
// word characters and Go by ASCII's.
func wordy(p string) bool {
	for _, e := range []string{`\w`, `\W`, `\b`, `\B`} {
		if strings.Contains(p, e) {
			return true
		}
	}
	return false
}

// folds reports a pattern that may set `(?i)`.
func folds(p string) bool {
	return regexp.MustCompile(`\(\?[a-zA-Z-]*i`).MatchString(p)
}

// asciiOnly gives the texts of `texts` that are all ASCII.
func asciiOnly(texts []string) []string {
	var out []string
	for _, t := range texts {
		ascii := true
		for i := 0; i < len(t); i++ {
			if t[i] >= 0x80 {
				ascii = false
			}
		}
		if ascii {
			out = append(out, t)
		}
	}
	return out
}

// record writes the pattern `shown`, then Go's answers for `pattern` over each of `texts`.
func record(w *bufio.Writer, shown string, pattern string, texts []string) {
	re := regexp.MustCompile(pattern)
	fmt.Fprintf(w, "p %s\n", strconv.QuoteToASCII(shown))
	long := regexp.MustCompile(pattern)
	long.Longest()
	whole := regexp.MustCompile(`\A(?:` + pattern + `)\z`)
	var at *regexp.Regexp
	if !looksBehind(pattern) {
		at = regexp.MustCompile(`\A(?:` + pattern + `)`)
	}
	for _, t := range texts {
		if !utf8.ValidString(t) {
			continue
		}
		fields := []string{"t " + strconv.QuoteToASCII(t)}
		fields = append(fields, "f="+match(re.FindStringSubmatchIndex(t)))
		fields = append(fields, "l="+match(long.FindStringSubmatchIndex(t)))
		fields = append(fields, "w="+match(whole.FindStringSubmatchIndex(t)))
		var all []string
		for _, m := range re.FindAllStringSubmatchIndex(t, -1) {
			all = append(all, match(m))
		}
		fields = append(fields, "a="+strings.Join(all, ";"))
		var pieces []string
		for _, p := range re.Split(t, -1) {
			pieces = append(pieces, strconv.QuoteToASCII(p))
		}
		if pattern == "" && t == "" {
			// Go gives no piece here and one for every other pattern; std::regex gives one.
			pieces = []string{`""`}
		}
		fields = append(fields, "s="+strings.Join(pieces, " "))
		fields = append(fields, "r="+strconv.QuoteToASCII(re.ReplaceAllLiteralString(t, "<$1>")))
		fields = append(fields, "R="+strconv.QuoteToASCII(re.ReplaceAllString(t, "<$1>")))
		if at != nil {
			var ats []string
			for i := 0; i <= len(t); i++ {
				if i < len(t) && !utf8.RuneStart(t[i]) {
					continue
				}
				m := at.FindStringSubmatchIndex(t[i:])
				for k := range m {
					if m[k] >= 0 {
						m[k] += i
					}
				}
				ats = append(ats, fmt.Sprintf("%d:%s", i, match(m)))
			}
			fields = append(fields, "m="+strings.Join(ats, ";"))
		}
		fmt.Fprintln(w, strings.Join(fields, "\t"))
	}
}

// match writes a match and its groups.
func match(m []int) string {
	if m == nil {
		return "-"
	}
	var parts []string
	for i := 0; i < len(m); i += 2 {
		if m[i] < 0 {
			parts = append(parts, "-")
		} else {
			parts = append(parts, fmt.Sprintf("%d-%d", m[i], m[i+1]))
		}
	}
	return strings.Join(parts, " ")
}

// kept reports a pattern std::regex reads otherwise than Go on purpose.
func kept(p string) bool {
	if !utf8.ValidString(p) || strings.Contains(p, `\s`) || strings.Contains(p, `\S`) || strings.Contains(p, "(?x") {
		return true
	}
	if regexp.MustCompile(`\{\s*,[\s0-9]*\}`).MatchString(p) {
		return true
	}
	if regexp.MustCompile(`\\[pP]\{[^}]*_`).MatchString(p) {
		return true
	}
	return false
}

func dupNames(re *regexp.Regexp) bool {
	names := map[string]bool{}
	for _, n := range re.SubexpNames() {
		if n != "" && names[n] {
			return true
		}
		names[n] = true
	}
	return false
}

// looksBehind reports a pattern that may read what is before where its match starts.
func looksBehind(p string) bool {
	tree, err := syntax.Parse(p, syntax.Perl)
	if err != nil {
		return true
	}
	var walk func(*syntax.Regexp) bool
	walk = func(r *syntax.Regexp) bool {
		switch r.Op {
		case syntax.OpBeginLine, syntax.OpBeginText, syntax.OpWordBoundary, syntax.OpNoWordBoundary:
			return true
		}
		for _, s := range r.Sub {
			if walk(s) {
				return true
			}
		}
		return false
	}
	return walk(tree)
}

func readRE2(file string) {
	f, err := os.Open(file)
	if err != nil {
		panic(err)
	}
	defer f.Close()
	var strs []string
	inStrings := false
	s := bufio.NewScanner(f)
	for s.Scan() {
		line := s.Text()
		switch {
		case line == "strings":
			strs = nil
			inStrings = true
		case line == "regexps":
			inStrings = false
		case strings.HasPrefix(line, `"`):
			q, err := strconv.Unquote(line)
			if err != nil {
				panic(err)
			}
			if inStrings {
				strs = append(strs, q)
			} else {
				add(q, strs...)
			}
		}
	}
}

func readFowler(file string) {
	data, err := os.ReadFile(file)
	if err != nil {
		panic(err)
	}
	last := ""
	for _, line := range strings.Split(string(data), "\n") {
		if line == "" || line[0] == '#' {
			continue
		}
		var field []string
		for _, f := range strings.Split(line, "\t") {
			if f != "" {
				field = append(field, f)
			}
		}
		if len(field) < 4 || !strings.ContainsAny(field[0][:1], "BEASKLP?&|;{}:") {
			continue
		}
		for i, f := range field {
			if f == "NULL" {
				field[i] = ""
			}
		}
		if strings.Contains(field[0], "$") {
			for i := 1; i <= 2; i++ {
				if q, err := strconv.Unquote(`"` + field[i] + `"`); err == nil {
					field[i] = q
				}
			}
		}
		if field[1] == "SAME" {
			field[1] = last
		}
		last = field[1]
		if strings.Contains(field[0], "E") {
			add(field[1], field[2])
		}
	}
}

// readGo adds the strings of Go's test tables: for each variable named, the elements' string
// fields at the two positions given, the pattern's and the text's (-1: none).
func readGo(file string, tables map[string][2]int) {
	f, err := parser.ParseFile(token.NewFileSet(), file, nil, 0)
	if err != nil {
		panic(err)
	}
	for _, decl := range f.Decls {
		gen, ok := decl.(*ast.GenDecl)
		if !ok {
			continue
		}
		for _, spec := range gen.Specs {
			vs, ok := spec.(*ast.ValueSpec)
			if !ok || len(vs.Values) != 1 {
				continue
			}
			at, ok := tables[vs.Names[0].Name]
			if !ok {
				continue
			}
			for _, elt := range vs.Values[0].(*ast.CompositeLit).Elts {
				var strs []string
				switch e := elt.(type) {
				case *ast.BasicLit:
					strs = []string{str(e)}
				case *ast.CompositeLit:
					for _, x := range e.Elts {
						if b, ok := x.(*ast.BasicLit); ok && b.Kind == token.STRING {
							strs = append(strs, str(b))
						} else {
							strs = append(strs, "\x00")
						}
					}
				}
				if at[0] >= len(strs) || strs[at[0]] == "\x00" {
					continue
				}
				if at[1] >= 0 && at[1] < len(strs) && strs[at[1]] != "\x00" {
					add(strs[at[0]], strs[at[1]])
				} else {
					add(strs[at[0]])
				}
			}
		}
	}
}

func str(b *ast.BasicLit) string {
	s, err := strconv.Unquote(b.Value)
	if err != nil {
		panic(err)
	}
	return s
}

var atoms = []string{
	"a", "b", "c", "A", "é", "日", `\n`, `\.`, "-", "_", " ", "1",
	"[ab]", "[^a]", "[a-c]", "[^\\n]", `\d`, `\w`, `\W`, `\D`, ".", "(?s:.)", `\pL`, `\p{Greek}`,
	`\PL`, "[[:alpha:]]", "[[:^digit:]]", "[é日]", `[\x{80}-\x{10FFFF}]`,
	"^", "$", `\A`, `\z`, `\b`, `\B`, "(?m:^)", "(?m:$)", "(?i:a)", "(?i:é)", "(?i)[a-c]",
}

var textRunes = []string{"a", "b", "c", "A", "é", "É", "日", "\n", " ", "_", "-", "1", "."}

// random adds n seeded patterns of up to a few operators, each with five texts.
func random(r *rand.Rand, n int) {
	for k := 0; k < n; k++ {
		p := expr(r, 3)
		if _, err := regexp.Compile(p); err != nil {
			continue
		}
		var texts []string
		for k := 0; k < 5; k++ {
			var b strings.Builder
			for j := r.Intn(9); j > 0; j-- {
				b.WriteString(textRunes[r.Intn(len(textRunes))])
			}
			texts = append(texts, b.String())
		}
		add(p, texts...)
	}
}

func expr(r *rand.Rand, depth int) string {
	if depth == 0 {
		return atoms[r.Intn(len(atoms))]
	}
	switch r.Intn(9) {
	case 0, 1:
		return expr(r, depth-1) + expr(r, depth-1)
	case 2:
		return expr(r, depth-1) + "|" + expr(r, depth-1)
	case 3:
		return "(" + expr(r, depth-1) + ")"
	case 4:
		return "(?:" + expr(r, depth-1) + ")" + []string{"*", "+", "?", "*?", "+?", "??"}[r.Intn(6)]
	case 5:
		return "(" + expr(r, depth-1) + ")" + []string{"{2}", "{1,}", "{0,2}", "{1,3}?", "{0}", "*", "+"}[r.Intn(7)]
	case 6:
		return atoms[r.Intn(len(atoms))] + []string{"*", "+", "?", "{2,3}"}[r.Intn(4)]
	case 7:
		return "(?P<g" + strconv.Itoa(r.Intn(100)) + ">" + expr(r, depth-1) + ")"
	default:
		return []string{"(?i)", "(?U)", "(?m)", "(?s)", ""}[r.Intn(5)] + expr(r, depth-1)
	}
}
