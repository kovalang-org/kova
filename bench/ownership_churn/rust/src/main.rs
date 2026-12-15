use std::collections::HashMap;
use std::time::{Duration, Instant};

const SEED: u32 = 2463534242;
const OFFSET: u64 = 14695981039346656037;
const KEYS: usize = 50_000;
const BATCHES: usize = 12;
const ITEMS: usize = 4;
const WORD_LEN: usize = 12;
const ROWS: usize = 32_768;
const PASSES: usize = 100;
const REJECTED: u64 = 11400714819323198485;

fn next(state: &mut u32) -> u32 {
    *state ^= *state << 13;
    *state ^= *state >> 17;
    *state ^= *state << 5;
    *state
}

fn mix(hash: u64, value: u64) -> u64 {
    (hash ^ value).wrapping_mul(1099511628211)
}

fn hash_word(hash: u64, word: &str) -> u64 {
    word.bytes().fold(hash, |h, b| mix(h, u64::from(b)))
}

fn nested() {
    let (mut state, mut digest) = (SEED, OFFSET);
    let mut pool = Vec::with_capacity(KEYS);
    for i in 0..KEYS {
        let mut word = String::with_capacity(WORD_LEN);
        let mut code = i;
        for _ in 0..4 {
            word.push((b'a' + (code % 26) as u8) as char);
            code /= 26;
        }
        for _ in 4..WORD_LEN {
            word.push((b'a' + (next(&mut state) % 26) as u8) as char);
        }
        digest = hash_word(digest, &word);
        pool.push(word);
    }
    let picks: Vec<[usize; ITEMS]> = (0..BATCHES * KEYS)
        .map(|_| {
            std::array::from_fn(|_| {
                let k = next(&mut state) as usize % KEYS;
                digest = mix(digest, k as u64);
                k
            })
        })
        .collect();
    let (mut build, mut read, mut dropping) = (Duration::ZERO, Duration::ZERO, Duration::ZERO);
    let mut result = 0u64;
    let start = Instant::now();
    for batch in picks.chunks_exact(KEYS) {
        let before = Instant::now();
        let mut map = HashMap::with_capacity(KEYS);
        for (key, row) in pool.iter().zip(batch) {
            let list: Vec<String> = row.iter().map(|&k| pool[k].clone()).collect();
            map.insert(key.clone(), list);
        }
        let built = Instant::now();
        for (key, list) in &map {
            let h = list
                .iter()
                .fold(hash_word(OFFSET, key), |h, word| hash_word(h, word));
            result = result.wrapping_add(h);
        }
        let before_drop = Instant::now();
        drop(map);
        dropping += before_drop.elapsed();
        build += built - before;
        read += before_drop - built;
    }
    let elapsed = start.elapsed();
    println!(
        "{digest} {result} {} {} {} {}",
        elapsed.as_nanos(),
        build.as_nanos(),
        read.as_nanos(),
        dropping.as_nanos(),
    );
}

#[derive(Clone, Copy)]
struct Record<const N: usize> {
    code: u32,
    index: u32,
    payload: [u64; N],
}

enum ParseError {
    MissingCode,
}

fn decode<const N: usize>(r: &Record<N>) -> Option<Record<N>> {
    if r.code & 31 == 0 {
        return None;
    }
    Some(Record {
        code: r.code >> 5,
        ..*r
    })
}

fn parse<const N: usize>(r: &Record<N>) -> Result<Record<N>, ParseError> {
    decode(r).ok_or(ParseError::MissingCode)
}

fn normalize<const N: usize>(r: &Record<N>) -> Result<Record<N>, ParseError> {
    let mut row = parse(r)?;
    row.code ^= row.code >> 11;
    Ok(row)
}

fn translate<const N: usize>(r: &Record<N>) -> Result<Record<N>, ParseError> {
    let mut row = normalize(r)?;
    row.code ^= row.code << 7;
    Ok(row)
}

fn prepare<const N: usize>(r: &Record<N>) -> Result<Record<N>, ParseError> {
    let mut row = translate(r)?;
    row.code ^= row.code >> 3;
    Ok(row)
}

fn record_input<const N: usize>(state: &mut u32, digest: &mut u64) -> Vec<Record<N>> {
    (0..ROWS)
        .map(|_| {
            let code = next(state);
            let index = code % N as u32;
            *digest = mix(mix(*digest, u64::from(code)), u64::from(index));
            let payload = std::array::from_fn(|_| {
                let word = u64::from(next(state));
                *digest = mix(*digest, word);
                word
            });
            Record {
                code,
                index,
                payload,
            }
        })
        .collect()
}

fn fold_records<const N: usize>(input: &[Record<N>]) -> u64 {
    let mut sum = 0u64;
    for _ in 0..PASSES {
        for r in input {
            let value = match prepare(r) {
                Ok(row) => u64::from(row.code) ^ row.payload[row.index as usize],
                Err(_) => REJECTED,
            };
            sum = sum.wrapping_add(value);
        }
    }
    sum
}

fn records() {
    let (mut state, mut digest) = (SEED, OFFSET);
    let small = record_input::<7>(&mut state, &mut digest);
    let medium = record_input::<15>(&mut state, &mut digest);
    let large = record_input::<31>(&mut state, &mut digest);
    let start = Instant::now();
    let result = fold_records(&small)
        .wrapping_add(fold_records(&medium))
        .wrapping_add(fold_records(&large));
    let elapsed = start.elapsed();
    println!("{digest} {result} {}", elapsed.as_nanos());
}

fn main() {
    let args: Vec<_> = std::env::args().collect();
    match args.as_slice() {
        [_, mode] if mode == "nested" => nested(),
        [_, mode] if mode == "records" => records(),
        _ => {
            eprintln!("usage: ownership_churn nested|records");
            std::process::exit(2);
        }
    }
}
