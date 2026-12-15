use std::fmt::Write;
use std::process::exit;
use std::time::Instant;

// Lines per input: prices read quickly, roundtrip slowly.
const PRICE_LINES: usize = 4_000_000;
const ROUNDTRIP_LINES: usize = 300_000;

// xorshift32, the generator every program of the benchmark shares.
struct Xorshift(u32);

impl Xorshift {
    fn next(&mut self) -> u32 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 17;
        self.0 ^= self.0 << 5;
        self.0
    }

    fn next64(&mut self) -> u64 {
        let high = self.next() as u64;
        high << 32 | self.next() as u64
    }
}

struct Row {
    int: i64,
    float: f64,
}

fn rows(roundtrip: bool) -> Vec<Row> {
    let mut random = Xorshift(2463534242);
    let lines = if roundtrip { ROUNDTRIP_LINES } else { PRICE_LINES };
    (0..lines)
        .map(|_| {
            if roundtrip {
                let int = random.next64() as i64;
                let mut bits = random.next64();
                while bits >> 52 & 0x7FF == 0x7FF {
                    bits = random.next64();
                }
                Row { int, float: f64::from_bits(bits) }
            } else {
                let int = (random.next() % 1_000_000) as i64;
                Row { int, float: (random.next() % 100_000_000) as f64 / 100.0 }
            }
        })
        .collect()
}

fn fail(at: usize, line: &str) -> ! {
    eprintln!("line {} does not read back: {line}", at + 1);
    exit(1)
}

fn main() {
    let want = rows(std::env::args().nth(1).as_deref() == Some("roundtrip"));
    let start = Instant::now();
    let mut text = String::new();
    for row in &want {
        // `{:?}`: the shortest text that reads back, with an exponent below 1e-4 and from 1e16 up.
        // `{}` never writes an exponent, so a random f64 would take about 164 bytes.
        writeln!(text, "{},{:?}", row.int, row.float).unwrap();
    }
    let written = Instant::now();
    let (mut int_sum, mut float_sum) = (0u64, 0u64);
    let mut at = 0;
    for line in text.lines() {
        let Some((a, b)) = line.split_once(',') else { fail(at, line) };
        let (Ok(int), Ok(float)) = (a.parse::<i64>(), b.parse::<f64>()) else { fail(at, line) };
        if at >= want.len() || int != want[at].int || float.to_bits() != want[at].float.to_bits() {
            fail(at, line);
        }
        int_sum = int_sum.wrapping_add(int as u64);
        float_sum = float_sum.wrapping_add(float.to_bits());
        at += 1;
    }
    let read = Instant::now();
    if at != want.len() {
        fail(at, "");
    }
    println!(
        "{int_sum} {float_sum} {} {}",
        (written - start).as_nanos(),
        (read - written).as_nanos()
    );
}
