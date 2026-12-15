use std::{env, process::ExitCode, time::Instant};
use unicode_segmentation::UnicodeSegmentation;
use unicode_width::UnicodeWidthStr;

const LINES: usize = 200_000;
const WORDS: usize = 32;
const COLUMNS: usize = 40;
const ASCII: [&str; 8] = [
    "ALPHA", "Harbor", "NORTH", "Garden", "DELTA", "River", "SIGNAL", "Forest",
];
const MIXED: [&str; 8] = ["Straße", "ÉTÉ", "ΟΔΟΣ", "МИР", "東京", "中文", "👩‍💻", "🇯🇵"];
const SUBSTITUTE: [&str; 8] = [
    "CAPITAL",
    "Morning",
    "BOUNDARY",
    "Winter",
    "MARKET",
    "Island",
    "DEVELOPMENT",
    "Mountain",
];
const OFFSET: u64 = 14695981039346656037;
const PRIME: u64 = 1099511628211;

fn input(extra: [&str; 8]) -> String {
    let mut text = String::with_capacity(LINES * WORDS * 8);
    let mut x = 0x12345678u32;
    for _ in 0..LINES {
        for j in 0..WORDS {
            if j != 0 {
                text.push(' ');
            }
            x ^= x << 13;
            x ^= x >> 17;
            x ^= x << 5;
            let i = (x & 7) as usize;
            text.push_str(if x & 8 == 0 { ASCII[i] } else { extra[i] });
        }
        text.push('\n');
    }
    text
}

fn mix(hash: u64, item: u64) -> u64 {
    (hash ^ item).wrapping_mul(PRIME)
}

fn hash_bytes(hash: u64, text: &str) -> u64 {
    text.bytes().fold(hash, |h, b| mix(h, u64::from(b)))
}

fn fold(text: &str) -> u64 {
    text.lines().fold(OFFSET, |hash, line| {
        mix(hash_bytes(hash, &line.to_lowercase()), u64::from(b'\n'))
    })
}

fn graphemes(text: &str) -> u64 {
    text.lines().fold(OFFSET, |hash, line| {
        mix(hash, line.graphemes(true).count() as u64)
    })
}

fn width(text: &str) -> u64 {
    text.lines().fold(OFFSET, |hash, line| {
        let total = line.width();
        let mut used = 0;
        let mut prefix = 0;
        for cluster in line.graphemes(true) {
            used += cluster.width();
            if used > COLUMNS {
                break;
            }
            prefix += cluster.len();
        }
        mix(mix(hash, total as u64), prefix as u64)
    })
}

fn main() -> ExitCode {
    let mut args = env::args().skip(1);
    let kernel: Option<fn(&str) -> u64> = match args.next().as_deref() {
        Some("fold") => Some(fold),
        Some("graphemes") => Some(graphemes),
        Some("width") => Some(width),
        _ => None,
    };
    let extra = match args.next().as_deref() {
        None => Some(MIXED),
        Some("ascii") => Some(SUBSTITUTE),
        _ => None,
    };
    let (Some(kernel), Some(extra), None) = (kernel, extra, args.next()) else {
        eprintln!("usage: unicode_text fold|graphemes|width [ascii]");
        return ExitCode::from(2);
    };
    let text = input(extra);
    let input_hash = hash_bytes(OFFSET, &text);
    let start = Instant::now();
    let result = kernel(&text);
    let elapsed = start.elapsed().as_nanos();
    println!("{input_hash} {result} {elapsed}");
    ExitCode::SUCCESS
}
