package main

import "strconv"

type tag uint8

const (
	literal tag = iota
	variable
	assign
	unary
	binary
	logical
	call
	get
	set
	thisExpr
	superExpr
	exprStmt
	printStmt
	varStmt
	blockStmt
	ifStmt
	whileStmt
	functionStmt
	returnStmt
	classStmt
)

// A compact tagged tree. token is the operator, name, or diagnostic location.
// Lists are used for block bodies, parameters, call arguments, and methods.
type node struct {
	tag     tag
	token   token
	value   any
	a, b, c *node
	list    []*node
	params  []token
	depth   int // local: one plus lexical distance; zero: global
}

type parser struct {
	tokens  []token
	symbols *symbols
	at      int
	errors  []string
}

func (p *parser) peek() token     { return p.tokens[p.at] }
func (p *parser) previous() token { return p.tokens[p.at-1] }
func (p *parser) advance() token {
	t := p.peek()
	if t.kind != eof {
		p.at++
	}
	return t
}

func (p *parser) internName(t token) token {
	t.id = p.symbols.intern(t.text)
	return t
}

func (p *parser) take(k kind) bool {
	if p.peek().kind != k {
		return false
	}
	p.advance()
	return true
}

type parseFailure struct{}

func (p *parser) report(t token, message string) {
	p.errors = append(p.errors, t.diagnostic(message))
}

func (p *parser) need(k kind, message string) token {
	if p.peek().kind == k {
		return p.advance()
	}
	p.report(p.peek(), message)
	panic(parseFailure{})
}

func (p *parser) needName(message string) token {
	return p.internName(p.need(identifier, message))
}

func (p *parser) parse() []*node {
	var body []*node
	for p.peek().kind != eof {
		if n := p.recoverDeclaration(); n != nil {
			body = append(body, n)
		}
	}
	return body
}

func (p *parser) recoverDeclaration() *node {
	defer func() {
		if failure := recover(); failure != nil {
			if _, ok := failure.(parseFailure); !ok {
				panic(failure)
			}
			p.advance()
			for p.peek().kind != eof && p.previous().kind != semicolon {
				switch p.peek().kind {
				case classToken, funToken, varToken, forToken, ifToken, whileToken, printToken, returnToken:
					return
				}
				p.advance()
			}
		}
	}()
	return p.declaration()
}

func (p *parser) declaration() *node {
	switch {
	case p.take(classToken):
		n := &node{tag: classStmt, token: p.needName("Expect class name.")}
		if p.take(less) {
			n.a = &node{tag: variable, token: p.needName("Expect superclass name.")}
		}
		p.need(leftBrace, "Expect '{' before class body.")
		for p.peek().kind != rightBrace && p.peek().kind != eof {
			n.list = append(n.list, p.function("method"))
		}
		p.need(rightBrace, "Expect '}' after class body.")
		return n
	case p.take(funToken):
		return p.function("function")
	case p.take(varToken):
		return p.variable()
	default:
		return p.statement()
	}
}

func (p *parser) function(label string) *node {
	n := &node{tag: functionStmt, token: p.needName("Expect " + label + " name.")}
	p.need(leftParen, "Expect '(' after "+label+" name.")
	if p.peek().kind != rightParen {
		for {
			if len(n.params) >= 255 {
				p.report(p.peek(), "Can't have more than 255 parameters.")
			}
			n.params = append(n.params, p.needName("Expect parameter name."))
			if !p.take(comma) {
				break
			}
		}
	}
	p.need(rightParen, "Expect ')' after parameters.")
	p.need(leftBrace, "Expect '{' before "+label+" body.")
	n.list = p.block()
	return n
}

func (p *parser) block() []*node {
	var body []*node
	for p.peek().kind != rightBrace && p.peek().kind != eof {
		if n := p.recoverDeclaration(); n != nil {
			body = append(body, n)
		}
	}
	p.need(rightBrace, "Expect '}' after block.")
	return body
}

func (p *parser) variable() *node {
	n := &node{tag: varStmt, token: p.needName("Expect variable name.")}
	if p.take(equal) {
		n.a = p.expression()
	}
	p.need(semicolon, "Expect ';' after variable declaration.")
	return n
}

func (p *parser) statement() *node {
	t := p.peek()
	switch p.peek().kind {
	case forToken:
		p.advance()
		return p.forLoop()
	case ifToken:
		p.advance()
		p.need(leftParen, "Expect '(' after 'if'.")
		n := &node{tag: ifStmt, a: p.expression()}
		p.need(rightParen, "Expect ')' after if condition.")
		n.b = p.statement()
		if p.take(elseToken) {
			n.c = p.statement()
		}
		return n
	case whileToken:
		p.advance()
		p.need(leftParen, "Expect '(' after 'while'.")
		n := &node{tag: whileStmt, a: p.expression()}
		p.need(rightParen, "Expect ')' after condition.")
		n.b = p.statement()
		return n
	case printToken:
		p.advance()
		n := &node{tag: printStmt, a: p.expression()}
		p.need(semicolon, "Expect ';' after value.")
		return n
	case returnToken:
		p.advance()
		n := &node{tag: returnStmt, token: t}
		if p.peek().kind != semicolon {
			n.a = p.expression()
		}
		p.need(semicolon, "Expect ';' after return value.")
		return n
	case leftBrace:
		p.advance()
		return &node{tag: blockStmt, list: p.block()}
	default:
		return p.exprStatement()
	}
}

func (p *parser) exprStatement() *node {
	n := &node{tag: exprStmt, a: p.expression()}
	p.need(semicolon, "Expect ';' after expression.")
	return n
}

func (p *parser) forLoop() *node {
	p.need(leftParen, "Expect '(' after 'for'.")
	var init, step *node
	if !p.take(semicolon) {
		if p.take(varToken) {
			init = p.variable()
		} else {
			init = p.exprStatement()
		}
	}
	n := &node{tag: whileStmt}
	if p.peek().kind != semicolon {
		n.a = p.expression()
	}
	p.need(semicolon, "Expect ';' after loop condition.")
	if p.peek().kind != rightParen {
		step = &node{tag: exprStmt, a: p.expression()}
	}
	p.need(rightParen, "Expect ')' after for clauses.")
	n.b = p.statement()
	if step != nil {
		n.b = &node{tag: blockStmt, list: []*node{n.b, step}}
	}
	if init != nil {
		return &node{tag: blockStmt, list: []*node{init, n}}
	}
	return n
}

func (p *parser) expression() *node {
	left := p.binary(1)
	if !p.take(equal) {
		return left
	}
	op := p.previous()
	right := p.expression()
	switch left.tag {
	case variable:
		return &node{tag: assign, token: left.token, a: right}
	case get:
		return &node{tag: set, token: left.token, a: left.a, b: right}
	default:
		p.report(op, "Invalid assignment target.")
		return left
	}
}

func precedence(k kind) int {
	switch k {
	case orToken:
		return 1
	case andToken:
		return 2
	case equalEqual, bangEqual:
		return 3
	case less, lessEqual, greater, greaterEqual:
		return 4
	case plus, minus:
		return 5
	case star, slash:
		return 6
	default:
		return 0
	}
}

func (p *parser) binary(min int) *node {
	left := p.unary()
	for precedence(p.peek().kind) >= min {
		op := p.advance()
		t := binary
		if op.kind == orToken || op.kind == andToken {
			t = logical
		}
		left = &node{tag: t, token: op, a: left, b: p.binary(precedence(op.kind) + 1)}
	}
	return left
}

func (p *parser) unary() *node {
	if p.take(bang) || p.take(minus) {
		return &node{tag: unary, token: p.previous(), a: p.unary()}
	}
	expr := p.primary()
	for {
		switch {
		case p.take(leftParen):
			n := &node{tag: call, a: expr}
			if p.peek().kind != rightParen {
				for {
					if len(n.list) >= 255 {
						p.report(p.peek(), "Can't have more than 255 arguments.")
					}
					n.list = append(n.list, p.expression())
					if !p.take(comma) {
						break
					}
				}
			}
			n.token = p.need(rightParen, "Expect ')' after arguments.")
			expr = n
		case p.take(dot):
			expr = &node{tag: get, token: p.needName("Expect property name after '.'."), a: expr}
		default:
			return expr
		}
	}
}

func (p *parser) primary() *node {
	t := p.peek()
	n := &node{tag: literal, token: t}
	switch t.kind {
	case falseToken:
		n.value = false
	case trueToken:
		n.value = true
	case nilToken:
	case stringToken:
		n.value = p.symbols.intern(t.text[1 : len(t.text)-1])
	case numberToken:
		v, _ := strconv.ParseFloat(t.text, 64) // Out of range produces infinity, as in jlox.
		n.value = v
	case identifier:
		n.tag = variable
		n.token = p.internName(t)
	case thisToken:
		n.tag = thisExpr
		n.token.id = thisSymbol
	case superToken:
		p.advance()
		p.need(dot, "Expect '.' after 'super'.")
		n.tag = superExpr
		n.value = p.needName("Expect superclass method name.")
		return n
	case leftParen:
		p.advance()
		n.tag = unary // Preserve grouping so `(a) = 1` is invalid.
		n.a = p.expression()
		p.need(rightParen, "Expect ')' after expression.")
		return n
	default:
		p.report(t, "Expect expression.")
		panic(parseFailure{})
	}
	p.advance()
	return n
}
