package main

import (
	"fmt"
	"unicode/utf8"
)

type kind uint8

const (
	leftParen kind = iota
	rightParen
	leftBrace
	rightBrace
	comma
	dot
	minus
	plus
	semicolon
	slash
	star
	bang
	bangEqual
	equal
	equalEqual
	greater
	greaterEqual
	less
	lessEqual
	identifier
	stringToken
	numberToken
	andToken
	classToken
	elseToken
	falseToken
	forToken
	funToken
	ifToken
	nilToken
	orToken
	printToken
	returnToken
	superToken
	thisToken
	trueToken
	varToken
	whileToken
	eof
)

var keywords = map[string]kind{
	"and": andToken, "class": classToken, "else": elseToken, "false": falseToken,
	"for": forToken, "fun": funToken, "if": ifToken, "nil": nilToken, "or": orToken,
	"print": printToken, "return": returnToken, "super": superToken, "this": thisToken,
	"true": trueToken, "var": varToken, "while": whileToken,
}

type token struct {
	kind kind
	text string
	line int
	id   symbol
}

func (t token) diagnostic(message string) string {
	if t.kind == eof {
		return fmt.Sprintf("[line %d] Error at end: %s", t.line, message)
	}
	return fmt.Sprintf("[line %d] Error at '%s': %s", t.line, t.text, message)
}

type scanner struct {
	source   string
	at, line int
	tokens   []token
	errors   []string
}

func alpha(c byte) bool { return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c == '_' }
func digit(c byte) bool { return c >= '0' && c <= '9' }

func (s *scanner) take(c byte) bool {
	if s.at == len(s.source) || s.source[s.at] != c {
		return false
	}
	s.at++
	return true
}

func (s *scanner) problem(message string) {
	s.errors = append(s.errors, fmt.Sprintf("[line %d] Error: %s", s.line, message))
}

func (s *scanner) next(start int) (kind, bool) {
	c := s.source[start]
	switch c {
	case '(':
		return leftParen, true
	case ')':
		return rightParen, true
	case '{':
		return leftBrace, true
	case '}':
		return rightBrace, true
	case ',':
		return comma, true
	case '.':
		return dot, true
	case '-':
		return minus, true
	case '+':
		return plus, true
	case ';':
		return semicolon, true
	case '*':
		return star, true
	case '!':
		if s.take('=') {
			return bangEqual, true
		}
		return bang, true
	case '=':
		if s.take('=') {
			return equalEqual, true
		}
		return equal, true
	case '<':
		if s.take('=') {
			return lessEqual, true
		}
		return less, true
	case '>':
		if s.take('=') {
			return greaterEqual, true
		}
		return greater, true
	case '/':
		if !s.take('/') {
			return slash, true
		}
		for s.at < len(s.source) && s.source[s.at] != '\n' {
			s.at++
		}
		return 0, false
	case ' ', '\r', '\t':
		return 0, false
	case '\n':
		s.line++
		return 0, false
	case '"':
		for s.at < len(s.source) && s.source[s.at] != '"' {
			if s.source[s.at] == '\n' {
				s.line++
			}
			s.at++
		}
		if s.take('"') {
			return stringToken, true
		}
		s.problem("Unterminated string.")
		return 0, false
	}
	if digit(c) {
		s.digits()
		if s.at+1 < len(s.source) && s.source[s.at] == '.' && digit(s.source[s.at+1]) {
			s.at++
			s.digits()
		}
		return numberToken, true
	}
	if alpha(c) {
		for s.at < len(s.source) && (alpha(s.source[s.at]) || digit(s.source[s.at])) {
			s.at++
		}
		if kw, ok := keywords[s.source[start:s.at]]; ok {
			return kw, true
		}
		return identifier, true
	}
	_, size := utf8.DecodeRuneInString(s.source[start:])
	s.at = start + size
	s.problem("Unexpected character.")
	if size == 4 {
		s.problem("Unexpected character.")
	} // jlox sees two UTF-16 units.
	return 0, false
}

func (s *scanner) digits() {
	for s.at < len(s.source) && digit(s.source[s.at]) {
		s.at++
	}
}

func scan(source string) ([]token, []string) {
	s := scanner{source: source, line: 1}
	for s.at < len(source) {
		start := s.at
		s.at++
		if k, ok := s.next(start); ok {
			s.tokens = append(s.tokens, token{kind: k, text: source[start:s.at], line: s.line})
		}
	}
	return append(s.tokens, token{kind: eof, line: s.line}), s.errors
}
