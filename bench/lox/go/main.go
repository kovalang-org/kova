package main

import (
	"bufio"
	"fmt"
	"io"
	"os"
	"strings"
)

func (m *machine) run(source string, stderr io.Writer) (status int) {
	tokens, scanErrors := scan(strings.ToValidUTF8(source, "\uFFFD"))
	p := parser{tokens: tokens, symbols: &m.symbols}
	body := p.parse()
	if len(scanErrors)+len(p.errors) > 0 {
		for _, message := range append(scanErrors, p.errors...) {
			fmt.Fprintln(stderr, message)
		}
		return 65
	}
	var r resolver
	r.sequence(body)
	if len(r.errors) > 0 {
		for _, message := range r.errors {
			fmt.Fprintln(stderr, message)
		}
		return 65
	}
	defer func() {
		switch fault := recover().(type) {
		case nil:
		case runtimeFault:
			fmt.Fprintf(stderr, "%s\n[line %d]\n", fault.message, fault.line)
			status = 70
		case outputFault:
			status = 74
		default:
			panic(fault)
		}
	}()
	m.sequence(body, m.globals)
	return 0
}

func cli() int {
	m := newMachine(os.Stdout)
	switch len(os.Args) {
	case 1:
		input := bufio.NewReader(os.Stdin)
		for {
			if _, err := fmt.Print("> "); err != nil {
				return 74
			}
			line, err := input.ReadString('\n')
			if len(line) != 0 {
				m.run(line, os.Stderr)
				if err == io.EOF {
					continue
				}
			}
			if err == io.EOF {
				return 0
			}
			if err != nil {
				return 74
			}
		}
	case 2:
		source, err := os.ReadFile(os.Args[1])
		if err != nil {
			fmt.Fprintf(os.Stderr, "Cannot read '%s'.\n", os.Args[1])
			return 74
		}
		return m.run(string(source), os.Stderr)
	default:
		fmt.Println("Usage: jlox [script]")
		return 64
	}
}

func main() { os.Exit(cli()) }
