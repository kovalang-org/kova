use std::{collections::HashMap, rc::Rc};

#[derive(Clone, Copy, Default, PartialEq, Eq, Hash)]
pub struct Symbol(usize);

impl Symbol {
    pub const CLOCK: Self = Self(1);
    pub const THIS: Self = Self(2);
    pub const SUPER: Self = Self(3);
    pub const INIT: Self = Self(4);
}

#[derive(Default)]
pub struct Symbols {
    ids: HashMap<Rc<str>, Symbol>,
    texts: Vec<Rc<str>>,
}

impl Symbols {
    pub fn new() -> Self {
        // The empty string is ID zero, also the default for tokens without a name.
        let mut symbols = Self::default();
        for text in ["", "clock", "this", "super", "init"] {
            symbols.intern(text);
        }
        symbols
    }

    pub fn intern(&mut self, text: &str) -> Symbol {
        if let Some(&id) = self.ids.get(text) {
            return id;
        }
        let id = Symbol(self.texts.len());
        let text: Rc<str> = Rc::from(text);
        self.ids.insert(Rc::clone(&text), id);
        self.texts.push(text);
        id
    }

    pub fn text(&self, id: Symbol) -> &str {
        &self.texts[id.0]
    }
}
