use crate::{
    heap::{Heap, Id, Object, Value},
    parser::{Expr, Function, Literal, Local, Stmt},
    scanner::{Kind::*, Token},
    symbols::{Symbol, Symbols},
};
use std::{
    collections::HashMap,
    io::{self, Write},
    rc::Rc,
    time::{SystemTime, UNIX_EPOCH},
};

pub enum Fault {
    Runtime { line: usize, message: String },
    Output(io::Error),
}

impl Fault {
    fn at(token: &Token, message: impl Into<String>) -> Self {
        Self::Runtime {
            line: token.line,
            message: message.into(),
        }
    }
}

type R<T> = Result<T, Fault>;

pub struct Machine<W> {
    heap: Heap,
    globals: Id,
    out: W,
    pub symbols: Symbols,
}

impl<W: Write> Machine<W> {
    pub fn new(out: W) -> Self {
        let mut heap = Heap::new();
        let globals = heap.env(None);
        heap.put(globals, Symbol::CLOCK, Value::Clock);
        Self {
            heap,
            globals,
            out,
            symbols: Symbols::new(),
        }
    }

    pub fn run(&mut self, body: &[Stmt]) -> R<()> {
        self.sequence(body, self.globals).map(|_| ())
    }

    fn sequence(&mut self, body: &[Stmt], env: Id) -> R<Option<Value>> {
        for stmt in body {
            if let Some(value) = self.execute(stmt, env)? {
                return Ok(Some(value));
            }
        }
        Ok(None)
    }

    fn location(&self, local: &Local, env: Id) -> Id {
        local
            .depth
            .get()
            .map_or(self.globals, |depth| self.heap.ancestor(env, depth))
    }

    fn lookup(&self, local: &Local, env: Id) -> R<Value> {
        self.heap
            .names(self.location(local, env))
            .get(&local.name.symbol)
            .copied()
            .ok_or_else(|| {
                Fault::at(
                    &local.name,
                    format!("Undefined variable '{}'.", local.name.text),
                )
            })
    }

    fn optional(&mut self, e: Option<&Expr>, env: Id) -> R<Value> {
        e.map_or(Ok(Value::Nil), |expr| self.eval(expr, env))
    }

    fn execute(&mut self, stmt: &Stmt, env: Id) -> R<Option<Value>> {
        self.heap.collect(self.globals, env);
        match stmt {
            Stmt::Expr(e) => {
                self.eval(e, env)?;
            }
            Stmt::Print(e) => {
                let value = self.eval(e, env)?;
                let text = self.display(&value);
                writeln!(self.out, "{text}").map_err(Fault::Output)?;
            }
            Stmt::Var(name, init) => {
                let value = self.optional(init.as_ref(), env)?;
                self.heap.put(env, name.symbol, value);
            }
            Stmt::Block(body) => {
                let inner = self.heap.env(Some(env));
                return self.sequence(body, inner);
            }
            Stmt::If(cond, then, other) => {
                if self.eval(cond, env)?.truth() {
                    return self.execute(then, env);
                }
                if let Some(other) = other {
                    return self.execute(other, env);
                }
            }
            Stmt::While(cond, body) => loop {
                if let Some(cond) = cond {
                    if !self.eval(cond, env)?.truth() {
                        break;
                    }
                }
                if let Some(value) = self.execute(body, env)? {
                    return Ok(Some(value));
                }
            },
            Stmt::Function(decl) => {
                let id = self.heap.add(Object::Closure {
                    decl: Rc::clone(decl),
                    env,
                    receiver: None,
                });
                self.heap.put(env, decl.name.symbol, Value::Object(id));
            }
            Stmt::Return(_, value) => return self.optional(value.as_ref(), env).map(Some),
            Stmt::Class(name, parent, methods) => {
                self.make_class(name, parent.as_ref(), methods, env)?
            }
        }
        Ok(None)
    }

    fn eval(&mut self, expr: &Expr, env: Id) -> R<Value> {
        Ok(match expr {
            Expr::Literal(lit) => match lit {
                Literal::Nil => Value::Nil,
                Literal::Bool(b) => Value::Bool(*b),
                Literal::Number(n) => Value::Number(*n),
                Literal::Text(s) => Value::Text(*s),
            },
            Expr::Group(e) => return self.eval(e, env),
            Expr::Variable(local) | Expr::This(local) => return self.lookup(local, env),
            Expr::Assign(local, rhs) => {
                let value = self.eval(rhs, env)?;
                let scope = self.location(local, env);
                let name = local.name.symbol;
                if local.depth.get().is_none() && !self.heap.names(scope).contains_key(&name) {
                    return Err(Fault::at(
                        &local.name,
                        format!("Undefined variable '{}'.", local.name.text),
                    ));
                }
                self.heap.put(scope, name, value);
                value
            }
            Expr::Unary(token, e) => {
                let value = self.eval(e, env)?;
                if token.kind == Bang {
                    Value::Bool(!value.truth())
                } else if let Value::Number(n) = value {
                    Value::Number(-n)
                } else {
                    return Err(Fault::at(token, "Operand must be a number."));
                }
            }
            Expr::Logical(a, token, b) => {
                let value = self.eval(a, env)?;
                if value.truth() == (token.kind == Or) {
                    value
                } else {
                    return self.eval(b, env);
                }
            }
            Expr::Binary(a, token, b) => {
                let left = self.eval(a, env)?;
                return self.rooted([left.object()], |m| {
                    let right = m.eval(b, env)?;
                    binary(&mut m.symbols, token, left, right)
                });
            }
            Expr::Call(callee, token, exprs) => {
                let value = self.eval(callee, env)?;
                return self.rooted([value.object(), Some(env)], |m| {
                    let mut args = Vec::with_capacity(exprs.len());
                    for expr in exprs {
                        let arg = m.eval(expr, env)?;
                        m.heap.roots.extend(arg.object());
                        args.push(arg);
                    }
                    m.call(token, value, args)
                });
            }
            Expr::Get(recv, token) => {
                let instance =
                    self.eval_instance(recv, token, env, "Only instances have properties.")?;
                let Object::Instance { class, fields } = self.heap.get(instance) else {
                    unreachable!()
                };
                if let Some(&field) = fields.get(&token.symbol) {
                    field
                } else if let Some(f) = self.method(*class, token.symbol) {
                    Value::Object(self.bind(f, instance))
                } else {
                    return Err(Fault::at(
                        token,
                        format!("Undefined property '{}'.", token.text),
                    ));
                }
            }
            Expr::Set(recv, token, rhs) => {
                let instance =
                    self.eval_instance(recv, token, env, "Only instances have fields.")?;
                let value = self.rooted([Some(instance)], |m| m.eval(rhs, env))?;
                let Object::Instance { fields, .. } = self.heap.get_mut(instance) else {
                    unreachable!()
                };
                fields.insert(token.symbol, value);
                value
            }
            Expr::Super(local, method) => {
                let depth = local.depth.get().expect("resolved super");
                let parent = self.heap.names(self.heap.ancestor(env, depth))[&Symbol::SUPER]
                    .object()
                    .unwrap();
                let instance = self.heap.names(self.heap.ancestor(env, depth - 1))[&Symbol::THIS]
                    .object()
                    .unwrap();
                let f = self.method(parent, method.symbol).ok_or_else(|| {
                    Fault::at(method, format!("Undefined property '{}'.", method.text))
                })?;
                Value::Object(self.bind(f, instance))
            }
        })
    }

    fn rooted<T>(
        &mut self,
        roots: impl IntoIterator<Item = Option<Id>>,
        f: impl FnOnce(&mut Self) -> R<T>,
    ) -> R<T> {
        let first = self.heap.roots.len();
        self.heap.roots.extend(roots.into_iter().flatten());
        let result = f(self);
        self.heap.roots.truncate(first);
        result
    }

    fn eval_instance(&mut self, expr: &Expr, token: &Token, env: Id, message: &str) -> R<Id> {
        self.eval(expr, env)?
            .object()
            .filter(|&id| matches!(self.heap.get(id), Object::Instance { .. }))
            .ok_or_else(|| Fault::at(token, message))
    }

    fn make_class(
        &mut self,
        name: &Token,
        parent: Option<&Local>,
        methods: &[Rc<Function>],
        env: Id,
    ) -> R<()> {
        let (parent, captured) = if let Some(local) = parent {
            let id = self
                .lookup(local, env)?
                .object()
                .filter(|&id| matches!(self.heap.get(id), Object::Class { .. }))
                .ok_or_else(|| Fault::at(&local.name, "Superclass must be a class."))?;
            let captured = self.heap.env(Some(env));
            self.heap.put(captured, Symbol::SUPER, Value::Object(id));
            (Some(id), captured)
        } else {
            (None, env)
        };
        let methods = methods
            .iter()
            .map(|decl| {
                let key = decl.name.symbol;
                let object = Object::Closure {
                    decl: Rc::clone(decl),
                    env: captured,
                    receiver: None,
                };
                (key, self.heap.add(object))
            })
            .collect();
        let id = self.heap.add(Object::Class {
            name: name.symbol,
            parent,
            methods,
        });
        self.heap.put(env, name.symbol, Value::Object(id));
        Ok(())
    }

    fn method(&self, mut class: Id, name: Symbol) -> Option<Id> {
        loop {
            let Object::Class {
                parent, methods, ..
            } = self.heap.get(class)
            else {
                unreachable!()
            };
            if let Some(&id) = methods.get(&name) {
                return Some(id);
            }
            class = (*parent)?;
        }
    }

    fn bind(&mut self, f: Id, instance: Id) -> Id {
        let Object::Closure { decl, env, .. } = self.heap.get(f) else {
            unreachable!()
        };
        let (decl, env) = (Rc::clone(decl), *env);
        let captured = self.heap.env(Some(env));
        self.heap
            .put(captured, Symbol::THIS, Value::Object(instance));
        self.heap.add(Object::Closure {
            decl,
            env: captured,
            receiver: Some(instance),
        })
    }

    fn call(&mut self, token: &Token, callee: Value, args: Vec<Value>) -> R<Value> {
        fn arity(token: &Token, want: usize, got: usize) -> R<()> {
            if got == want {
                Ok(())
            } else {
                Err(Fault::at(
                    token,
                    format!("Expected {want} arguments but got {got}."),
                ))
            }
        }
        let not_callable = || Fault::at(token, "Can only call functions and classes.");
        if matches!(callee, Value::Clock) {
            arity(token, 0, args.len())?;
            let millis = match SystemTime::now().duration_since(UNIX_EPOCH) {
                Ok(delta) => delta.as_millis() as f64,
                Err(e) => -(e.duration().as_millis() as f64),
            };
            return Ok(Value::Number(millis / 1000.0));
        }
        let id = callee.object().ok_or_else(not_callable)?;
        match self.heap.get(id) {
            Object::Closure { decl, .. } => {
                arity(token, decl.params.len(), args.len())?;
                self.invoke(id, args)
            }
            Object::Class { .. } => {
                let init = self.method(id, Symbol::INIT);
                let want = if let Some(f) = init {
                    let Object::Closure { decl, .. } = self.heap.get(f) else {
                        unreachable!()
                    };
                    decl.params.len()
                } else {
                    0
                };
                arity(token, want, args.len())?;
                let instance = self.heap.add(Object::Instance {
                    class: id,
                    fields: HashMap::new(),
                });
                if let Some(f) = init {
                    let bound = self.bind(f, instance);
                    self.invoke(bound, args)
                } else {
                    Ok(Value::Object(instance))
                }
            }
            _ => Err(not_callable()),
        }
    }

    fn invoke(&mut self, f: Id, args: Vec<Value>) -> R<Value> {
        let Object::Closure {
            decl,
            env,
            receiver,
        } = self.heap.get(f)
        else {
            unreachable!()
        };
        let (decl, captured, receiver) = (Rc::clone(decl), *env, *receiver);
        let env = self.heap.env(Some(captured));
        for (param, arg) in decl.params.iter().zip(args) {
            self.heap.put(env, param.symbol, arg);
        }
        let ret = self.sequence(&decl.body, env)?;
        if let Some(instance) = receiver.filter(|_| decl.name.symbol == Symbol::INIT) {
            return Ok(Value::Object(instance));
        }
        Ok(ret.unwrap_or(Value::Nil))
    }

    fn display(&self, v: &Value) -> String {
        match v {
            Value::Nil => "nil".into(),
            Value::Bool(b) => b.to_string(),
            Value::Number(n) => number_text(*n),
            Value::Text(s) => self.symbols.text(*s).into(),
            Value::Clock => "<native fn>".into(),
            Value::Object(id) => match self.heap.get(*id) {
                Object::Closure { decl, .. } => format!("<fn {}>", decl.name.text),
                Object::Class { name, .. } => self.symbols.text(*name).into(),
                Object::Instance { class, .. } => {
                    let Object::Class { name, .. } = self.heap.get(*class) else {
                        unreachable!()
                    };
                    format!("{} instance", self.symbols.text(*name))
                }
                _ => unreachable!(),
            },
        }
    }
}

fn binary(symbols: &mut Symbols, op: &Token, a: Value, b: Value) -> R<Value> {
    use Value::{Bool, Number, Text};
    match op.kind {
        EqualEqual => return Ok(Bool(a.equal(&b))),
        BangEqual => return Ok(Bool(!a.equal(&b))),
        _ => (),
    }
    if let (Number(x), Number(y)) = (&a, &b) {
        return Ok(match op.kind {
            Plus => Number(x + y),
            Minus => Number(x - y),
            Star => Number(x * y),
            Slash => Number(x / y),
            Greater => Bool(x > y),
            GreaterEqual => Bool(x >= y),
            Less => Bool(x < y),
            LessEqual => Bool(x <= y),
            _ => unreachable!(),
        });
    }
    if op.kind == Plus {
        if let (Text(x), Text(y)) = (a, b) {
            let text = format!("{}{}", symbols.text(x), symbols.text(y));
            return Ok(Text(symbols.intern(&text)));
        }
        return Err(Fault::at(
            op,
            "Operands must be two numbers or two strings.",
        ));
    }
    Err(Fault::at(op, "Operands must be numbers."))
}

fn number_text(n: f64) -> String {
    if n.is_nan() {
        return "NaN".into();
    }
    if n == f64::INFINITY {
        return "Infinity".into();
    }
    if n == f64::NEG_INFINITY {
        return "-Infinity".into();
    }
    if n == 0.0 || (0.001..10000000.0).contains(&n.abs()) {
        return n.to_string();
    }
    let text = format!("{n:E}");
    let (mantissa, exp) = text.split_once('E').expect("scientific notation");
    if mantissa.contains('.') {
        text
    } else {
        format!("{mantissa}.0E{exp}")
    }
}
