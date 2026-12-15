use std::env;
use std::process::ExitCode;
use std::sync::{mpsc::sync_channel, Mutex};
use std::thread;
use std::time::Instant;

const ROUNDS: usize = 1_000_000;
const ADDS: usize = 1_000_000;
const TILE: usize = 4096;
const COPIES: usize = 24_576;

fn pingpong() -> u64 {
    let (send_ping, recv_ping) = sync_channel::<u64>(0);
    let (send_pong, recv_pong) = sync_channel(0);
    thread::scope(|s| {
        s.spawn(move || {
            for _ in 0..ROUNDS {
                send_pong.send(recv_ping.recv().unwrap() + 1).unwrap();
            }
        });
        let mut n = 0;
        for _ in 0..ROUNDS {
            send_ping.send(n).unwrap();
            n = recv_pong.recv().unwrap();
        }
        n
    })
}

fn input() -> Vec<u8> {
    let pattern: [u8; TILE] = std::array::from_fn(|i| i as u8);
    pattern.repeat(COPIES)
}

fn mapreduce(xs: &[u8], workers: usize) -> u64 {
    thread::scope(|s| {
        let handles: Vec<_> = xs
            .chunks(xs.len().div_ceil(workers))
            .map(|part| {
                s.spawn(move || {
                    part.iter()
                        .map(|&byte| {
                            let n = u64::from(byte);
                            n * n + 3
                        })
                        .sum::<u64>()
                })
            })
            .collect();
        handles.into_iter().map(|t| t.join().unwrap()).sum()
    })
}

fn locked_count(workers: usize) -> u64 {
    let counter = Mutex::new(0);
    thread::scope(|s| {
        for i in 0..workers {
            let count = ADDS / workers + usize::from(i < ADDS % workers);
            let counter = &counter;
            s.spawn(move || {
                for _ in 0..count {
                    *counter.lock().unwrap() += 1;
                }
            });
        }
    });
    counter.into_inner().unwrap()
}

fn main() -> ExitCode {
    let args: Vec<_> = env::args().collect();
    let kernel = match args.as_slice() {
        [_, kernel @ ..] if kernel.len() == 1 => kernel[0].as_str(),
        _ => "",
    };
    let xs = if kernel == "mapreduce" {
        input()
    } else {
        Vec::new()
    };
    let input_digest = if kernel == "mapreduce" {
        xs[..TILE].iter().fold(14695981039346656037u64, |hash, &b| {
            (hash ^ u64::from(b)).wrapping_mul(1099511628211)
        })
    } else {
        0
    };
    let workers = thread::available_parallelism().unwrap().get();
    let start = Instant::now();
    let total = match kernel {
        "pingpong" => pingpong(),
        "mapreduce" => mapreduce(&xs, workers),
        "lock" => locked_count(workers),
        _ => {
            eprintln!("usage: concurrency pingpong|mapreduce|lock");
            return ExitCode::from(2);
        }
    };
    let elapsed = start.elapsed().as_nanos();
    if kernel == "mapreduce" {
        println!("{input_digest} {total} {elapsed}");
    } else {
        println!("{total} {elapsed}");
    }
    ExitCode::SUCCESS
}
