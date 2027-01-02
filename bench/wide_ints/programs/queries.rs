fn asof(seed: u64, n: usize, ordered: bool) -> u128 {
    let mut times = Vec::new();
    for i in 0..4096 {
        times.push(seed + i * 13);
    }
    let mut total = 0;
    let mut x = seed;
    for i in 0..n {
        x = x.wrapping_mul(6364136223846793005).wrapping_add(1);
        let t = seed + if ordered { i as u64 % 53248 } else { (x >> 32) % 53248 };
        let (mut first, mut last) = (0, times.len());
        while first != last {
            let pivot = (first + last) >> 1;
            if t < times[pivot] {
                last = pivot;
            } else {
                first = pivot + 1;
            }
        }
        total += t as u128 * times[first - 1] as u128;
    }
    total
}

fn mark(mut x: u64, n: usize) -> i128 {
    let mut total = 0;
    for _ in 0..n {
        let prev = x as u32;
        x = x.wrapping_mul(6364136223846793005).wrapping_add(1);
        let price = x as u32;
        let lots = (x >> 32) as i32;
        total += (price as i128 - prev as i128) * lots as i128;
    }
    total
}

fn main() {
    let args: Vec<_> = std::env::args().collect();
    let seed = args[2].parse().unwrap();
    let n = args[3].parse().unwrap();
    match args[1].as_str() {
        "mark" => println!("{}", mark(seed, n)),
        "asof" | "ordered" => println!("{}", asof(seed, n, args[1] == "ordered")),
        _ => panic!("unknown program"),
    }
}
