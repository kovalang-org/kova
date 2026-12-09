package main

import (
	"fmt"
	"io"
	"math"
	"strconv"
	"strings"
	"time"
)

type env struct {
	parent *env
	names  map[symbol]any
}

func newEnv(parent *env) *env { return &env{parent: parent, names: make(map[symbol]any)} }
func (e *env) ancestor(steps int) *env {
	for i := 0; i < steps; i++ {
		e = e.parent
	}
	return e
}

type callable interface {
	call(*machine, token, []any) any
}

type closure struct {
	decl     *node
	env      *env
	receiver *instance
}

func (f *closure) call(m *machine, t token, args []any) any {
	checkArity(t, len(f.decl.params), len(args))
	return f.invoke(m, args)
}
func (f *closure) String() string { return "<fn " + f.decl.token.text + ">" }
func (f *closure) invoke(m *machine, args []any) any {
	e := newEnv(f.env)
	for i, param := range f.decl.params {
		e.names[param.id] = args[i]
	}
	value, _ := m.sequence(f.decl.list, e)
	if f.receiver != nil && f.decl.token.id == initSymbol {
		return f.receiver
	}
	return value
}
func (f *closure) bind(i *instance) *closure {
	e := newEnv(f.env)
	e.names[thisSymbol] = i
	return &closure{f.decl, e, i}
}

type clock struct{}

func (*clock) String() string { return "<native fn>" }
func (*clock) call(_ *machine, t token, args []any) any {
	checkArity(t, 0, len(args))
	return float64(time.Now().UnixMilli()) / 1000
}

type class struct {
	name    string
	parent  *class
	methods map[symbol]*closure
}

func (c *class) method(name symbol) *closure {
	for at := c; at != nil; at = at.parent {
		if f := at.methods[name]; f != nil {
			return f
		}
	}
	return nil
}
func (c *class) String() string { return c.name }
func (c *class) call(m *machine, t token, args []any) any {
	init := c.method(initSymbol)
	arity := 0
	if init != nil {
		arity = len(init.decl.params)
	}
	checkArity(t, arity, len(args))
	i := &instance{c, make(map[symbol]any)}
	if init != nil {
		return init.bind(i).invoke(m, args)
	}
	return i
}

type instance struct {
	class  *class
	fields map[symbol]any
}

func (i *instance) String() string { return i.class.name + " instance" }

type runtimeFault struct {
	line    int
	message string
}
type outputFault struct{ err error }

func fail(t token, text string) { panic(runtimeFault{t.line, text}) }

func checkArity(t token, want, got int) {
	if want != got {
		fail(t, fmt.Sprintf("Expected %d arguments but got %d.", want, got))
	}
}

func truth(v any) bool {
	if b, ok := v.(bool); ok {
		return b
	}
	return v != nil
}

func equalValues(a, b any) bool {
	if x, ok := a.(float64); ok {
		y, sameKind := b.(float64)
		return sameKind && (math.Float64bits(x) == math.Float64bits(y) || math.IsNaN(x) && math.IsNaN(y))
	}
	return a == b // All non-number Lox values are comparable, with pointer identity for objects.
}

func numberText(n float64) string {
	switch {
	case math.IsNaN(n):
		return "NaN"
	case math.IsInf(n, 1):
		return "Infinity"
	case math.IsInf(n, -1):
		return "-Infinity"
	case n == 0 || math.Abs(n) >= 0.001 && math.Abs(n) < 10000000:
		return strconv.FormatFloat(n, 'f', -1, 64)
	}
	mantissa, exp, _ := strings.Cut(strconv.FormatFloat(n, 'e', -1, 64), "e")
	if !strings.Contains(mantissa, ".") {
		mantissa += ".0"
	}
	exponent, _ := strconv.Atoi(exp)
	return mantissa + "E" + strconv.Itoa(exponent)
}

func (m *machine) stringify(v any) string {
	switch v := v.(type) {
	case nil:
		return "nil"
	case float64:
		return numberText(v)
	case symbol:
		return m.symbols.texts[v]
	default:
		return fmt.Sprint(v)
	}
}

type machine struct {
	globals *env
	out     io.Writer
	symbols symbols
}

func newMachine(out io.Writer) *machine {
	globals := newEnv(nil)
	globals.names[clockSymbol] = &clock{}
	return &machine{globals, out, newSymbols()}
}

func (m *machine) location(n *node, e *env) *env {
	if n.depth == 0 {
		return m.globals
	}
	return e.ancestor(n.depth - 1)
}

func (m *machine) sequence(body []*node, e *env) (any, bool) {
	for _, n := range body {
		if ret, done := m.execute(n, e); done {
			return ret, true
		}
	}
	return nil, false
}

func (m *machine) execute(n *node, e *env) (any, bool) {
	if n == nil {
		return nil, false
	}
	switch n.tag {
	case exprStmt:
		m.eval(n.a, e)
	case printStmt:
		if _, err := fmt.Fprintln(m.out, m.stringify(m.eval(n.a, e))); err != nil {
			panic(outputFault{err})
		}
	case varStmt:
		e.names[n.token.id] = m.eval(n.a, e)
	case blockStmt:
		return m.sequence(n.list, newEnv(e))
	case ifStmt:
		if truth(m.eval(n.a, e)) {
			return m.execute(n.b, e)
		}
		return m.execute(n.c, e)
	case whileStmt:
		for n.a == nil || truth(m.eval(n.a, e)) {
			if ret, done := m.execute(n.b, e); done {
				return ret, true
			}
		}
	case functionStmt:
		e.names[n.token.id] = &closure{decl: n, env: e}
	case returnStmt:
		return m.eval(n.a, e), true
	case classStmt:
		c := &class{name: n.token.text, methods: make(map[symbol]*closure)}
		captured := e
		if n.a != nil {
			var ok bool
			c.parent, ok = m.eval(n.a, e).(*class)
			if !ok {
				fail(n.a.token, "Superclass must be a class.")
			}
			captured = newEnv(e)
			captured.names[superSymbol] = c.parent
		}
		for _, f := range n.list {
			c.methods[f.token.id] = &closure{decl: f, env: captured}
		}
		e.names[n.token.id] = c
	}
	return nil, false
}

func (m *machine) eval(n *node, e *env) any {
	if n == nil {
		return nil
	}
	t := n.token
	switch n.tag {
	case literal:
		return n.value
	case variable, thisExpr:
		if v, ok := m.location(n, e).names[t.id]; ok {
			return v
		}
		fail(t, "Undefined variable '"+t.text+"'.")
	case assign:
		v := m.eval(n.a, e)
		scope := m.location(n, e)
		if n.depth == 0 {
			if _, ok := scope.names[t.id]; !ok {
				fail(t, "Undefined variable '"+t.text+"'.")
			}
		}
		scope.names[t.id] = v
		return v
	case unary:
		v := m.eval(n.a, e)
		if t.kind == bang {
			return !truth(v)
		}
		if t.kind != minus {
			return v
		}
		if x, ok := v.(float64); ok {
			return -x
		}
		fail(t, "Operand must be a number.")
	case logical:
		a := m.eval(n.a, e)
		if truth(a) == (t.kind == orToken) {
			return a
		}
		return m.eval(n.b, e)
	case binary:
		return m.applyBinary(t, m.eval(n.a, e), m.eval(n.b, e))
	case call:
		fn := m.eval(n.a, e)
		args := make([]any, len(n.list))
		for i, arg := range n.list {
			args[i] = m.eval(arg, e)
		}
		f, ok := fn.(callable)
		if !ok {
			fail(t, "Can only call functions and classes.")
		}
		return f.call(m, t, args)
	case get, set:
		i, ok := m.eval(n.a, e).(*instance)
		if n.tag == set {
			if !ok {
				fail(t, "Only instances have fields.")
			}
			value := m.eval(n.b, e)
			i.fields[t.id] = value
			return value
		}
		if !ok {
			fail(t, "Only instances have properties.")
		}
		if v, ok := i.fields[t.id]; ok {
			return v
		}
		if f := i.class.method(t.id); f != nil {
			return f.bind(i)
		}
		fail(t, "Undefined property '"+t.text+"'.")
	case superExpr:
		name := n.value.(token)
		parent := e.ancestor(n.depth - 1).names[superSymbol].(*class)
		f := parent.method(name.id)
		if f == nil {
			fail(name, "Undefined property '"+name.text+"'.")
		}
		return f.bind(e.ancestor(n.depth - 2).names[thisSymbol].(*instance))
	}
	panic("not an expression")
}

func (m *machine) applyBinary(t token, a, b any) any {
	switch t.kind {
	case equalEqual:
		return equalValues(a, b)
	case bangEqual:
		return !equalValues(a, b)
	}
	if x, ok := a.(float64); ok {
		if y, ok := b.(float64); ok {
			switch t.kind {
			case plus:
				return x + y
			case minus:
				return x - y
			case star:
				return x * y
			case slash:
				return x / y
			case greater:
				return x > y
			case greaterEqual:
				return x >= y
			case less:
				return x < y
			case lessEqual:
				return x <= y
			}
		}
	}
	if t.kind == plus {
		x, xOK := a.(symbol)
		y, yOK := b.(symbol)
		if xOK && yOK {
			return m.symbols.intern(m.symbols.texts[x] + m.symbols.texts[y])
		}
		fail(t, "Operands must be two numbers or two strings.")
	}
	fail(t, "Operands must be numbers.")
	panic("unreachable")
}
