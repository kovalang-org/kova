package main

import (
	"fmt"
	"math"
	"os"
	"time"
)

const (
	options       = 8192
	pricePasses   = 1220
	rows          = 32
	width         = 1000
	softmaxPasses = 1600
	angles        = 8192
	trigPasses    = 2800
)

type rng struct {
	state  uint32
	digest uint64
}

func (r *rng) unit() float64 {
	x := r.state
	x ^= x << 13
	x ^= x >> 17
	x ^= x << 5
	r.state = x
	r.digest = (r.digest ^ uint64(x)) * 1099511628211
	return float64(x) / 4294967296.0
}

func report(r rng, a, b, scale float64, start time.Time) {
	elapsed := time.Since(start).Nanoseconds()
	fmt.Printf("%d %.0f %.0f %d\n", r.digest, math.Round(a*scale), math.Round(b*scale), elapsed)
}

func normalCDF(x float64) float64 {
	z := math.Abs(x)
	k := 1.0 / (1.0 + 0.2316419*z)
	p := k * (0.319381530 + k*(-0.356563782+k*(1.781477937+k*(-1.821255978+k*1.330274429))))
	tail := 0.3989422804014327 * math.Exp(-0.5*z*z) * p
	if x < 0 {
		return tail
	}
	return 1.0 - tail
}

func blackscholes(r rng) {
	const rate, vol = 0.05, 0.2
	type option struct{ spot, strike, years float64 }
	input := make([]option, options)
	for i := range input {
		input[i] = option{50.0 + 100.0*r.unit(), 50.0 + 100.0*r.unit(), 0.25 + 4.0*r.unit()}
	}
	var calls, puts float64
	start := time.Now()
	for range pricePasses {
		for _, o := range input {
			v := vol * math.Sqrt(o.years)
			d1 := (math.Log(o.spot/o.strike) + (rate+0.5*vol*vol)*o.years) / v
			d2 := d1 - v
			n1, n2 := normalCDF(d1), normalCDF(d2)
			strike := o.strike * math.Exp(-rate*o.years)
			calls += o.spot*n1 - strike*n2
			puts += strike*(1.0-n2) - o.spot*(1.0-n1)
		}
	}
	report(r, calls, puts, 1.0, start)
}

func softmax(r rng) {
	input := make([][width]float64, rows)
	for i := range input {
		for j := range input[i] {
			input[i][j] = 20.0*r.unit() - 10.0
		}
	}
	var weights [width]float64
	var mass, squares float64
	start := time.Now()
	for range softmaxPasses {
		for i := range input {
			row := &input[i]
			max := row[0]
			for _, x := range row[1:] {
				if x > max {
					max = x
				}
			}
			var sum float64
			for j, x := range row {
				weight := math.Exp(x - max)
				weights[j] = weight
				sum += weight
			}
			inverse := 1.0 / sum
			for _, weight := range weights {
				p := weight * inverse
				mass += p
				squares += p * p
			}
		}
	}
	report(r, mass, squares, 1000.0, start)
}

func trig(r rng) {
	type pair struct{ sine, cosine float64 }
	input := make([]pair, angles)
	scales := [...]float64{0.5, 1000.0, 1000000.0}
	for i := range input {
		scale := scales[i%len(scales)]
		input[i] = pair{(2.0*r.unit() - 1.0) * scale, (2.0*r.unit() - 1.0) * scale}
	}
	var sines, cosines float64
	start := time.Now()
	for range trigPasses {
		for _, a := range input {
			sines += math.Sin(a.sine)
			cosines += math.Cos(a.cosine)
		}
	}
	report(r, sines, cosines, 1000.0, start)
}

func main() {
	if len(os.Args) == 2 {
		r := rng{0x12345678, 14695981039346656037}
		switch os.Args[1] {
		case "blackscholes":
			blackscholes(r)
			return
		case "softmax":
			softmax(r)
			return
		case "trig":
			trig(r)
			return
		}
	}
	fmt.Fprintln(os.Stderr, "usage: math_fns blackscholes|softmax|trig")
	os.Exit(2)
}
