use std::mem;
use std::process::exit;
use std::time::Instant;

// edit: pairs of runs of a random text over four letters, each run 2,000 to 5,000 bytes long.
const TEXT_BYTES: usize = 65_536;
const PAIRS: usize = 10;
const RUN_MIN: usize = 2_000;
const RUN_SPREAD: u32 = 3_001;
// life: a square grid of bytes, 1 alive and 0 dead, with a dead border.
const SIDE: usize = 1_024;
const GENERATIONS: usize = 30;
// bfs: each node has 0 to 16 edges to random nodes, 8 on average.
const NODES: u32 = 1_048_576;
const MAX_DEGREE: u32 = 16;
const SOURCES: usize = 2;
const UNSEEN: u32 = u32::MAX;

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

// Levenshtein distance: the fewest byte insertions, deletions and substitutions that turn `a` into `b`, from two
// rows of the table.
fn distance(a: &[u8], b: &[u8]) -> usize {
    let mut prev: Vec<usize> = (0..=b.len()).collect();
    let mut cur = vec![0; b.len() + 1];
    for (i, &ca) in a.iter().enumerate() {
        cur[0] = i + 1;
        for j in 1..=b.len() {
            let left = j - 1;
            let cost = (ca != b[left]) as usize;
            cur[j] = (prev[j].min(cur[left]) + 1).min(prev[left] + cost);
        }
        mem::swap(&mut prev, &mut cur);
    }
    prev[b.len()]
}

// One generation of Conway's Game of Life: writes `grid`'s next generation into `next` and returns how many cells
// are alive in it. Cells on the border stay dead.
fn step(grid: &[u8], next: &mut [u8], width: usize) -> usize {
    let mut alive = 0;
    for y in 1..grid.len() / width - 1 {
        let row = y * width;
        for x in 1..width - 1 {
            let i = row + x;
            let neighbours = grid[i - width - 1]
                + grid[i - width]
                + grid[i - width + 1]
                + grid[i - 1]
                + grid[i + 1]
                + grid[i + width - 1]
                + grid[i + width]
                + grid[i + width + 1];
            let cell = (neighbours == 3 || (neighbours == 2 && grid[i] == 1)) as u8;
            next[i] = cell;
            alive += cell as usize;
        }
    }
    alive
}

// Breadth-first search of a graph in compressed sparse row form: node `u`'s edges go to
// `targets[offsets[u]..offsets[u + 1]]`. Returns the sum of the distances from `source` to every node it reaches.
fn bfs(offsets: &[u32], targets: &[u32], source: u32) -> u64 {
    let mut dist = vec![UNSEEN; offsets.len() - 1];
    let mut queue = Vec::with_capacity(dist.len());
    queue.push(source);
    dist[source as usize] = 0;
    let mut total = 0;
    let mut head = 0;
    while head < queue.len() {
        let u = queue[head] as usize;
        head += 1;
        let d = dist[u] + 1;
        for &v in &targets[offsets[u] as usize..offsets[u + 1] as usize] {
            if dist[v as usize] == UNSEEN {
                dist[v as usize] = d;
                total += d as u64;
                queue.push(v);
            }
        }
    }
    total
}

// Folds one result into the checksum.
fn mix(check: u64, result: u64) -> u64 {
    check.wrapping_mul(31).wrapping_add(result)
}

const USAGE: &str = "usage: index_loops edit|life|bfs";

// `main edit|life|bfs`: makes that kernel's input, runs it, then prints a checksum of every result and the
// nanoseconds the kernel took.
fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() != 2 {
        eprintln!("{USAGE}");
        exit(2);
    }
    let mut random = Xorshift(2463534242);
    let mut check = 0u64;
    // No result is reused: each pair of runs, each generation and each source is new input.
    let nanos = match args[1].as_str() {
        "edit" => {
            let text: Vec<u8> = (0..TEXT_BYTES)
                .map(|_| b'a' + (random.next() % 4) as u8)
                .collect();
            let start = Instant::now();
            for _ in 0..PAIRS {
                let a_len = RUN_MIN + (random.next() % RUN_SPREAD) as usize;
                let b_len = RUN_MIN + (random.next() % RUN_SPREAD) as usize;
                let a_at = random.next() as usize % (TEXT_BYTES - a_len);
                let b_at = random.next() as usize % (TEXT_BYTES - b_len);
                check = mix(
                    check,
                    distance(&text[a_at..a_at + a_len], &text[b_at..b_at + b_len]) as u64,
                );
            }
            start.elapsed().as_nanos()
        }
        "life" => {
            let mut grid = vec![0u8; SIDE * SIDE];
            let mut next = vec![0u8; SIDE * SIDE];
            for y in 1..SIDE - 1 {
                for x in 1..SIDE - 1 {
                    grid[y * SIDE + x] = (random.next() >> 31) as u8;
                }
            }
            let start = Instant::now();
            for _ in 0..GENERATIONS {
                check = mix(check, step(&grid, &mut next, SIDE) as u64);
                mem::swap(&mut grid, &mut next);
            }
            start.elapsed().as_nanos()
        }
        "bfs" => {
            let mut offsets = Vec::with_capacity(NODES as usize + 1);
            let mut targets = Vec::with_capacity(NODES as usize * (MAX_DEGREE / 2) as usize);
            offsets.push(0u32);
            for _ in 0..NODES {
                let degree = random.next() % (MAX_DEGREE + 1);
                for _ in 0..degree {
                    targets.push(random.next() % NODES);
                }
                offsets.push(targets.len() as u32);
            }
            let start = Instant::now();
            for _ in 0..SOURCES {
                check = mix(check, bfs(&offsets, &targets, random.next() % NODES));
            }
            start.elapsed().as_nanos()
        }
        _ => {
            eprintln!("{USAGE}");
            exit(2);
        }
    };
    println!("{check} {nanos}");
}
