use crate::{
    parser::{Expr, Function, Local, Stmt},
    scanner::Token,
    symbols::Symbol,
};
use std::collections::HashMap;

#[derive(Clone, Copy, PartialEq, Eq)]
enum FunctionKind {
    None,
    Function,
    Method,
    Init,
}
#[derive(Clone, Copy, PartialEq, Eq)]
enum ClassKind {
    None,
    Class,
    Subclass,
}

struct Resolver {
    scopes: Vec<HashMap<Symbol, bool>>,
    function: FunctionKind,
    class: ClassKind,
    errors: Vec<String>,
}

pub fn resolve(body: &[Stmt]) -> Vec<String> {
    let mut r = Resolver {
        scopes: Vec::new(),
        function: FunctionKind::None,
        class: ClassKind::None,
        errors: Vec::new(),
    };
    r.sequence(body);
    r.errors
}

impl Resolver {
    fn report(&mut self, token: &Token, message: &str) {
        self.errors.push(token.diagnostic(message));
    }
    fn enter(&mut self) {
        self.scopes.push(HashMap::new());
    }
    fn leave(&mut self) {
        self.scopes.pop();
    }
    fn declare(&mut self, name: &Token) {
        if let Some(scope) = self.scopes.last_mut() {
            if scope.insert(name.symbol, false).is_some() {
                self.report(name, "Already a variable with this name in this scope.");
            }
        }
    }
    fn define(&mut self, name: Symbol) {
        if let Some(scope) = self.scopes.last_mut() {
            scope.insert(name, true);
        }
    }
    fn local(&mut self, local: &Local, read: bool) {
        for (depth, scope) in self.scopes.iter().rev().enumerate() {
            if let Some(&ready) = scope.get(&local.name.symbol) {
                local.depth.set(Some(depth));
                if read && depth == 0 && !ready {
                    self.report(
                        &local.name,
                        "Can't read local variable in its own initializer.",
                    );
                }
                break;
            }
        }
    }
    fn sequence(&mut self, body: &[Stmt]) {
        for stmt in body {
            self.stmt(stmt);
        }
    }
    fn function(&mut self, f: &Function, kind: FunctionKind) {
        let old = std::mem::replace(&mut self.function, kind);
        self.enter();
        for param in &f.params {
            self.declare(param);
            self.define(param.symbol);
        }
        self.sequence(&f.body);
        self.leave();
        self.function = old;
    }
    fn stmt(&mut self, stmt: &Stmt) {
        match stmt {
            Stmt::Expr(e) | Stmt::Print(e) => self.expr(e),
            Stmt::Var(name, init) => {
                self.declare(name);
                if let Some(init) = init {
                    self.expr(init);
                }
                self.define(name.symbol);
            }
            Stmt::Block(body) => {
                self.enter();
                self.sequence(body);
                self.leave();
            }
            Stmt::If(cond, then, other) => {
                self.expr(cond);
                self.stmt(then);
                if let Some(other) = other {
                    self.stmt(other);
                }
            }
            Stmt::While(cond, body) => {
                if let Some(cond) = cond {
                    self.expr(cond);
                }
                self.stmt(body);
            }
            Stmt::Function(f) => {
                self.declare(&f.name);
                self.define(f.name.symbol);
                self.function(f, FunctionKind::Function);
            }
            Stmt::Return(token, value) => {
                if self.function == FunctionKind::None {
                    self.report(token, "Can't return from top-level code.");
                }
                if let Some(value) = value {
                    if self.function == FunctionKind::Init {
                        self.report(token, "Can't return a value from an initializer.");
                    }
                    self.expr(value);
                }
            }
            Stmt::Class(name, parent, methods) => {
                let old = self.class;
                self.class = ClassKind::Class;
                self.declare(name);
                self.define(name.symbol);
                if let Some(parent) = parent {
                    self.class = ClassKind::Subclass;
                    if parent.name.symbol == name.symbol {
                        self.report(&parent.name, "A class can't inherit from itself.");
                    }
                    self.local(parent, true);
                    self.enter();
                    self.define(Symbol::SUPER);
                }
                self.enter();
                self.define(Symbol::THIS);
                for method in methods {
                    let kind = if method.name.symbol == Symbol::INIT {
                        FunctionKind::Init
                    } else {
                        FunctionKind::Method
                    };
                    self.function(method, kind);
                }
                self.leave();
                if parent.is_some() {
                    self.leave();
                }
                self.class = old;
            }
        }
    }
    fn expr(&mut self, expr: &Expr) {
        match expr {
            Expr::Literal(_) => (),
            Expr::Variable(local) => self.local(local, true),
            Expr::Assign(local, rhs) => {
                self.expr(rhs);
                self.local(local, false);
            }
            Expr::Group(e) | Expr::Unary(_, e) | Expr::Get(e, _) => self.expr(e),
            Expr::Binary(a, _, b) | Expr::Logical(a, _, b) => {
                self.expr(a);
                self.expr(b);
            }
            Expr::Set(a, _, b) => {
                self.expr(b);
                self.expr(a);
            }
            Expr::Call(callee, _, args) => {
                self.expr(callee);
                for arg in args {
                    self.expr(arg);
                }
            }
            Expr::This(local) => {
                if self.class == ClassKind::None {
                    self.report(&local.name, "Can't use 'this' outside of a class.");
                }
                self.local(local, false);
            }
            Expr::Super(local, _) => {
                match self.class {
                    ClassKind::None => {
                        self.report(&local.name, "Can't use 'super' outside of a class.")
                    }
                    ClassKind::Class => self.report(
                        &local.name,
                        "Can't use 'super' in a class with no superclass.",
                    ),
                    ClassKind::Subclass => (),
                }
                self.local(local, false);
            }
        }
    }
}
