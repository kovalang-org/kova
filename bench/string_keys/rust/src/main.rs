use std::collections::HashMap;
use std::process::exit;
use std::time::Instant;

const VOCABULARY: usize = 100_000;
const TOKENS: usize = 20_000_000;
const SORT_PASSES: usize = 8;
const OFFSET: u64 = 14695981039346656037;

type Entry = (String, u32);

struct Xorshift(u32);

impl Xorshift {
    fn next(&mut self) -> u32 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 17;
        self.0 ^= self.0 << 5;
        self.0
    }

    fn rank(&mut self) -> usize {
        let band = 1 << (self.next() % 17);
        let width = band.min(VOCABULARY + 1 - band);
        band - 1 + self.next() as usize % width
    }
}

fn vocabulary(gen: &mut Xorshift) -> Vec<String> {
    (0..VOCABULARY)
        .map(|rank| {
            let min_len = if rank < 676 {
                2
            } else if rank < 17_576 {
                3
            } else {
                4
            };
            let len = min_len.max(2 + gen.next() % 13);
            let mut word = String::with_capacity(len as usize);
            let mut code = rank;
            for i in 0..len {
                let digit = if i < 4 {
                    let digit = (code % 26) as u8;
                    code /= 26;
                    digit
                } else {
                    (gen.next() % 26) as u8
                };
                word.push(char::from(b'a' + digit));
            }
            word
        })
        .collect()
}

fn corpus(words: &[String], gen: &mut Xorshift) -> String {
    let mut text = String::with_capacity(TOKENS * 15);
    for i in 0..TOKENS {
        text.push_str(&words[gen.rank()]);
        text.push(if i % 16 == 15 { '\n' } else { ' ' });
    }
    text
}

fn count_words(text: &str) -> HashMap<String, u32> {
    let mut counts = HashMap::with_capacity(VOCABULARY);
    for word in text.split_ascii_whitespace() {
        match counts.get_mut(word) {
            Some(n) => *n += 1,
            None => {
                counts.insert(word.to_owned(), 1);
            }
        }
    }
    counts
}

fn sort_input(words: &[String], gen: &mut Xorshift) -> Vec<Entry> {
    let mut counts = vec![0; words.len()];
    let mut order = Vec::with_capacity(words.len());
    for _ in 0..TOKENS / SORT_PASSES {
        let rank = gen.rank();
        if counts[rank] == 0 {
            order.push(rank);
        }
        counts[rank] += 1;
    }
    order
        .into_iter()
        .map(|rank| (words[rank].clone(), counts[rank]))
        .collect()
}

fn rank_words(entries: &mut [Entry]) {
    entries.sort_unstable_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
}

fn mix(hash: u64, value: u64) -> u64 {
    (hash ^ value).wrapping_mul(1099511628211)
}

fn hash_bytes(hash: u64, text: &str) -> u64 {
    text.bytes().fold(hash, |h, b| mix(h, u64::from(b)))
}

fn hash_entries(initial: u64, entries: &[Entry]) -> u64 {
    let mut hash = mix(initial, entries.len() as u64);
    for (word, count) in entries {
        hash = mix(hash, word.len() as u64);
        hash = hash_bytes(hash, word);
        hash = mix(hash, u64::from(*count));
    }
    hash
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() != 2 || !matches!(args[1].as_str(), "count" | "sort") {
        eprintln!("usage: string_keys count|sort");
        exit(2);
    }
    let mut gen = Xorshift(2463534242);
    let words = vocabulary(&mut gen);
    let (mut input, mut output) = (OFFSET, OFFSET);
    let nanos;
    if args[1] == "count" {
        let text = corpus(&words, &mut gen);
        let start = Instant::now();
        let counts = count_words(&text);
        nanos = start.elapsed().as_nanos();
        input = hash_bytes(input, &text);
        let mut entries: Vec<_> = counts.into_iter().collect();
        rank_words(&mut entries);
        output = hash_entries(output, &entries);
    } else {
        let mut batches: Vec<_> = (0..SORT_PASSES)
            .map(|_| {
                let entries = sort_input(&words, &mut gen);
                input = hash_entries(input, &entries);
                entries
            })
            .collect();
        let start = Instant::now();
        for batch in &mut batches {
            rank_words(batch);
        }
        nanos = start.elapsed().as_nanos();
        for batch in &batches {
            output = hash_entries(output, batch);
        }
    }
    println!("{input} {output} {nanos}");
}
