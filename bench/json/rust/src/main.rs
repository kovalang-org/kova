//! The json benchmark: generate a document of user records (~20 MB of text), parse it, walk it
//! counting what it holds, and write it back out.

use serde_json::{Value, json};

const USERS: u32 = 45_000;
const CONSONANTS: &[u8] = b"bcdfghjklmnprstvz";
const VOWELS: &[u8] = b"aeiou";
const ACTIONS: [&str; 4] = ["login", "logout", "purchase", "refund"];

/// xorshift32, the generator every version of this benchmark shares.
struct Random {
    state: u32,
}

impl Random {
    fn next(&mut self) -> u32 {
        let mut x = self.state;
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        self.state = x;
        x
    }

    /// A draw from 0 to n - 1.
    fn below(&mut self, n: u32) -> u32 {
        self.next() % n
    }

    /// A draw from lo to hi - 1.
    fn between(&mut self, lo: i64, hi: i64) -> i64 {
        lo + i64::from(self.below((hi - lo) as u32))
    }

    /// An amount of money, a whole number of cents from lo to hi - 1.
    fn cents(&mut self, lo: i64, hi: i64) -> f64 {
        self.between(lo, hi) as f64 / 100.0
    }

    /// A lowercase word of two to four syllables.
    fn word(&mut self) -> String {
        let syllables = 2 + self.below(3);
        let mut w = String::new();
        for _ in 0..syllables {
            w.push(CONSONANTS[self.below(17) as usize] as char);
            w.push(VOWELS[self.below(5) as usize] as char);
        }
        w
    }

    /// Four to fifteen words and a full stop. A few words are quoted or follow a backslash, and
    /// a few breaks are a newline or a tab, so the writer has escapes to write.
    fn sentence(&mut self) -> String {
        let mut s = String::new();
        let words = 4 + self.below(12);
        for i in 0..words {
            if i > 0 {
                s.push(match self.below(16) {
                    0 => '\n',
                    1 => '\t',
                    _ => ' ',
                });
            }
            let w = self.word();
            match self.below(16) {
                0 => s.push_str(&format!("\"{w}\"")),
                1 => s.push_str(&format!("\\{w}")),
                _ => s.push_str(&w),
            }
        }
        s.push('.');
        s
    }

    fn address(&mut self) -> Value {
        json!({
            "street": format!("{} {} street", 1 + self.below(9999), self.word()),
            "city": self.word(),
            "zip": (10_000 + self.below(90_000)).to_string(),
            "geo": {
                "lat": self.between(-9_000_000, 9_000_000) as f64 / 100_000.0,
                "lng": self.between(-18_000_000, 18_000_000) as f64 / 100_000.0,
            },
        })
    }

    /// Something the user did: a purchase or a refund has an amount, anything else a null one.
    fn event(&mut self) -> Value {
        let at = 1_600_000_000 + self.below(100_000_000);
        let action = self.below(4);
        json!({
            "at": at,
            "action": ACTIONS[action as usize],
            "amount": if action >= 2 { Some(self.cents(1, 50_000)) } else { None },
        })
    }

    /// One record. The fields are drawn in the order they are written, as every version does.
    fn user(&mut self, id: u32) -> Value {
        let first = self.word();
        let last = self.word();
        json!({
            "id": id,
            "name": format!("{first} {last}"),
            "email": format!("{first}.{last}@example.com"),
            "age": 18 + self.below(60),
            "active": self.below(4) != 0,
            "score": self.cents(0, 10_000),
            "balance": self.cents(-1_000_000, 1_000_000),
            "manager": if self.below(4) == 0 { None } else { Some(1 + self.below(id)) },
            "tags": (0..self.below(5)).map(|_| self.word()).collect::<Vec<_>>(),
            "address": self.address(),
            "notes": self.sentence(),
            "history": (0..self.below(4)).map(|_| self.event()).collect::<Vec<_>>(),
        })
    }
}

/// What the walk counts. None of it depends on the order of an object's keys or on how a float
/// is written, which differ between JSON libraries.
#[derive(Default)]
struct Stats {
    nulls: i64,
    trues: i64,
    falses: i64,
    numbers: i64,
    strings: i64,
    arrays: i64,
    objects: i64,
    /// Of values and keys.
    string_bytes: i64,
    /// Of each number cut to an integer.
    number_sum: i64,
}

impl Stats {
    fn add(&mut self, value: &Value) {
        match value {
            Value::Null => self.nulls += 1,
            Value::Bool(true) => self.trues += 1,
            Value::Bool(false) => self.falses += 1,
            Value::Number(n) => {
                self.numbers += 1;
                self.number_sum += n.as_f64().expect("every number fits an f64") as i64;
            }
            Value::String(s) => {
                self.strings += 1;
                self.string_bytes += s.len() as i64;
            }
            Value::Array(items) => {
                self.arrays += 1;
                for item in items {
                    self.add(item);
                }
            }
            Value::Object(members) => {
                self.objects += 1;
                for (key, item) in members {
                    self.string_bytes += key.len() as i64;
                    self.add(item);
                }
            }
        }
    }

    /// Each count times its own prime, so two counts that trade places change the sum.
    fn checksum(&self) -> i64 {
        let counts = self.nulls
            + 3 * self.trues
            + 5 * self.falses
            + 7 * self.numbers
            + 11 * self.strings
            + 13 * self.arrays
            + 17 * self.objects;
        counts + self.string_bytes + self.number_sum
    }
}

fn main() {
    let mut random = Random { state: 2463534242 };
    let users: Value = (1..=USERS).map(|id| random.user(id)).collect();
    let text = serde_json::to_string(&users).expect("a Value always serializes");
    let doc: Value = serde_json::from_str(&text).expect("the generated text is JSON");
    let mut stats = Stats::default();
    stats.add(&doc);
    // Compact output is canonical, so writing what was parsed gives back the same text.
    let again = serde_json::to_string(&doc).expect("a Value always serializes");
    assert!(again == text, "the round trip changed the text");
    println!("{}", stats.checksum());
}
