use std::env;
use std::io::{self, BufWriter, Write};
use std::process::ExitCode;
use std::time::{Duration, Instant};

const LINES: usize = 5_000_000;
const PRINT_LINES: usize = 1_000_000;
const SEQUENCE_LINES: usize = 4_096;
const SEQUENCE_PASSES: usize = 1_024;
const SEED: u32 = 2463534242;
const OFFSET: u64 = 14695981039346656037;
const NAMES: [&str; 8] = [
    "ash", "birch", "cedar", "dogwood", "elm", "fir", "hawthorn", "juniper",
];

struct Record {
    id: u32,
    name: u32,
    cents: u32,
    count: u32,
}

fn next(state: &mut u32) -> u32 {
    *state ^= *state << 13;
    *state ^= *state >> 17;
    *state ^= *state << 5;
    *state
}

fn mix(hash: u64, value: u32) -> u64 {
    (hash ^ u64::from(value)).wrapping_mul(1099511628211)
}

fn fasta() -> io::Result<(usize, u64, Duration)> {
    let mut state = SEED;
    let mut input = vec![[b'\n'; 61]; SEQUENCE_LINES];
    for line in &mut input {
        for b in &mut line[..60] {
            *b = b"ACGT"[(next(&mut state) % 4) as usize];
        }
    }
    let start = Instant::now();
    let mut out = BufWriter::new(io::stdout().lock());
    for _ in 0..SEQUENCE_PASSES {
        for line in &input {
            out.write_all(line)?;
        }
    }
    out.flush()?;
    let elapsed = start.elapsed();
    let digest = input
        .iter()
        .flatten()
        .fold(OFFSET, |hash, &b| mix(hash, u32::from(b)));
    Ok((
        SEQUENCE_PASSES * input.len() * input[0].len(),
        digest,
        elapsed,
    ))
}

fn formatted(plain: bool) -> io::Result<(usize, u64, Duration)> {
    let mut state = SEED;
    let (n, width) = if plain {
        (PRINT_LINES, 12)
    } else {
        (LINES, 33)
    };
    let input: Vec<Record> = (0..n)
        .map(|_| Record {
            id: 1_000_000 + next(&mut state) % 9_000_000,
            name: next(&mut state) % 8,
            cents: 10_000 + next(&mut state) % 90_000,
            count: 100 + next(&mut state) % 900,
        })
        .collect();

    let start = Instant::now();
    if plain {
        for r in &input {
            println!("{} {}", r.id, r.count);
        }
    } else {
        let mut out = BufWriter::new(io::stdout().lock());
        for r in &input {
            let price = f64::from(r.cents) / 100.0;
            writeln!(
                out,
                "{:>8} {:<12} {:.2} {}",
                r.id, NAMES[r.name as usize], price, r.count
            )?;
        }
        out.flush()?;
    }
    let elapsed = start.elapsed();
    let digest = input.iter().fold(OFFSET, |hash, r| {
        mix(mix(mix(mix(hash, r.id), r.name), r.cents), r.count)
    });
    Ok((n * width, digest, elapsed))
}

fn main() -> io::Result<ExitCode> {
    let args: Vec<_> = env::args().collect();
    let (bytes, digest, elapsed) = match args.get(1).map(String::as_str).filter(|_| args.len() == 2)
    {
        Some("lines") => formatted(false)?,
        Some("fasta") => fasta()?,
        Some("print") => formatted(true)?,
        _ => {
            eprintln!("usage: output_volume lines|fasta|print");
            return Ok(ExitCode::from(2));
        }
    };
    eprintln!("{bytes} {digest} {}", elapsed.as_nanos());
    Ok(ExitCode::SUCCESS)
}
