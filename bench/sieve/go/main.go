// Sieve of Eratosthenes for the primes below limit, a few rounds from scratch. Prints the
// sum over the rounds of the number of primes plus their sum.
package main

import "fmt"

const (
	limit  = 50_000_000
	rounds = 4
)

// sieve marks which numbers below limit are composite: composite[n] says whether n is, and
// every n from 2 on that isn't is prime. Each prime p crosses out its multiples from p*p
// on, as the smaller ones were crossed out by a smaller prime.
func sieve(limit int) []bool {
	composite := make([]bool, limit)
	for p := 2; p*p < limit; p++ {
		if !composite[p] {
			for multiple := p * p; multiple < limit; multiple += p {
				composite[multiple] = true
			}
		}
	}
	return composite
}

// countPlusSum is the number of primes the sieve left, plus their sum.
func countPlusSum(composite []bool) uint64 {
	var count, sum uint64
	for n := 2; n < len(composite); n++ {
		if !composite[n] {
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
