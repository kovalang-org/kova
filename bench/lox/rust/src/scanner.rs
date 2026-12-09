use crate::symbols::Symbol;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    LeftParen,
    RightParen,
    LeftBrace,
    RightBrace,
    Comma,
    Dot,
    Minus,
    Plus,
    Semicolon,
    Slash,
    Star,
    Bang,
    BangEqual,
    Equal,
    EqualEqual,
    Greater,
    GreaterEqual,
    Less,
    LessEqual,
    Identifier,
    StringToken,
    Number,
    And,
    Class,
    Else,
    False,
    For,
    Fun,
    If,
    Nil,
    Or,
    Print,
    Return,
    Super,
    This,
    True,
    Var,
    While,
    End,
}

#[derive(Clone)]
pub struct Token {
    pub kind: Kind,
    pub text: String,
    pub line: usize,
    pub symbol: Symbol,
}

impl Token {
    pub fn diagnostic(&self, message: &str) -> String {
        if self.kind == Kind::End {
            format!("[line {}] Error at end: {message}", self.line)
        } else {
            format!("[line {}] Error at '{}': {message}", self.line, self.text)
        }
    }
}

struct Scanner<'a> {
    source: &'a str,
    at: usize,
    line: usize,
    errors: Vec<String>,
}

impl Scanner<'_> {
    fn peek(&self, offset: usize) -> Option<u8> {
        self.source.as_bytes().get(self.at + offset).copied()
    }
    fn take(&mut self, byte: u8) -> bool {
        if self.peek(0) != Some(byte) {
            return false;
        }
        self.at += 1;
        true
    }
    fn error(&mut self, message: &str) {
        self.errors
            .push(format!("[line {}] Error: {message}", self.line));
    }
    fn digits(&mut self) {
        while self.peek(0).is_some_and(|c| c.is_ascii_digit()) {
            self.at += 1;
        }
    }
    fn next(&mut self, start: usize) -> Option<Kind> {
        use Kind::*;
        let c = self.source.as_bytes()[start];
        Some(match c {
            b'(' => LeftParen,
            b')' => RightParen,
            b'{' => LeftBrace,
            b'}' => RightBrace,
            b',' => Comma,
            b'.' => Dot,
            b'-' => Minus,
            b'+' => Plus,
            b';' => Semicolon,
            b'*' => Star,
            b'!' => {
                if self.take(b'=') {
                    BangEqual
                } else {
                    Bang
                }
            }
            b'=' => {
                if self.take(b'=') {
                    EqualEqual
                } else {
                    Equal
                }
            }
            b'<' => {
                if self.take(b'=') {
                    LessEqual
                } else {
                    Less
                }
            }
            b'>' => {
                if self.take(b'=') {
                    GreaterEqual
                } else {
                    Greater
                }
            }
            b'/' => {
                if !self.take(b'/') {
                    return Some(Slash);
                }
                while self.peek(0).is_some_and(|c| c != b'\n') {
                    self.at += 1;
                }
                return None;
            }
            b' ' | b'\r' | b'\t' => return None,
            b'\n' => {
                self.line += 1;
                return None;
            }
            b'"' => {
                while let Some(c) = self.peek(0) {
                    self.at += 1;
                    if c == b'"' {
                        return Some(StringToken);
                    }
                    if c == b'\n' {
                        self.line += 1;
                    }
                }
                self.error("Unterminated string.");
                return None;
            }
            b'0'..=b'9' => {
                self.digits();
                if self.peek(0) == Some(b'.') && self.peek(1).is_some_and(|c| c.is_ascii_digit()) {
                    self.at += 1;
                    self.digits();
                }
                Number
            }
            b'a'..=b'z' | b'A'..=b'Z' | b'_' => {
                while self
                    .peek(0)
                    .is_some_and(|c| c.is_ascii_alphanumeric() || c == b'_')
                {
                    self.at += 1;
                }
                match &self.source[start..self.at] {
                    "and" => And,
                    "class" => Class,
                    "else" => Else,
                    "false" => False,
                    "for" => For,
                    "fun" => Fun,
                    "if" => If,
                    "nil" => Nil,
                    "or" => Or,
                    "print" => Print,
                    "return" => Return,
                    "super" => Super,
                    "this" => This,
                    "true" => True,
                    "var" => Var,
                    "while" => While,
                    _ => Identifier,
                }
            }
            _ => {
                let ch = self.source[start..].chars().next().unwrap();
                self.at = start + ch.len_utf8();
                for _ in 0..ch.len_utf16() {
                    self.error("Unexpected character.");
                }
                return None;
            }
        })
    }
}

pub fn scan(source: &str) -> (Vec<Token>, Vec<String>) {
    let mut s = Scanner {
        source,
        at: 0,
        line: 1,
        errors: Vec::new(),
    };
    let mut tokens = Vec::new();
    while s.at < source.len() {
        let start = s.at;
        s.at += 1;
        if let Some(kind) = s.next(start) {
            tokens.push(Token {
                kind,
                text: source[start..s.at].to_owned(),
                line: s.line,
                symbol: Symbol::default(),
            });
        }
    }
    tokens.push(Token {
        kind: Kind::End,
        text: String::new(),
        line: s.line,
        symbol: Symbol::default(),
    });
    (tokens, s.errors)
}
