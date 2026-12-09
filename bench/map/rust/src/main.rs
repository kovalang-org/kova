//! The map benchmark in Rust: N random u64 keys put into a `HashMap` (std's default
//! hasher, SipHash-1-3), 2N lookups of which half miss, half of the keys removed, then every
//! key looked up again.
use std::collections::HashMap;

const KEY_COUNT: usize = 2_000_000;

/// xorshift32, the generator every program of the benchmark shares.
struct Xorshift {
    state: u32,
}

impl Xorshift {
    fn new() -> Self {
        Xorshift { state: 2463534242 }
    }

    fn next(&mut self) -> u32 {
        self.state ^= self.state << 13;
        self.state ^= self.state >> 17;
        self.state ^= self.state << 5;
        self.state
    }

    /// A u64 from two draws, the high half first.
    fn next_u64(&mut self) -> u64 {
        let high = u64::from(self.next());
        high << 32 | u64::from(self.next())
    }
}

/// What the lookups found: how many hit, and the sum of their values.
#[derive(Default)]
struct Tally {
    hits: u64,
    found: u64,
}

impl Tally {
    fn add(&mut self, value: Option<&u64>) {
        if let Some(v) = value {
            self.hits += 1;
            self.found += v;
        }
    }
}

fn main() {
    let mut random = Xorshift::new();
    let mut keys = Vec::with_capacity(KEY_COUNT);
    // Each key's value is its top 24 bits, so the sum of the values found stays exact in JS.
    // The map starts empty and grows, as in the other languages.
    let mut map = HashMap::new();
    for _ in 0..KEY_COUNT {
        let key = random.next_u64();
        keys.push(key);
        map.insert(key, key >> 40);
    }

    // Every key, each followed by a fresh random one, which is almost surely not in the map.
    let mut tally = Tally::default();
    for key in &keys {
        tally.add(map.get(key));
        tally.add(map.get(&random.next_u64()));
    }

    // The keys at even positions go, and every key is looked for again.
    for key in keys.iter().step_by(2) {
        map.remove(key);
    }
    for key in &keys {
        tally.add(map.get(key));
    }

    println!("{}", tally.hits + tally.found + map.len() as u64);
}
