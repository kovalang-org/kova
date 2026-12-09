package main

type functionKind uint8

const (
	noFunction functionKind = iota
	function
	method
	initializer
)

type classKind uint8

const (
	noClass classKind = iota
	inClass
	inSubclass
)

type resolver struct {
	scopes   []map[symbol]bool // present but false means declared, not defined
	function functionKind
	class    classKind
	errors   []string
}

func (r *resolver) report(t token, message string) {
	r.errors = append(r.errors, t.diagnostic(message))
}
func (r *resolver) enter() { r.scopes = append(r.scopes, make(map[symbol]bool)) }
func (r *resolver) leave() { r.scopes = r.scopes[:len(r.scopes)-1] }

func (r *resolver) declare(t token) {
	if len(r.scopes) == 0 {
		return
	}
	s := r.scopes[len(r.scopes)-1]
	if _, exists := s[t.id]; exists {
		r.report(t, "Already a variable with this name in this scope.")
	}
	s[t.id] = false
}

func (r *resolver) define(name symbol) {
	if len(r.scopes) != 0 {
		r.scopes[len(r.scopes)-1][name] = true
	}
}

func (r *resolver) local(n *node, name symbol, read bool) {
	for i := len(r.scopes) - 1; i >= 0; i-- {
		initialized, found := r.scopes[i][name]
		if !found {
			continue
		}
		n.depth = len(r.scopes) - i
		if read && n.depth == 1 && !initialized {
			r.report(n.token, "Can't read local variable in its own initializer.")
		}
		return
	}
}

func (r *resolver) sequence(body []*node) {
	for _, n := range body {
		r.resolve(n)
	}
}

func (r *resolver) resolveFunction(n *node, kind functionKind) {
	previous := r.function
	r.function = kind
	r.enter()
	for _, param := range n.params {
		r.declare(param)
		r.define(param.id)
	}
	r.sequence(n.list)
	r.leave()
	r.function = previous
}

func (r *resolver) resolveClass(n *node) {
	previous := r.class
	r.class = inClass
	r.declare(n.token)
	r.define(n.token.id)
	if n.a != nil {
		r.class = inSubclass
		if n.a.token.id == n.token.id {
			r.report(n.a.token, "A class can't inherit from itself.")
		}
		r.resolve(n.a)
		r.enter()
		r.define(superSymbol)
	}
	r.enter()
	r.define(thisSymbol)
	for _, f := range n.list {
		kind := method
		if f.token.id == initSymbol {
			kind = initializer
		}
		r.resolveFunction(f, kind)
	}
	r.leave()
	if n.a != nil {
		r.leave()
	}
	r.class = previous
}

func (r *resolver) resolve(n *node) {
	if n == nil {
		return
	}
	switch n.tag {
	case variable:
		r.local(n, n.token.id, true)
	case assign:
		r.resolve(n.a)
		r.local(n, n.token.id, false)
	case varStmt:
		r.declare(n.token)
		r.resolve(n.a)
		r.define(n.token.id)
	case blockStmt:
		r.enter()
		r.sequence(n.list)
		r.leave()
	case functionStmt:
		r.declare(n.token)
		r.define(n.token.id)
		r.resolveFunction(n, function)
	case returnStmt:
		if r.function == noFunction {
			r.report(n.token, "Can't return from top-level code.")
		}
		if n.a != nil && r.function == initializer {
			r.report(n.token, "Can't return a value from an initializer.")
		}
		r.resolve(n.a)
	case classStmt:
		r.resolveClass(n)
	case thisExpr:
		if r.class == noClass {
			r.report(n.token, "Can't use 'this' outside of a class.")
		}
		r.local(n, thisSymbol, false)
	case superExpr:
		if r.class == noClass {
			r.report(n.token, "Can't use 'super' outside of a class.")
		}
		if r.class == inClass {
			r.report(n.token, "Can't use 'super' in a class with no superclass.")
		}
		r.local(n, superSymbol, false)
	case set:
		r.resolve(n.b)
		r.resolve(n.a)
	default:
		r.resolve(n.a)
		r.resolve(n.b)
		r.resolve(n.c)
		r.sequence(n.list)
	}
}
