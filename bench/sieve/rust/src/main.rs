//! Sieve of Eratosthenes for the primes below `LIMIT`, a few rounds from scratch. Prints the
//! sum over the rounds of the number of primes plus their sum.

const LIMIT: usize = 50_000_000;
const ROUNDS: u32 = 4;

/// Marks which numbers below `limit` are prime: `is_prime[n]` says whether `n` is. Each
/// prime `p` crosses out its multiples from `p * p` on, as the smaller ones were crossed out
/// by a smaller prime.
fn sieve(limit: usize) -> Vec<bool> {
    let mut is_prime = vec![true; limit];
    is_prime[0] = false;
    is_prime[1] = false;
    let mut p = 2;
    while p * p < limit {
        if is_prime[p] {
            for multiple in (p * p..limit).step_by(p) {
                is_prime[multiple] = false;
            }
        }
        p += 1;
    }
    is_prime
}

/// The number of primes the sieve marked, plus their sum.
fn count_plus_sum(is_prime: &[bool]) -> u64 {
    let mut count = 0;
    let mut sum = 0;
    for (n, &prime) in is_prime.iter().enumerate() {
        if prime {
            count += 1;
            sum += n as u64;
        }
    }
    count + sum
}

fn main() {
    let checksum: u64 = (0..ROUNDS).map(|_| count_plus_sum(&sieve(LIMIT))).sum();
    println!("{checksum}");
}
