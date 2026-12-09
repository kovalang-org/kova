// Sieve of Eratosthenes for the primes below limit, a few rounds from scratch. Prints the
// sum over the rounds of the number of primes plus their sum.
package main

import "fmt"

const (
	limit  = 50_000_000
	rounds = 4
)

// sieve marks which numbers below limit are prime: isPrime[n] says whether n is. Each
// prime p crosses out its multiples from p*p on, as the smaller ones were crossed out by a
// smaller prime.
func sieve(limit int) []bool {
	isPrime := make([]bool, limit)
	for n := 2; n < limit; n++ {
		isPrime[n] = true
	}
	for p := 2; p*p < limit; p++ {
		if isPrime[p] {
			for multiple := p * p; multiple < limit; multiple += p {
				isPrime[multiple] = false
			}
		}
	}
	return isPrime
}

// countPlusSum is the number of primes the sieve marked, plus their sum.
func countPlusSum(isPrime []bool) uint64 {
	var count, sum uint64
	for n, prime := range isPrime {
		if prime {
			count++
			sum += uint64(n)
		}
	}
	return count + sum
}

func main() {
	var checksum uint64
	for range rounds {
		checksum += countPlusSum(sieve(limit))
	}
	fmt.Println(checksum)
}
