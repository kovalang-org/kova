// Sieve of Eratosthenes for the primes below `limit`, a few rounds from scratch. Prints the sum
// over the rounds of the number of primes plus their sum. The flags are a std::vector<bool>, one
// bit each: a std::vector<char>, a byte each, took twice the CPU time.
#include <cstddef>
#include <cstdint>
#include <iostream>
#include <vector>

namespace {

// Marks which numbers below `limit` are prime: `is_prime[n]` says whether `n` is. Each prime `p`
// crosses out its multiples from `p * p` on, as the smaller ones were crossed out by a smaller
// prime.
std::vector<bool> sieve(std::size_t limit) {
    std::vector<bool> is_prime(limit, true);
    is_prime[0] = false;
    is_prime[1] = false;
    for (std::size_t p = 2; p * p < limit; ++p) {
        if (is_prime[p]) {
            for (std::size_t multiple = p * p; multiple < limit; multiple += p) {
                is_prime[multiple] = false;
            }
        }
    }
    return is_prime;
}

// The number of primes the sieve marked, plus their sum.
std::uint64_t count_plus_sum(const std::vector<bool>& is_prime) {
    std::uint64_t count = 0;
    std::uint64_t sum = 0;
    for (std::size_t n = 0; n < is_prime.size(); ++n) {
        if (is_prime[n]) {
            count += 1;
            sum += n;
        }
    }
    return count + sum;
}

}  // namespace

int main() {
    constexpr std::size_t limit = 50'000'000;
    constexpr int rounds = 4;
    std::uint64_t checksum = 0;
    for (int round = 0; round < rounds; ++round) {
        checksum += count_plus_sum(sieve(limit));
    }
    std::cout << checksum << '\n';
}
