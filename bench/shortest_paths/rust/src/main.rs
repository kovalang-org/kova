use std::cmp::Reverse;
use std::collections::BinaryHeap;

const SIDE: u32 = 256;
const NODES: u32 = SIDE * SIDE;
const SOURCES: usize = 16;

struct Random(u32);
impl Random {
    fn next(&mut self) -> u32 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 17;
        self.0 ^= self.0 << 5;
        self.0
    }
}

struct Edge {
    to: u32,
    cost: u32,
}
struct Graph {
    offsets: Vec<u32>,
    edges: Vec<Edge>,
}

fn grid(r: &mut Random) -> Graph {
    let mut offsets = Vec::with_capacity(NODES as usize + 1);
    let mut edges = Vec::with_capacity(5 * NODES as usize);
    offsets.push(0);
    for u in 0..NODES {
        let mut road = |to| {
            let x = r.next();
            if x % 8 != 0 {
                edges.push(Edge {
                    to,
                    cost: 1 + (x >> 3) % 30,
                });
            }
        };
        if u % SIDE != 0 {
            road(u - 1);
        }
        if u % SIDE != SIDE - 1 {
            road(u + 1);
        }
        if u >= SIDE {
            road(u - SIDE);
        }
        if u + SIDE < NODES {
            road(u + SIDE);
        }
        if r.next() % 256 == 0 {
            edges.push(Edge {
                to: r.next() % NODES,
                cost: 100,
            });
        }
        offsets.push(edges.len() as u32);
    }
    Graph { offsets, edges }
}

trait Queue {
    fn push(&mut self, key: u64);
    fn pop(&mut self) -> Option<u64>;
}

struct Hand {
    heap: Vec<u64>,
    size: usize,
}
impl Queue for Hand {
    fn push(&mut self, key: u64) {
        self.size += 1;
        let mut i = self.size;
        while i > 1 && key < self.heap[i / 2] {
            self.heap[i] = self.heap[i / 2];
            i /= 2;
        }
        self.heap[i] = key;
    }
    fn pop(&mut self) -> Option<u64> {
        if self.size == 0 {
            return None;
        }
        let heap = &mut self.heap;
        let top = heap[1];
        let last = heap[self.size];
        self.size -= 1;
        let size = self.size;
        let mut i = 1;
        while 2 * i <= size {
            let mut c = 2 * i;
            if c < size && heap[c + 1] < heap[c] {
                c += 1;
            }
            if last <= heap[c] {
                break;
            }
            heap[i] = heap[c];
            i = c;
        }
        heap[i] = last;
        Some(top)
    }
}

impl Queue for BinaryHeap<Reverse<u64>> {
    fn push(&mut self, key: u64) {
        self.push(Reverse(key));
    }
    fn pop(&mut self) -> Option<u64> {
        self.pop().map(|Reverse(key)| key)
    }
}

fn search(g: &Graph, sources: &[u32], mut q: impl Queue) -> (u64, u64) {
    let mut checksum = 0u64;
    let mut settled = 0u64;
    for &source in sources {
        let mut dist = vec![u32::MAX; NODES as usize];
        dist[source as usize] = 0;
        q.push(source as u64);
        while let Some(key) = q.pop() {
            let u = key as u32 as usize;
            let d = (key >> 32) as u32;
            if d != dist[u] {
                continue;
            }
            settled += 1;
            checksum = checksum.wrapping_mul(31).wrapping_add(key);
            for edge in &g.edges[g.offsets[u] as usize..g.offsets[u + 1] as usize] {
                let next = d + edge.cost;
                if next < dist[edge.to as usize] {
                    dist[edge.to as usize] = next;
                    q.push((next as u64) << 32 | edge.to as u64);
                }
            }
        }
    }
    (checksum, settled)
}

fn main() {
    let mut r = Random(2463534242);
    let g = grid(&mut r);
    let sources: Vec<_> = (0..SOURCES).map(|_| r.next() % NODES).collect();
    let capacity = g.edges.len() + 1;
    let (checksum, settled) = match std::env::args().nth(1).as_deref() {
        Some("hand") => search(
            &g,
            &sources,
            Hand {
                heap: vec![0; capacity + 1],
                size: 0,
            },
        ),
        Some("std") => search(&g, &sources, BinaryHeap::with_capacity(capacity)),
        _ => std::process::exit(2),
    };
    println!("{checksum} {settled}");
}
