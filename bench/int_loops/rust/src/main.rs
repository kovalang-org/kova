use std::process::exit;
use std::time::Instant;

// Items per kernel's input: each slice fits in a core's L2 cache.
const ITEMS: usize = 32_768;
const BYTES: usize = 262_144;
// Passes per kernel: each kernel takes 0.1 to 0.3 s in Kova.
const SUM_PASSES: usize = 20_000;
const DOT_PASSES: usize = 10_000;
const HISTOGRAM_PASSES: usize = 1_000;
const PREFIX_PASSES: usize = 10_000;
const ADLER_PASSES: usize = 2_000;
// zlib's NMAX: the most bytes before Adler-32's sums must be reduced to stay within a u32.
const ADLER_BLOCK: usize = 5_552;
const ADLER_MOD: u32 = 65_521;

// xorshift32, the generator every program of the benchmark shares.
struct Xorshift(u32);

impl Xorshift {
    fn next(&mut self) -> u32 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 17;
        self.0 ^= self.0 << 5;
        self.0
    }
}

fn sum(xs: &[i64]) -> i64 {
    xs.iter().sum()
}

fn dot(xs: &[i32], ys: &[i32]) -> i64 {
    xs.iter().zip(ys).map(|(&x, &y)| x as i64 * y as i64).sum()
}

fn histogram(bytes: &[u8]) -> [u32; 256] {
    let mut counts = [0u32; 256];
    for &byte in bytes {
        counts[byte as usize] += 1;
    }
    counts
}

// Replaces each item with the sum of it and every item before it.
fn prefix(xs: &mut [i64]) {
    let mut total = 0;
    for x in xs {
        total += *x;
        *x = total;
    }
}

fn adler32(bytes: &[u8]) -> u32 {
    let (mut a, mut b) = (1u32, 0u32);
    for block in bytes.chunks(ADLER_BLOCK) {
        for &byte in block {
            a += byte as u32;
            b += a;
        }
        a %= ADLER_MOD;
        b %= ADLER_MOD;
    }
    b << 16 | a
}

// Folds one result into the checksum.
fn mix(check: u64, result: u64) -> u64 {
    check.wrapping_mul(31).wrapping_add(result)
}

const USAGE: &str = "usage: int_loops sum|dot|histogram|prefix|adler";

// `main sum|dot|histogram|prefix|adler`: runs that kernel its passes over the same inputs, then
// prints a checksum of every pass's result and the nanoseconds the passes took.
fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() != 2 {
        eprintln!("{USAGE}");
        exit(2);
    }
    let mut random = Xorshift(2463534242);
    let (mut values, mut xs, mut ys) = (Vec::new(), Vec::new(), Vec::new());
    for _ in 0..ITEMS {
        values.push((random.next() % 2_000_001) as i64 - 1_000_000);
        xs.push((random.next() % 2_000_001) as i32 - 1_000_000);
        ys.push((random.next() % 2_000_001) as i32 - 1_000_000);
    }
    let mut bytes: Vec<u8> = (0..BYTES).map(|_| (random.next() >> 24) as u8).collect();
    let mut check = 0u64;
    let start = Instant::now();
    // Each pass first flips the low bit of one input item, so no pass repeats another's work: no compiler can run a
    // kernel once and reuse its result.
    match args[1].as_str() {
        "sum" => {
            for pass in 0..SUM_PASSES {
                values[pass % ITEMS] ^= 1;
                check = mix(check, sum(&values) as u64);
            }
        }
        "dot" => {
            for pass in 0..DOT_PASSES {
                xs[pass % ITEMS] ^= 1;
                check = mix(check, dot(&xs, &ys) as u64);
            }
        }
        "histogram" => {
            for pass in 0..HISTOGRAM_PASSES {
                bytes[pass % BYTES] ^= 1;
                for count in histogram(&bytes) {
                    check = mix(check, count as u64);
                }
            }
        }
        "prefix" => {
            let mut work = vec![0i64; ITEMS];
            for pass in 0..PREFIX_PASSES {
                values[pass % ITEMS] ^= 1;
                work.copy_from_slice(&values);
                prefix(&mut work);
                check = mix(check, work[ITEMS - 1] as u64);
            }
        }
        "adler" => {
            for pass in 0..ADLER_PASSES {
                bytes[pass % BYTES] ^= 1;
                check = mix(check, adler32(&bytes) as u64);
            }
        }
        _ => {
            eprintln!("{USAGE}");
            exit(2);
        }
    }
    println!("{check} {}", start.elapsed().as_nanos());
}
