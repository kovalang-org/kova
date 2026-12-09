package main

import (
	"bytes"
	"path/filepath"
	"strings"
)

type language string

const (
	c          language = "C"
	cpp        language = "C++"
	goLang     language = "Go"
	rust       language = "Rust"
	zig        language = "Zig"
	python     language = "Python"
	javascript language = "JavaScript"
	typescript language = "TypeScript"
	java       language = "Java"
	kova       language = "Kova"
	shell      language = "Shell"
	markdown   language = "Markdown"
	jsonLang   language = "JSON"
	yaml       language = "YAML"
	toml       language = "TOML"
	html       language = "HTML"
	css        language = "CSS"
	lua        language = "Lua"
	ruby       language = "Ruby"
	sql        language = "SQL"
)

func languageOf(name string) language {
	switch filepath.Ext(name) {
	case ".c", ".h":
		return c
	case ".cpp", ".cc", ".cxx", ".hpp", ".hh", ".hxx":
		return cpp
	case ".go":
		return goLang
	case ".rs":
		return rust
	case ".zig":
		return zig
	case ".py", ".pyw":
		return python
	case ".js", ".mjs", ".cjs", ".jsx":
		return javascript
	case ".ts", ".mts", ".cts", ".tsx":
		return typescript
	case ".java":
		return java
	case ".kova":
		return kova
	case ".sh", ".bash", ".zsh":
		return shell
	case ".md", ".markdown":
		return markdown
	case ".json":
		return jsonLang
	case ".yaml", ".yml":
		return yaml
	case ".toml":
		return toml
	case ".html", ".htm":
		return html
	case ".css":
		return css
	case ".lua":
		return lua
	case ".rb":
		return ruby
	case ".sql":
		return sql
	default:
		return ""
	}
}

type rules struct {
	line, open, close, quotes, triple string
	nested                            bool
}

func (lang language) rules() rules {
	switch lang {
	case c, cpp, javascript, typescript, java:
		return rules{line: "//", open: "/*", close: "*/", quotes: `"'`}
	case goLang:
		return rules{line: "//", open: "/*", close: "*/", quotes: "\"'`"}
	case rust:
		return rules{line: "//", open: "/*", close: "*/", quotes: `"'`, nested: true}
	case zig:
		return rules{line: "//", quotes: `"'`}
	case kova:
		return rules{line: "//", quotes: `"'`, triple: `"`}
	case python, toml:
		return rules{line: "#", quotes: `"'`, triple: `"'`}
	case yaml, ruby:
		return rules{line: "#", quotes: `"'`}
	case shell:
		return rules{line: "#", quotes: "\"'`"}
	case html:
		return rules{open: "<!--", close: "-->", quotes: `"'`}
	case markdown:
		return rules{open: "<!--", close: "-->", quotes: "`"}
	case jsonLang:
		return rules{quotes: `"`}
	case css:
		return rules{open: "/*", close: "*/", quotes: `"'`}
	case lua:
		return rules{line: "--", quotes: `"'`}
	case sql:
		return rules{line: "--", open: "/*", close: "*/", quotes: `"'`, nested: true}
	}
	panic("unknown language")
}

type counts struct {
	Files   uint64 `json:"files"`
	Blank   uint64 `json:"blank"`
	Comment uint64 `json:"comment"`
	Code    uint64 `json:"code"`
}

func (dst *counts) add(src counts) {
	dst.Files += src.Files
	dst.Blank += src.Blank
	dst.Comment += src.Comment
	dst.Code += src.Code
}

type lexer struct {
	rawEnd                      string
	depth, width, longWidth     int
	quote                       byte
	escapes, acrossLines, inTag bool
}

func at(line []byte, i int, marker string) bool {
	return marker != "" && bytes.HasPrefix(line[i:], []byte(marker))
}

func space(b byte) bool { return b == ' ' || b == '\t' || b == '\r' || b == '\v' || b == '\f' }

func (lang language) hashBoundary(line []byte, i int) bool {
	if i == 0 {
		return true
	}
	switch lang {
	case shell:
		return space(line[i-1]) || strings.IndexByte(";|&()<>", line[i-1]) >= 0
	case yaml:
		return space(line[i-1])
	default:
		return true
	}
}

func luaDelimiter(line []byte, start int, bracket byte) int {
	if start >= len(line) || line[start] != bracket {
		return 0
	}
	i := start + 1
	for i < len(line) && line[i] == '=' {
		i++
	}
	if i < len(line) && line[i] == bracket {
		return i - start + 1
	}
	return 0
}

func directive(line []byte, marker string) bool {
	return at(line, 0, marker) && (len(line) == len(marker) || space(line[len(marker)]))
}

// Return the length of the raw opener, or zero. Build the closing marker once.
func (l *lexer) rawOpen(lang language, line []byte, start int) int {
	if lang == rust && line[start] == 'r' {
		end := start + 1
		for end < len(line) && line[end] == '#' {
			end++
		}
		if end < len(line) && line[end] == '"' {
			l.rawEnd = `"` + string(line[start+1:end])
			return end - start + 1
		}
	} else if lang == cpp && at(line, start, `R"`) {
		name := start + 2
		for end := name; end < len(line) && end-name <= 16; end++ {
			b := line[end]
			if b == '(' {
				l.rawEnd = ")" + string(line[name:end]) + `"`
				return end - start + 1
			}
			if space(b) || b == ')' || b == '\\' {
				break
			}
		}
	}
	return 0
}

func (l *lexer) scanLine(row *counts, lang language, r rules, line []byte) {
	if lang == ruby && l.quote == 0 {
		if l.depth > 0 {
			row.Comment++
			if directive(line, "=end") {
				l.depth = 0
			}
			return
		}
		if directive(line, "=begin") {
			l.depth = 1
			row.Comment++
			return
		}
	}
	code := l.quote != 0 || l.rawEnd != "" || (l.longWidth != 0 && l.depth == 0)
	comment := l.depth != 0
	continued := false
	for i := 0; i < len(line); {
		b := line[i]
		switch {
		case l.rawEnd != "":
			if at(line, i, l.rawEnd) {
				i += len(l.rawEnd)
				l.rawEnd = ""
			} else {
				i++
			}
		case l.longWidth != 0:
			if luaDelimiter(line, i, ']') == l.longWidth {
				i += l.longWidth
				l.longWidth, l.depth = 0, 0
			} else {
				i++
			}
		case l.depth > 0:
			switch {
			case at(line, i, r.close):
				l.depth--
				i += len(r.close)
			case r.nested && at(line, i, r.open):
				l.depth++
				i += len(r.open)
			default:
				i++
			}
		case l.quote != 0:
			if l.escapes && b == '\\' {
				if i+1 == len(line) {
					continued = true
				}
				i += 2
			} else if b == l.quote && (l.width == 1 || triplet(line, i)) {
				i += l.width
				l.quote = 0
			} else {
				i++
			}
		case at(line, i, r.open):
			comment = true
			l.depth = 1
			i += len(r.open)
		case at(line, i, r.line) && lang.hashBoundary(line, i):
			comment = true
			if lang == lua {
				if width := luaDelimiter(line, i+2, '['); width != 0 {
					l.longWidth, l.depth = width, 1
					i += 2 + width
					continue
				}
			}
			i = len(line)
		case space(b):
			i++
		default:
			code = true
			if width := l.rawOpen(lang, line, i); width != 0 {
				i += width
				continue
			}
			if lang == lua && b == '[' {
				if width := luaDelimiter(line, i, '['); width != 0 {
					l.longWidth = width
					i += width
					continue
				}
			}
			if lang == zig && at(line, i, `\\`) {
				i = len(line)
				continue
			}
			if lang == html {
				if b == '<' {
					l.inTag = true
				}
				if b == '>' {
					l.inTag = false
				}
			}
			template := b == '`' && (lang == javascript || lang == typescript)
			lifetime := lang == rust && b == '\'' && !(i+2 < len(line) && (line[i+2] == '\'' || line[i+1] == '\\'))
			if (strings.IndexByte(r.quotes, b) >= 0 || template) && !lifetime && (lang != html || l.inTag) {
				l.quote, l.width = b, 1
				if (strings.IndexByte(r.triple, b) >= 0 || (lang == java && b == '"')) && triplet(line, i) {
					l.width = 3
				}
				l.escapes = !(lang == goLang && b == '`') && !((lang == shell || lang == toml) && b == '\'') && lang != html && lang != sql
				l.acrossLines = l.width == 3 || template || (lang == goLang && b == '`') || lang == html || lang == shell || lang == sql || lang == ruby || (lang == rust && b == '"')
				i += l.width
			} else if lang == shell && b == '\\' && i+1 < len(line) {
				i += 2
			} else {
				i++
			}
		}
	}
	if !l.acrossLines && !continued {
		l.quote = 0
	}
	switch {
	case code:
		row.Code++
	case comment:
		row.Comment++
	default:
		row.Blank++
	}
}

func triplet(line []byte, i int) bool {
	return i+2 < len(line) && line[i] == line[i+1] && line[i] == line[i+2]
}

func count(lang language, input []byte) counts {
	row := counts{Files: 1}
	var l lexer
	r := lang.rules()
	for len(input) != 0 {
		line, rest, newline := bytes.Cut(input, []byte{'\n'})
		if newline {
			line = bytes.TrimSuffix(line, []byte{'\r'})
		}
		l.scanLine(&row, lang, r, line)
		input = rest
	}
	return row
}
