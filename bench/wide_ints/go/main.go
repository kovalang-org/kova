package main

import (
	"fmt"
	"math/bits"
	"os"
	"time"
)

const (
	digits = 5000
	items  = 100_000_000
	seed   = 88172645463325252
)

// Three little-endian bigints interleaved by limb.
type limb struct{ n, q, t uint64 }

func mulAdd(a, b, carry uint64) (hi, lo uint64) {
	hi, lo = bits.Mul64(a, b)
	lo, c := bits.Add64(lo, carry, 0)
	return hi + c, lo
}

func refine(xs []limb, k uint64) []limb {
	factor, extra := 2*k+1, k-1
	var nc, qc, tc uint64
	for i, x := range xs {
		hi, lo := mulAdd(x.n, factor, nc)
		ehi, elo := bits.Mul64(x.q, extra)
		n, carry := bits.Add64(lo, elo, 0)
		nc = hi + ehi + carry
		var q, t uint64
		qc, q = mulAdd(x.q, k, qc)
		tc, t = mulAdd(x.t, factor, tc)
		xs[i] = limb{n, q, t}
	}
	if nc|qc|tc != 0 {
		xs = append(xs, limb{nc, qc, tc})
	}
	return xs
}

func atLeast(xs []limb, withQ bool, factor uint64) bool {
	var lc, rc uint64
	ge := true
	for _, x := range xs {
		q := uint64(0)
		if withQ {
			q = x.q
		}
		l, carry := bits.Add64(x.n, q, lc)
		var r uint64
		rc, r = mulAdd(x.t, factor, rc)
		if l != r {
			ge = l > r
		}
		lc = carry
	}
	if lc == rc {
		return ge
	}
	return lc > rc
}

func extract(xs []limb) (uint64, bool) {
	i := len(xs) - 1
	hi := xs[i]
	n, q, t := hi.n>>4, hi.q>>4, hi.t>>4
	if hi.t < 65536 {
		n, q, t = hi.n, hi.q, hi.t
		if i != 0 {
			next := xs[i-1]
			n = n<<32 | next.n>>32
			q = q<<32 | next.q>>32
			t = t<<32 | next.t>>32
		}
	}
	// Omitted fractions are in [0, 1) at the common place value.
	d := n / t
	if n >= d*(t+1) && n+q+2 <= (d+1)*t {
		return d, true
	}
	if n+1 <= (d+1)*t && n+q >= (d+1)*(t+1) {
		return 0, false
	}
	for !atLeast(xs, false, d) {
		d--
	}
	return d, !atLeast(xs, true, d+1)
}

func emit(xs []limb, digit uint64) []limb {
	var borrow, nc, qc uint64
	for i, x := range xs {
		hi, sub := mulAdd(x.t, digit, borrow)
		diff, b := bits.Sub64(x.n, sub, 0)
		borrow = hi + b
		var n, q uint64
		nc, n = mulAdd(diff, 10, nc)
		qc, q = mulAdd(x.q, 10, qc)
		xs[i].n, xs[i].q = n, q
	}
	if nc|qc != 0 {
		xs = append(xs, limb{nc, qc, 0})
	}
	return xs
}

func pidigits() uint64 {
	xs := []limb{{3, 1, 1}}
	var k uint64
	digest := uint64(14695981039346656037)
	for range digits {
		digit, ok := extract(xs)
		for !ok {
			k++
			xs = refine(xs, k)
			digit, ok = extract(xs)
		}
		digest = (digest ^ digit) * 1099511628211
		xs = emit(xs, digit)
	}
	return digest
}

func mulhash() (input, hash uint64) {
	x, hash := uint64(seed), uint64(0xa0761d6478bd642f)
	for range items {
		x ^= x << 13
		x ^= x >> 7
		x ^= x << 17
		hi, lo := bits.Mul64(hash^0xe7037ed1a0b428db, x)
		hash = hi ^ lo
	}
	return x, hash
}

func main() {
	start := time.Now()
	if len(os.Args) == 2 {
		switch os.Args[1] {
		case "pidigits":
			digest := pidigits()
			fmt.Printf("%d %d\n", digest, time.Since(start).Nanoseconds())
			return
		case "mulhash":
			input, hash := mulhash()
			fmt.Printf("%d %d %d\n", input, hash, time.Since(start).Nanoseconds())
			return
		}
	}
	fmt.Fprintln(os.Stderr, "usage: wide_ints pidigits|mulhash")
	os.Exit(2)
}
