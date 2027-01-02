use std::{env, process};

const GAP: i32 = 3;

fn substitution(x: u8, y: u8) -> i32 {
    if x == y {
        2
    } else {
        -1
    }
}

fn align(a: &[u8], b: &[u8], trace: bool, mut check: u64) -> u64 {
    let width = b.len() + 1;
    let rows = if trace { a.len() + 1 } else { 2 };
    let mut table = vec![0; rows * width];
    for j in 0..width {
        table[j] = -GAP * j as i32;
    }
    let mut prev = 0;
    for i in 1..=a.len() {
        let cur = (i % rows) * width;
        table[cur] = -GAP * i as i32;
        for j in 1..width {
            let diagonal = table[prev + j - 1] + substitution(a[i - 1], b[j - 1]);
            let up = table[prev + j] - GAP;
            let left = table[cur + j - 1] - GAP;
            table[cur + j] = diagonal.max(up).max(left);
        }
        prev = cur;
    }
    check = check
        .wrapping_mul(31)
        .wrapping_add(table[prev + b.len()] as u64);
    if trace {
        let (mut i, mut j) = (a.len(), b.len());
        while i > 0 || j > 0 {
            let at = i * width + j;
            let score = table[at];
            let step = if i > 0
                && j > 0
                && score == table[at - width - 1] + substitution(a[i - 1], b[j - 1])
            {
                i -= 1;
                j -= 1;
                1
            } else if i > 0 && score == table[at - width] - GAP {
                i -= 1;
                2
            } else {
                j -= 1;
                3
            };
            check = check.wrapping_mul(31).wrapping_add(step);
        }
    }
    check
}

fn main() {
    let args: Vec<_> = env::args().collect();
    if args.len() != 2 {
        process::exit(2);
    }
    let (trace, count, length) = match args[1].as_str() {
        "trace" => (true, 10, 4000),
        "score" => (false, 1, 17000),
        _ => process::exit(2),
    };
    let mut state = 7u32;
    let mut check = 0;
    let mut cells = 0;
    for _ in 0..count {
        let mut a = Vec::with_capacity(length);
        let mut b = Vec::with_capacity(2 * length);
        for _ in 0..length {
            state = state.wrapping_mul(1664525).wrapping_add(1013904223);
            let base = b"ACGT"[(state >> 30) as usize];
            let extra = b"ACGT"[((state >> 28) & 3) as usize];
            a.push(base);
            match (state >> 24) & 15 {
                0 => (),
                1 => {
                    b.push(extra);
                    b.push(base);
                }
                2 | 3 => b.push(extra),
                _ => b.push(base),
            }
        }
        check = align(&a, &b, trace, check);
        cells += a.len() * b.len();
    }
    println!("{check} {cells}");
}
