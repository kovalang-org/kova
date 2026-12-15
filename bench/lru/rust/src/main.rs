//! LRU cache benchmark: a HashMap from key to a node index, the nodes a doubly-linked list
//! in a Vec, most recently used at the head.

use std::collections::HashMap;

struct Node {
    key: u64,
    value: u64,
    prev: Option<usize>,
    next: Option<usize>,
}

/// A cache of at most `cap` entries that evicts the least recently used.
struct Lru {
    nodes: Vec<Node>,
    index: HashMap<u64, usize>,
    head: Option<usize>, // most recently used
    tail: Option<usize>, // least recently used
    cap: usize,
}

impl Lru {
    fn new(cap: usize) -> Self {
        Lru {
            nodes: Vec::with_capacity(cap),
            index: HashMap::with_capacity(cap),
            head: None,
            tail: None,
            cap,
        }
    }

    fn len(&self) -> usize {
        self.nodes.len()
    }

    /// The value of `key`, which becomes the most recently used.
    fn get(&mut self, key: u64) -> Option<u64> {
        let i = *self.index.get(&key)?;
        self.move_to_front(i);
        Some(self.nodes[i].value)
    }

    /// Sets the value of `key`; when the cache is full, a new key takes the slot of the
    /// least recently used.
    fn put(&mut self, key: u64, value: u64) {
        if let Some(&i) = self.index.get(&key) {
            self.nodes[i].value = value;
            self.move_to_front(i);
            return;
        }
        let i = if self.nodes.len() < self.cap {
            self.nodes.push(Node {
                key,
                value,
                prev: None,
                next: None,
            });
            self.nodes.len() - 1
        } else {
            let i = self.tail.expect("a full cache has a tail");
            self.unlink(i);
            self.index.remove(&self.nodes[i].key);
            self.nodes[i].key = key;
            self.nodes[i].value = value;
            i
        };
        self.index.insert(key, i);
        self.push_front(i);
    }

    fn move_to_front(&mut self, i: usize) {
        if self.head != Some(i) {
            self.unlink(i);
            self.push_front(i);
        }
    }

    fn unlink(&mut self, i: usize) {
        let Node { prev, next, .. } = self.nodes[i];
        match prev {
            Some(p) => self.nodes[p].next = next,
            None => self.head = next,
        }
        match next {
            Some(n) => self.nodes[n].prev = prev,
            None => self.tail = prev,
        }
    }

    fn push_front(&mut self, i: usize) {
        self.nodes[i].prev = None;
        self.nodes[i].next = self.head;
        match self.head {
            Some(h) => self.nodes[h].prev = Some(i),
            None => self.tail = Some(i),
        }
        self.head = Some(i);
    }
}

/// The suite's generator.
struct Xorshift32(u32);

impl Xorshift32 {
    fn next(&mut self) -> u32 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        self.0 = x;
        x
    }
}

/// 10 million operations on a cache of 100,000: 70% gets, 30% puts, keys uniform below
/// 200,000. Each operation draws its key, then its kind; a put stores the operation's
/// number. Checksum: hits + sum of the values found + entries left.
fn main() {
    const CAPACITY: usize = 100_000;
    const KEYS: u32 = 200_000;
    const OPS: u64 = 10_000_000;
    let mut prng = Xorshift32(2463534242);
    let mut cache = Lru::new(CAPACITY);
    let (mut hits, mut found) = (0u64, 0u64);
    for i in 0..OPS {
        let key = u64::from(prng.next() % KEYS);
        if prng.next() % 10 < 7 {
            if let Some(v) = cache.get(key) {
                hits += 1;
                found += v;
            }
        } else {
            cache.put(key, i);
        }
    }
    println!("{}", hits + found + cache.len() as u64);
}
