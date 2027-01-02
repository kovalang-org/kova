use ruint::aliases::{U128, U256, U512};
use std::io::{Read, stdin};

fn muldiv(x: U256, b: U256, d: U256) -> U256 {
    let p: U512 = x.widening_mul(b);
    (p / U512::from(d)).wrapping_to()
}
fn muldiv128(x: u128, b: u128, d: u128) -> u128 {
    let p: U256 = U128::from(x).widening_mul(U128::from(b));
    (p / U256::from(d)).wrapping_to()
}
fn mulmod128(x: u128, b: u128, d: u128) -> u128 {
    U128::from(x).mul_mod(U128::from(b), U128::from(d)).to()
}
fn trace128(h: u64, x: u128) -> u64 {
    h.wrapping_mul(33)
        .wrapping_add(x as u64)
        .wrapping_add((x >> 64) as u64)
}
fn trace256(h: u64, x: U256) -> u64 {
    x.as_limbs()
        .iter()
        .copied()
        .fold(h.wrapping_mul(33), u64::wrapping_add)
}
fn ledger(bank: &[[u128; 3]], count: usize) -> u128 {
    let mut h = 0;
    let mut state = 0;
    for _ in 0..count {
        let (mut total, mut units) = (0, 0);
        for &[a, b, _] in bank {
            let price = a as i64 as i128 * 1000000 + (state & 65535) as i128;
            total += price * b as i128;
            units += b as i128;
        }
        state = (total ^ (total / units)) as u128;
        h = trace128(h, state);
    }
    state ^ h as u128
}
fn swaps(bank: &[[U256; 3]], count: usize) -> U256 {
    let mut h = 0;
    let mut left = U256::from(10u128.pow(27));
    let mut right = left + left;
    for _ in 0..count {
        for &[a, _, _] in bank {
            let paid = a * U256::from(997);
            let out = muldiv(paid, right, left * U256::from(1000) + paid);
            (left, right) = (right - out, left + a);
            h = trace256(h, left ^ right);
        }
    }
    left ^ right ^ U256::from(h)
}
fn evm(bank: &[[U256; 3]], count: usize) -> U256 {
    let mut h = 0;
    let mut code = [0; 21];
    stdin().read_exact(&mut code).unwrap();
    let mut s = [U256::ZERO; 4];
    for _ in 0..count {
        for &[a, b, d] in bank {
            let mut i = 0;
            for op in code {
                match op {
                    0 | 1 | 2 | 10 => {
                        i += 1;
                        s[i] = match op {
                            0 => a,
                            1 => b,
                            2 => d,
                            _ => U256::ONE,
                        };
                    }
                    7 => {
                        i -= 2;
                        s[i] = s[i].mul_mod(s[i + 1], s[i + 2]);
                    }
                    _ => {
                        i -= 1;
                        let (x, y) = (s[i], s[i + 1]);
                        s[i] = match op {
                            3 => x + y,
                            4 => x * y,
                            5 => x / y,
                            6 => x % y,
                            8 => x << (y.as_limbs()[0] & 255) as usize,
                            9 => U256::from(x < y),
                            _ => panic!(),
                        };
                    }
                }
            }
            h = trace256(h, s[0]);
        }
    }
    s[0] ^ U256::from(h)
}

fn sdiv256(x: U256, b: U256, _: U256) -> U256 {
    let q = magnitude(x) / magnitude(b);
    if (x ^ b).bit(255) {
        q.wrapping_neg()
    } else {
        q
    }
}
fn magnitude(x: U256) -> U256 {
    if x.bit(255) { x.wrapping_neg() } else { x }
}
fn smuldiv256(x: U256, b: U256, d: U256) -> U256 {
    let q = muldiv(magnitude(x), magnitude(b), magnitude(d));
    if (x ^ b ^ d).bit(255) {
        q.wrapping_neg()
    } else {
        q
    }
}
fn smuldiv128(x: u128, b: u128, d: u128) -> u128 {
    let mag = |v: u128| (v as i128).unsigned_abs();
    let q = muldiv128(mag(x), mag(b), mag(d));
    if ((x ^ b ^ d) as i128) < 0 {
        q.wrapping_neg()
    } else {
        q
    }
}

// Specialise once per operation and chain count, not a dispatch per arithmetic instruction.
macro_rules! kernels {
    ($name:ident,$t:ty,$bits:literal,$low:expr,$trace:path,$div:path,$mod:path,$shr:expr,$sdiv:expr,$smuldiv:path,$real:expr) => {
        fn $name<const N: usize>(op: &str, count: usize) {
            type T = $t;
            let low = $low;
            let mut bytes = vec![0; 256 * 3 * ($bits / 8)];
            stdin().read_exact(&mut bytes).unwrap();
            let mut words = bytes
                .chunks_exact($bits / 8)
                .map(|w| T::from_le_bytes(<[u8; $bits / 8]>::try_from(w).unwrap()));
            let bank: [[T; 3]; 256] =
                std::array::from_fn(|_| std::array::from_fn(|_| words.next().unwrap()));
            let mut state = [T::default(); N];
            macro_rules! run {
                ($step:expr) => {{
                    let mut h = [0; N];
                    let step: fn(T, T, T) -> T = $step;
                    for _ in 0..count {
                        for (i, &[a, b, d]) in bank.iter().enumerate() {
                            state[i % N] = step(state[i % N] ^ a, b, d);
                            h[i % N] = $trace(h[i % N], state[i % N]);
                        }
                    }
                    for i in 0..N {
                        state[i] ^= T::from(h[i]);
                    }
                }};
            }
            match op {
                "add" | "sadd" => run!(|x, b, _| x.wrapping_add(b)),
                "sub" | "ssub" => run!(|x, b, _| x.wrapping_sub(b)),
                "mul" | "smul" => run!(|x, b, _| x.wrapping_mul(b)),
                "sshift" => run!($shr),
                "sless" => run!(|x, b, _| {
                    let sign = T::from(1u64) << ($bits - 1usize);
                    if (x ^ sign) < (b ^ sign) {
                        T::MAX
                    } else {
                        T::default()
                    }
                }),
                "sdiv" => run!($sdiv),
                "smuldiv" => run!($smuldiv),
                "less" => run!(|x, b, _| if x < b { T::MAX } else { T::default() }),
                "shift" => run!(|x, b, _| x << (($low)(b) as usize % $bits)),
                "div64" | "div128" | "div256" => run!(|x, b, _| x / b),
                "muldiv" => run!($div),
                "mulmod" => run!($mod),
                "checked_add" => run!(|x, b, _| (x >> 1usize).checked_add(b).unwrap()),
                "checked_sub" => run!(|x, b, _| (x | (T::from(1u64) << ($bits - 1usize)))
                    .checked_sub(b)
                    .unwrap()),
                "checked_mul" => run!(|x, b, _| (x >> ($bits / 2usize)).checked_mul(b).unwrap()),
                "decimal" => run!(|x, _, _| {
                    let s = x.to_string();
                    s.parse::<T>()
                        .unwrap()
                        .wrapping_add(T::from(s.len() as u64))
                }),
                "hex" => run!(|x, _, _| {
                    let s = format!("{x:x}");
                    T::from_str_radix(&s, 16)
                        .unwrap()
                        .wrapping_add(T::from(s.len() as u64))
                }),
                _ => state[0] = ($real)(op, &bank, count),
            }
            let mut hash = 14695981039346656037u64;
            for x in state {
                for shift in (0usize..$bits).step_by(64) {
                    hash = (hash ^ low(x >> shift)).wrapping_mul(1099511628211);
                }
            }
            println!("{hash}");
        }
    };
}
kernels!(
    small,
    u128,
    128,
    |x: u128| x as u64,
    trace128,
    muldiv128,
    mulmod128,
    |x, b, _| ((x as i128) >> (b % 128)) as u128,
    |x, b, _| (x as i128 / b as i128) as u128,
    smuldiv128,
    |_: &str, b: &[[u128; 3]; 256], n| ledger(b, n)
);
kernels!(
    large,
    U256,
    256,
    |x: U256| x.as_limbs()[0],
    trace256,
    muldiv,
    U256::mul_mod,
    |x, b, _| x.arithmetic_shr(b.as_limbs()[0] as usize % 256),
    sdiv256,
    smuldiv256,
    |op: &str, b: &[[U256; 3]; 256], n| if op == "swap" { swaps(b, n) } else { evm(b, n) }
);
fn main() {
    let args: Vec<_> = std::env::args().collect();
    let run = match (&*args[2], &*args[3]) {
        ("128", "1") => small::<1>,
        ("128", "4") => small::<4>,
        ("256", "1") => large::<1>,
        ("256", "4") => large::<4>,
        _ => panic!(),
    };
    run(&args[1], args[4].parse().unwrap());
}
