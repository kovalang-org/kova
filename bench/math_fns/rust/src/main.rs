use std::time::Instant;

const OPTIONS: usize = 8192;
const PRICE_PASSES: usize = 1220;
const ROWS: usize = 32;
const WIDTH: usize = 1000;
const SOFTMAX_PASSES: usize = 1600;
const ANGLES: usize = 8192;
const TRIG_PASSES: usize = 2800;

struct Rng {
    state: u32,
    digest: u64,
}

impl Rng {
    fn unit(&mut self) -> f64 {
        let mut x = self.state;
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        self.state = x;
        self.digest = (self.digest ^ u64::from(x)).wrapping_mul(1099511628211);
        f64::from(x) / 4294967296.0
    }
}

fn report(rng: Rng, a: f64, b: f64, scale: f64, start: Instant) {
    let elapsed = start.elapsed().as_nanos();
    println!(
        "{} {:.0} {:.0} {elapsed}",
        rng.digest,
        (a * scale).round(),
        (b * scale).round()
    );
}

fn normal_cdf(x: f64) -> f64 {
    let z = x.abs();
    let k = 1.0 / (1.0 + 0.2316419 * z);
    let p = k
        * (0.319381530
            + k * (-0.356563782 + k * (1.781477937 + k * (-1.821255978 + k * 1.330274429))));
    let tail = 0.3989422804014327 * (-0.5 * z * z).exp() * p;
    if x < 0.0 {
        tail
    } else {
        1.0 - tail
    }
}

fn blackscholes(mut rng: Rng) {
    const RATE: f64 = 0.05;
    const VOL: f64 = 0.2;
    let input: Vec<_> = (0..OPTIONS)
        .map(|_| {
            (
                50.0 + 100.0 * rng.unit(),
                50.0 + 100.0 * rng.unit(),
                0.25 + 4.0 * rng.unit(),
            )
        })
        .collect();
    let (mut calls, mut puts) = (0.0, 0.0);
    let start = Instant::now();
    for _ in 0..PRICE_PASSES {
        for &(spot, strike, years) in &input {
            let v = VOL * years.sqrt();
            let d1 = ((spot / strike).ln() + (RATE + 0.5 * VOL * VOL) * years) / v;
            let d2 = d1 - v;
            let (n1, n2) = (normal_cdf(d1), normal_cdf(d2));
            let strike = strike * (-RATE * years).exp();
            calls += spot * n1 - strike * n2;
            puts += strike * (1.0 - n2) - spot * (1.0 - n1);
        }
    }
    report(rng, calls, puts, 1.0, start);
}

fn softmax(mut rng: Rng) {
    let input: Vec<[f64; WIDTH]> = (0..ROWS)
        .map(|_| std::array::from_fn(|_| 20.0 * rng.unit() - 10.0))
        .collect();
    let mut weights = [0.0; WIDTH];
    let (mut mass, mut squares) = (0.0, 0.0);
    let start = Instant::now();
    for _ in 0..SOFTMAX_PASSES {
        for row in &input {
            let max = row.iter().copied().reduce(f64::max).unwrap();
            let mut sum = 0.0;
            for (&x, weight) in row.iter().zip(&mut weights) {
                *weight = (x - max).exp();
                sum += *weight;
            }
            let inverse = 1.0 / sum;
            for &weight in &weights {
                let p = weight * inverse;
                mass += p;
                squares += p * p;
            }
        }
    }
    report(rng, mass, squares, 1000.0, start);
}

fn trig(mut rng: Rng) {
    let scales = [0.5, 1000.0, 1000000.0];
    let input: Vec<_> = (0..ANGLES)
        .map(|i| {
            let scale = scales[i % scales.len()];
            (
                (2.0 * rng.unit() - 1.0) * scale,
                (2.0 * rng.unit() - 1.0) * scale,
            )
        })
        .collect();
    let (mut sines, mut cosines) = (0.0, 0.0);
    let start = Instant::now();
    for _ in 0..TRIG_PASSES {
        for &(sine, cosine) in &input {
            sines += sine.sin();
            cosines += cosine.cos();
        }
    }
    report(rng, sines, cosines, 1000.0, start);
}

fn main() {
    let rng = Rng {
        state: 0x12345678,
        digest: 14695981039346656037,
    };
    let mut args = std::env::args().skip(1);
    match (args.next().as_deref(), args.next()) {
        (Some("blackscholes"), None) => blackscholes(rng),
        (Some("softmax"), None) => softmax(rng),
        (Some("trig"), None) => trig(rng),
        _ => {
            eprintln!("usage: math_fns blackscholes|softmax|trig");
            std::process::exit(2);
        }
    }
}
