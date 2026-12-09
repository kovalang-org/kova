package main

import (
	"bufio"
	"fmt"
	"io"
	"log"
	"os"
)

const (
	size          = 3001
	maxIterations = 50
)

func inSet(real, imag float64) bool {
	var zr, zi, zrSquared, ziSquared float64
	for range maxIterations {
		zi = 2*zr*zi + imag
		zr = zrSquared - ziSquared + real
		zrSquared, ziSquared = zr*zr, zi*zi
		if zrSquared+ziSquared > 4 {
			return false
		}
	}
	return true
}

func writePBM(out io.Writer) error {
	if _, err := fmt.Fprintf(out, "P4\n%d %d\n", size, size); err != nil {
		return err
	}
	for y := range size {
		var row [(size + 7) / 8]byte
		imag := 2*float64(y)/size - 1
		for x := range size {
			real := 2*float64(x)/size - 1.5
			if inSet(real, imag) {
				row[x/8] |= 0x80 >> (x % 8)
			}
		}
		if _, err := out.Write(row[:]); err != nil {
			return err
		}
	}
	return nil
}

func main() {
	out := bufio.NewWriter(os.Stdout)
	if err := writePBM(out); err != nil {
		log.Fatal(err)
	}
	if err := out.Flush(); err != nil {
		log.Fatal(err)
	}
}
