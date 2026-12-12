package main

import (
	"encoding/binary"
	"fmt"
	"math/bits"
	"os"
	"time"
)

const (
	records = 5000
	record  = 1024
	passes  = 50
	prime1  = uint64(0x9E3779B185EBCA87)
	prime2  = uint64(0xC2B2AE3D27D4EB4F)
)

func round(acc, word uint64) uint64 {
	return bits.RotateLeft64(acc+word*prime2, 31) * prime1
}

func finish(a, b, c, d uint64) uint64 {
	return bits.RotateLeft64(a, 1) + bits.RotateLeft64(b, 7) + bits.RotateLeft64(c, 12) + bits.RotateLeft64(d, 18)
}

func hashOrder(data []byte) uint64 {
	a, b, c, d := prime1, prime2, uint64(0), uint64(0)
	a += prime2
	d -= prime1
	for len(data) > 0 {
		block := data[:32]
		a = round(a, binary.LittleEndian.Uint64(block[:8]))
		b = round(b, binary.LittleEndian.Uint64(block[8:16]))
		c = round(c, binary.LittleEndian.Uint64(block[16:24]))
		d = round(d, binary.LittleEndian.Uint64(block[24:32]))
		data = data[32:]
	}
	return finish(a, b, c, d)
}

func shifts(b []byte) uint64 {
	return uint64(b[0]) | uint64(b[1])<<8 | uint64(b[2])<<16 | uint64(b[3])<<24 |
		uint64(b[4])<<32 | uint64(b[5])<<40 | uint64(b[6])<<48 | uint64(b[7])<<56
}

func hashShifts(data []byte) uint64 {
	a, b, c, d := prime1, prime2, uint64(0), uint64(0)
	a += prime2
	d -= prime1
	for len(data) > 0 {
		block := data[:32]
		a = round(a, shifts(block[:8]))
		b = round(b, shifts(block[8:16]))
		c = round(c, shifts(block[16:24]))
		d = round(d, shifts(block[24:32]))
		data = data[32:]
	}
	return finish(a, b, c, d)
}

func main() {
	data := make([]byte, records*record)
	seed := uint64(7)
	for i := range data {
		seed = seed*6364136223846793005 + 1442695040888963407
		data[i] = byte(seed >> 56)
	}
	byHand := len(os.Args) > 1 && os.Args[1] == "shifts"
	start := time.Now()
	var check uint64
	for range passes {
		for at := 0; at < len(data); at += record {
			r := data[at : at+record]
			if byHand {
				check = check*31 + hashShifts(r)
			} else {
				check = check*31 + hashOrder(r)
			}
		}
	}
	fmt.Println(check, time.Since(start).Nanoseconds()/passes)
}
