//! Sort records by score, then id, with `sort_unstable_by_key`: ids are unique, so no two
//! keys tie and an unstable sort gives the same order.

const COUNT: u32 = 10_000_000;
const SCORES: u32 = 1_000_000;

/// A record to sort: its place in the input, and a score with many ties.
struct Record {
    id: u32,
    score: u32,
}

/// Marsaglia's xorshift32: the same numbers, from the same seed, in every language.
struct Xorshift32(u32);

impl Xorshift32 {
    fn next_u32(&mut self) -> u32 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 17;
        self.0 ^= self.0 << 5;
        self.0
    }
}

/// A polynomial hash of the ids in slice order, modulo a prime: below 2^53.
fn checksum(records: &[Record]) -> u64 {
    records
        .iter()
        .fold(0, |hash, r| (hash * 31 + u64::from(r.id)) % 1_000_000_007)
}

fn main() {
    let mut random = Xorshift32(2463534242);
    let mut records = Vec::new();
    for id in 0..COUNT {
        let score = random.next_u32() % SCORES;
        records.push(Record { id, score });
    }
    records.sort_unstable_by_key(|r| (r.score, r.id));
    println!("{}", checksum(&records));
}
