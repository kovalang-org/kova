package main

import "strings"

type symbol int

const (
	emptySymbol symbol = iota
	clockSymbol
	thisSymbol
	superSymbol
	initSymbol
)

type symbols struct {
	ids   map[string]symbol
	texts []string
}

func newSymbols() symbols {
	texts := []string{emptySymbol: "", clockSymbol: "clock", thisSymbol: "this", superSymbol: "super", initSymbol: "init"}
	ids := make(map[string]symbol, len(texts))
	for id, text := range texts {
		ids[text] = symbol(id)
	}
	return symbols{ids, texts}
}

func (s *symbols) intern(text string) symbol {
	if id, ok := s.ids[text]; ok {
		return id
	}
	id := symbol(len(s.texts))
	text = strings.Clone(text) // Do not retain the entire source through a substring.
	s.ids[text] = id
	s.texts = append(s.texts, text)
	return id
}
