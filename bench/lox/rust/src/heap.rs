use crate::{parser::Function, symbols::Symbol};
use std::{collections::HashMap, rc::Rc};

pub type Id = usize;

#[derive(Clone, Copy)]
pub enum Value {
    Nil,
    Bool(bool),
    Number(f64),
    Text(Symbol),
    Object(Id),
    Clock,
}

impl Value {
    pub fn object(&self) -> Option<Id> {
        if let Self::Object(id) = *self {
            Some(id)
        } else {
            None
        }
    }
    pub fn truth(&self) -> bool {
        !matches!(self, Self::Nil | Self::Bool(false))
    }
    pub fn equal(&self, other: &Self) -> bool {
        use Value::*;
        match (self, other) {
            (Nil, Nil) | (Clock, Clock) => true,
            (Bool(x), Bool(y)) => x == y,
            (Text(x), Text(y)) => x == y,
            (Number(x), Number(y)) => x.to_bits() == y.to_bits() || x.is_nan() && y.is_nan(),
            (Object(x), Object(y)) => x == y,
            _ => false,
        }
    }
}

pub enum Object {
    Env {
        parent: Option<Id>,
        names: HashMap<Symbol, Value>,
    },
    Closure {
        decl: Rc<Function>,
        env: Id,
        receiver: Option<Id>,
    },
    Class {
        name: Symbol,
        parent: Option<Id>,
        methods: HashMap<Symbol, Id>,
    },
    Instance {
        class: Id,
        fields: HashMap<Symbol, Value>,
    },
}

struct Slot {
    object: Option<Object>,
    marked: bool,
}

// Trace cycles in the guest heap rather than using Rc for closure environments.
// Allocation never collects: statements are safe points and eval's Rust stack
// registers values that might remain live across those points.
pub struct Heap {
    slots: Vec<Slot>,
    free: Vec<Id>,
    pub roots: Vec<Id>,
    budget: usize,
}

impl Heap {
    pub fn new() -> Self {
        Self {
            slots: Vec::new(),
            free: Vec::new(),
            roots: Vec::new(),
            budget: 1024,
        }
    }
    pub fn add(&mut self, object: Object) -> Id {
        self.budget = self.budget.saturating_sub(1);
        if let Some(id) = self.free.pop() {
            self.slots[id].object = Some(object);
            id
        } else {
            let id = self.slots.len();
            self.slots.push(Slot {
                object: Some(object),
                marked: false,
            });
            id
        }
    }
    pub fn env(&mut self, parent: Option<Id>) -> Id {
        self.add(Object::Env {
            parent,
            names: HashMap::new(),
        })
    }
    pub fn get(&self, id: Id) -> &Object {
        self.slots[id].object.as_ref().expect("live object")
    }
    pub fn get_mut(&mut self, id: Id) -> &mut Object {
        self.slots[id].object.as_mut().expect("live object")
    }
    pub fn names(&self, id: Id) -> &HashMap<Symbol, Value> {
        if let Object::Env { names, .. } = self.get(id) {
            names
        } else {
            unreachable!()
        }
    }
    pub fn put(&mut self, id: Id, name: Symbol, value: Value) {
        if let Object::Env { names, .. } = self.get_mut(id) {
            names.insert(name, value);
        } else {
            unreachable!()
        }
    }
    pub fn ancestor(&self, mut id: Id, depth: usize) -> Id {
        for _ in 0..depth {
            if let Object::Env {
                parent: Some(parent),
                ..
            } = self.get(id)
            {
                id = *parent;
            } else {
                unreachable!()
            }
        }
        id
    }
    pub fn collect(&mut self, globals: Id, env: Id) {
        if self.budget != 0 {
            return;
        }
        let mut work = vec![globals, env];
        work.extend_from_slice(&self.roots);
        while let Some(id) = work.pop() {
            let slot = &mut self.slots[id];
            if slot.marked {
                continue;
            }
            slot.marked = true;
            match slot.object.as_ref().expect("marked object is live") {
                Object::Env { parent, names } => {
                    work.extend(parent);
                    work.extend(names.values().filter_map(Value::object));
                }
                Object::Closure { env, receiver, .. } => {
                    work.push(*env);
                    work.extend(receiver);
                }
                Object::Class {
                    parent, methods, ..
                } => {
                    work.extend(parent);
                    work.extend(methods.values());
                }
                Object::Instance { class, fields } => {
                    work.push(*class);
                    work.extend(fields.values().filter_map(Value::object));
                }
            }
        }
        let mut live = 0;
        for (id, slot) in self.slots.iter_mut().enumerate() {
            if slot.marked {
                slot.marked = false;
                live += 1;
            } else if slot.object.take().is_some() {
                self.free.push(id);
            }
        }
        self.budget = live + 1024;
    }
}
