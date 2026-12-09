use crate::{
    scanner::{
        Kind::{self, *},
        Token,
    },
    symbols::{Symbol, Symbols},
};
use std::{cell::Cell, rc::Rc};

pub enum Literal {
    Nil,
    Bool(bool),
    Number(f64),
    Text(Symbol),
}

pub struct Local {
    pub name: Token,
    pub depth: Cell<Option<usize>>,
}

impl Local {
    fn new(name: Token) -> Self {
        Self {
            name,
            depth: Cell::new(None),
        }
    }
}

pub type E = Box<Expr>;
pub enum Expr {
    Literal(Literal),
    Variable(Local),
    Assign(Local, E),
    Group(E),
    Unary(Token, E),
    Binary(E, Token, E),
    Logical(E, Token, E),
    Call(E, Token, Vec<Expr>),
    Get(E, Token),
    Set(E, Token, E),
    This(Local),
    Super(Local, Token),
}

pub struct Function {
    pub name: Token,
    pub params: Vec<Token>,
    pub body: Vec<Stmt>,
}

pub enum Stmt {
    Expr(Expr),
    Print(Expr),
    Var(Token, Option<Expr>),
    Block(Vec<Stmt>),
    If(Expr, Box<Stmt>, Option<Box<Stmt>>),
    While(Option<Expr>, Box<Stmt>),
    Function(Rc<Function>),
    Return(Token, Option<Expr>),
    Class(Token, Option<Local>, Vec<Rc<Function>>),
}

type P<T> = Result<T, ()>;

struct Parser<'a> {
    tokens: &'a [Token],
    symbols: &'a mut Symbols,
    at: usize,
    errors: Vec<String>,
}

pub fn parse(tokens: &[Token], symbols: &mut Symbols) -> (Vec<Stmt>, Vec<String>) {
    let mut p = Parser {
        tokens,
        symbols,
        at: 0,
        errors: Vec::new(),
    };
    let mut body = Vec::new();
    while p.peek().kind != End {
        if let Some(n) = p.recover_declaration() {
            body.push(n);
        }
    }
    (body, p.errors)
}

impl Parser<'_> {
    fn peek(&self) -> &Token {
        &self.tokens[self.at]
    }
    fn previous(&self) -> &Token {
        &self.tokens[self.at - 1]
    }
    fn advance(&mut self) -> Token {
        let t = self.peek().clone();
        if t.kind != End {
            self.at += 1;
        }
        t
    }
    fn intern_name(&mut self, mut token: Token) -> Token {
        token.symbol = self.symbols.intern(&token.text);
        token
    }
    fn take(&mut self, k: Kind) -> bool {
        if self.peek().kind != k {
            return false;
        }
        self.at += 1;
        true
    }
    fn report_here(&mut self, message: &str) {
        self.errors.push(self.peek().diagnostic(message));
    }
    fn need(&mut self, k: Kind, message: &str) -> P<Token> {
        if self.peek().kind == k {
            return Ok(self.advance());
        }
        self.report_here(message);
        Err(())
    }
    fn need_name(&mut self, message: &str) -> P<Token> {
        let token = self.need(Identifier, message)?;
        Ok(self.intern_name(token))
    }
    fn recover_declaration(&mut self) -> Option<Stmt> {
        match self.declaration() {
            Ok(stmt) => Some(stmt),
            Err(()) => {
                self.advance();
                while self.peek().kind != End && self.previous().kind != Semicolon {
                    match self.peek().kind {
                        Class | Fun | Var | For | If | While | Print | Return => break,
                        _ => {
                            self.advance();
                        }
                    }
                }
                None
            }
        }
    }
    fn declaration(&mut self) -> P<Stmt> {
        if self.take(Class) {
            let name = self.need_name("Expect class name.")?;
            let parent = if self.take(Less) {
                Some(Local::new(self.need_name("Expect superclass name.")?))
            } else {
                None
            };
            self.need(LeftBrace, "Expect '{' before class body.")?;
            let mut methods = Vec::new();
            while !matches!(self.peek().kind, RightBrace | End) {
                methods.push(self.function("method")?);
            }
            self.need(RightBrace, "Expect '}' after class body.")?;
            Ok(Stmt::Class(name, parent, methods))
        } else if self.take(Fun) {
            Ok(Stmt::Function(self.function("function")?))
        } else if self.take(Var) {
            self.variable()
        } else {
            self.statement()
        }
    }
    fn function(&mut self, kind: &str) -> P<Rc<Function>> {
        let name = self.need_name(&format!("Expect {kind} name."))?;
        self.need(LeftParen, &format!("Expect '(' after {kind} name."))?;
        let mut params = Vec::new();
        if self.peek().kind != RightParen {
            loop {
                if params.len() >= 255 {
                    self.report_here("Can't have more than 255 parameters.");
                }
                params.push(self.need_name("Expect parameter name.")?);
                if !self.take(Comma) {
                    break;
                }
            }
        }
        self.need(RightParen, "Expect ')' after parameters.")?;
        self.need(LeftBrace, &format!("Expect '{{' before {kind} body."))?;
        Ok(Rc::new(Function {
            name,
            params,
            body: self.block()?,
        }))
    }
    fn block(&mut self) -> P<Vec<Stmt>> {
        let mut body = Vec::new();
        while !matches!(self.peek().kind, RightBrace | End) {
            if let Some(stmt) = self.recover_declaration() {
                body.push(stmt);
            }
        }
        self.need(RightBrace, "Expect '}' after block.")?;
        Ok(body)
    }
    fn variable(&mut self) -> P<Stmt> {
        let name = self.need_name("Expect variable name.")?;
        let init = if self.take(Equal) {
            Some(self.expression()?)
        } else {
            None
        };
        self.need(Semicolon, "Expect ';' after variable declaration.")?;
        Ok(Stmt::Var(name, init))
    }
    fn statement(&mut self) -> P<Stmt> {
        Ok(match self.peek().kind {
            For => {
                self.advance();
                return self.for_loop();
            }
            If => {
                self.advance();
                self.need(LeftParen, "Expect '(' after 'if'.")?;
                let cond = self.expression()?;
                self.need(RightParen, "Expect ')' after if condition.")?;
                let then = self.statement()?;
                let other = if self.take(Else) {
                    Some(Box::new(self.statement()?))
                } else {
                    None
                };
                Stmt::If(cond, Box::new(then), other)
            }
            While => {
                self.advance();
                self.need(LeftParen, "Expect '(' after 'while'.")?;
                let cond = self.expression()?;
                self.need(RightParen, "Expect ')' after condition.")?;
                Stmt::While(Some(cond), Box::new(self.statement()?))
            }
            Print => {
                self.advance();
                let e = self.expression()?;
                self.need(Semicolon, "Expect ';' after value.")?;
                Stmt::Print(e)
            }
            Return => {
                let ret = self.advance();
                let e = self.optional_expr(Semicolon)?;
                self.need(Semicolon, "Expect ';' after return value.")?;
                Stmt::Return(ret, e)
            }
            LeftBrace => {
                self.advance();
                Stmt::Block(self.block()?)
            }
            _ => return self.expr_stmt(),
        })
    }
    fn expr_stmt(&mut self) -> P<Stmt> {
        let expr = self.expression()?;
        self.need(Semicolon, "Expect ';' after expression.")?;
        Ok(Stmt::Expr(expr))
    }
    fn optional_expr(&mut self, stop: Kind) -> P<Option<Expr>> {
        if self.peek().kind == stop {
            Ok(None)
        } else {
            self.expression().map(Some)
        }
    }
    fn for_loop(&mut self) -> P<Stmt> {
        self.need(LeftParen, "Expect '(' after 'for'.")?;
        let init = if self.take(Semicolon) {
            None
        } else if self.take(Var) {
            Some(self.variable()?)
        } else {
            Some(self.expr_stmt()?)
        };
        let cond = self.optional_expr(Semicolon)?;
        self.need(Semicolon, "Expect ';' after loop condition.")?;
        let step = self.optional_expr(RightParen)?;
        self.need(RightParen, "Expect ')' after for clauses.")?;
        let mut body = self.statement()?;
        if let Some(step) = step {
            body = Stmt::Block(vec![body, Stmt::Expr(step)]);
        }
        let body = Stmt::While(cond, Box::new(body));
        Ok(if let Some(init) = init {
            Stmt::Block(vec![init, body])
        } else {
            body
        })
    }
    fn expression(&mut self) -> P<Expr> {
        let left = self.binary(1)?;
        if !self.take(Equal) {
            return Ok(left);
        }
        let equals = self.previous().clone();
        let rhs = Box::new(self.expression()?);
        Ok(match left {
            Expr::Variable(var) => Expr::Assign(var, rhs),
            Expr::Get(recv, prop) => Expr::Set(recv, prop, rhs),
            _ => {
                self.errors
                    .push(equals.diagnostic("Invalid assignment target."));
                left
            }
        })
    }
    fn binary(&mut self, min: u8) -> P<Expr> {
        let mut left = self.unary()?;
        while precedence(self.peek().kind) >= min {
            let op = self.advance();
            let right = Box::new(self.binary(precedence(op.kind) + 1)?);
            left = if matches!(op.kind, Or | And) {
                Expr::Logical(Box::new(left), op, right)
            } else {
                Expr::Binary(Box::new(left), op, right)
            };
        }
        Ok(left)
    }
    fn unary(&mut self) -> P<Expr> {
        if matches!(self.peek().kind, Bang | Minus) {
            let op = self.advance();
            return Ok(Expr::Unary(op, Box::new(self.unary()?)));
        }
        let mut expr = self.primary()?;
        loop {
            if self.take(LeftParen) {
                let mut args = Vec::new();
                if self.peek().kind != RightParen {
                    loop {
                        if args.len() >= 255 {
                            self.report_here("Can't have more than 255 arguments.");
                        }
                        args.push(self.expression()?);
                        if !self.take(Comma) {
                            break;
                        }
                    }
                }
                let call = self.need(RightParen, "Expect ')' after arguments.")?;
                expr = Expr::Call(Box::new(expr), call, args);
            } else if self.take(Dot) {
                let prop = self.need_name("Expect property name after '.'.")?;
                expr = Expr::Get(Box::new(expr), prop);
            } else {
                return Ok(expr);
            }
        }
    }
    fn primary(&mut self) -> P<Expr> {
        if !matches!(
            self.peek().kind,
            False | True | Nil | StringToken | Number | Identifier | This | Super | LeftParen
        ) {
            self.report_here("Expect expression.");
            return Err(());
        }
        let mut tok = self.advance();
        Ok(match tok.kind {
            False => Expr::Literal(Literal::Bool(false)),
            True => Expr::Literal(Literal::Bool(true)),
            Nil => Expr::Literal(Literal::Nil),
            StringToken => Expr::Literal(Literal::Text(
                self.symbols.intern(&tok.text[1..tok.text.len() - 1]),
            )),
            Number => Expr::Literal(Literal::Number(
                tok.text.parse().expect("scanner emits decimal numbers"),
            )),
            Identifier => Expr::Variable(Local::new(self.intern_name(tok))),
            This => {
                tok.symbol = Symbol::THIS;
                Expr::This(Local::new(tok))
            }
            Super => {
                tok.symbol = Symbol::SUPER;
                self.need(Dot, "Expect '.' after 'super'.")?;
                Expr::Super(
                    Local::new(tok),
                    self.need_name("Expect superclass method name.")?,
                )
            }
            LeftParen => {
                let expr = self.expression()?;
                self.need(RightParen, "Expect ')' after expression.")?;
                Expr::Group(Box::new(expr))
            }
            _ => unreachable!(),
        })
    }
}

fn precedence(k: Kind) -> u8 {
    match k {
        Or => 1,
        And => 2,
        BangEqual | EqualEqual => 3,
        Less | LessEqual | Greater | GreaterEqual => 4,
        Plus | Minus => 5,
        Star | Slash => 6,
        _ => 0,
    }
}
