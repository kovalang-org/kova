use std::{env, process::ExitCode, time::Instant};

const DIGITS: usize = 5000;
const ITEMS: usize = 100_000_000;
const SEED: u64 = 88172645463325252;

// Three little-endian bigints interleaved by limb.
#[derive(Clone, Copy)]
struct Limb {
    n: u64,
    q: u64,
    t: u64,
}

fn refine(xs: &mut Vec<Limb>, k: u16) {
    let k = u128::from(k);
    let (factor, extra) = (2 * k + 1, k - 1);
    let (mut nc, mut qc, mut tc) = (0, 0, 0);
    for x in &mut *xs {
        let n = u128::from(x.n) * factor + u128::from(x.q) * extra + nc;
        let q = u128::from(x.q) * k + qc;
        let t = u128::from(x.t) * factor + tc;
        *x = Limb {
            n: n as u64,
            q: q as u64,
            t: t as u64,
        };
        (nc, qc, tc) = (n >> 64, q >> 64, t >> 64);
    }
    if nc | qc | tc != 0 {
        xs.push(Limb {
            n: nc as u64,
            q: qc as u64,
            t: tc as u64,
        });
    }
}

fn at_least(xs: &[Limb], with_q: bool, factor: u64) -> bool {
    let (mut lc, mut rc) = (0, 0);
    let mut ge = true;
    for &x in xs {
        let lhs = u128::from(x.n) + lc + if with_q { u128::from(x.q) } else { 0 };
        let rhs = u128::from(x.t) * u128::from(factor) + rc;
        let (l, r) = (lhs as u64, rhs as u64);
        if l != r {
            ge = l > r;
        }
        (lc, rc) = (lhs >> 64, rhs >> 64);
    }
    if lc == rc {
        ge
    } else {
        lc > rc
    }
}

fn extract(xs: &[Limb]) -> Option<u64> {
    let (&hi, rest) = xs.split_last().unwrap();
    let (mut n, mut q, mut t) = (hi.n >> 4, hi.q >> 4, hi.t >> 4);
    if hi.t < 65536 {
        (n, q, t) = (hi.n, hi.q, hi.t);
        if let Some(next) = rest.last() {
            n = (n << 32) | (next.n >> 32);
            q = (q << 32) | (next.q >> 32);
            t = (t << 32) | (next.t >> 32);
        }
    }
    // Omitted fractions are in [0, 1) at the common place value.
    let mut d = n / t;
    if n >= d * (t + 1) && n + q + 2 <= (d + 1) * t {
        return Some(d);
    }
    if n + 1 <= (d + 1) * t && n + q >= (d + 1) * (t + 1) {
        return None;
    }
    while !at_least(xs, false, d) {
        d -= 1;
    }
    (!at_least(xs, true, d + 1)).then_some(d)
}

fn emit(xs: &mut Vec<Limb>, digit: u64) {
    let (mut borrow, mut nc, mut qc) = (0, 0, 0);
    for x in &mut *xs {
        let p = u128::from(x.t) * u128::from(digit) + borrow;
        let sub = p as u64;
        let (diff, underflow) = x.n.overflowing_sub(sub);
        let n = u128::from(diff) * 10 + nc;
        let q = u128::from(x.q) * 10 + qc;
        borrow = (p >> 64) + u128::from(underflow);
        (x.n, x.q) = (n as u64, q as u64);
        (nc, qc) = (n >> 64, q >> 64);
    }
    if nc | qc != 0 {
        xs.push(Limb {
            n: nc as u64,
            q: qc as u64,
            t: 0,
        });
    }
}

fn pidigits() -> u64 {
    let mut xs = vec![Limb { n: 3, q: 1, t: 1 }];
    let mut k = 0;
    let mut digest = 14695981039346656037u64;
    for _ in 0..DIGITS {
        let digit = loop {
            if let Some(digit) = extract(&xs) {
                break digit;
            }
            k += 1;
            refine(&mut xs, k);
        };
        digest = (digest ^ digit).wrapping_mul(1099511628211);
        emit(&mut xs, digit);
    }
    digest
}

fn mulhash() -> (u64, u64) {
    let mut x = SEED;
    let mut hash = 0xa0761d6478bd642f;
    for _ in 0..ITEMS {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        let product = u128::from(hash ^ 0xe7037ed1a0b428db) * u128::from(x);
        hash = (product as u64) ^ ((product >> 64) as u64);
    }
    (x, hash)
}

fn main() -> ExitCode {
    let start = Instant::now();
    match env::args().nth(1).as_deref() {
        Some("pidigits") => {
            let digest = pidigits();
            println!("{digest} {}", start.elapsed().as_nanos());
        }
        Some("mulhash") => {
            let (input, hash) = mulhash();
            println!("{input} {hash} {}", start.elapsed().as_nanos());
        }
        _ => {
            eprintln!("usage: wide_ints pidigits|mulhash");
            return ExitCode::from(2);
        }
    }
    ExitCode::SUCCESS
}
