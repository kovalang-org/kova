package main

import (
	"fmt"
	"math"
)

const size = 3200

func matrixEntry(row, col int) float64 {
	diagonal := row + col
	return 1 / float64(diagonal*(diagonal+1)/2+row+1)
}

func multiply(input, output []float64) {
	for row := range output {
		var sum float64
		for col, value := range input {
			sum += matrixEntry(row, col) * value
		}
		output[row] = sum
	}
}

func multiplyTranspose(input, output []float64) {
	for row := range output {
		var sum float64
		for col, value := range input {
			sum += matrixEntry(col, row) * value
		}
		output[row] = sum
	}
}

func multiplyAtA(input, output, intermediate []float64) {
	multiply(input, intermediate)
	multiplyTranspose(intermediate, output)
}

func spectralNorm() (norm, firstComponent float64) {
	var u, v, intermediate [size]float64
	for i := range u {
		u[i] = 1
	}
	for range 10 {
		multiplyAtA(u[:], v[:], intermediate[:])
		multiplyAtA(v[:], u[:], intermediate[:])
	}
	var uv, vv float64
	for i, value := range v {
		uv += u[i] * value
		vv += value * value
	}
	return math.Sqrt(uv / vv), u[0]
}

func main() {
	norm, firstComponent := spectralNorm()
	fmt.Printf("%.9f\n%.9f\n", norm, firstComponent)
}
