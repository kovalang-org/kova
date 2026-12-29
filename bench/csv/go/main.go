package main

import (
	"bufio"
	"encoding/csv"
	"fmt"
	"io"
	"os"
	"slices"
	"strconv"
)

func check(err error) {
	if err != nil {
		panic(err)
	}
}

func main() {
	args := os.Args[1:]
	rows, total := 0, 0
	if args[0] == "write" {
		pairs, err := strconv.Atoi(args[2])
		check(err)
		file, err := os.Create(args[1])
		check(err)
		buf := bufio.NewWriterSize(file, 65536)
		writer := csv.NewWriter(buf)
		check(writer.Write(args[3:9]))
		data := [][]string{args[9:15], args[15:21]}
		for range pairs {
			for _, cells := range data {
				check(writer.Write(cells))
				rows++
				total += len(cells)
			}
		}
		writer.Flush()
		check(writer.Error())
		check(buf.Flush())
		check(file.Close())
	} else {
		file, err := os.Open(args[1])
		check(err)
		defer file.Close()
		reader := csv.NewReader(bufio.NewReaderSize(file, 65536))
		reader.ReuseRecord = true
		header, err := reader.Read()
		check(err)
		filter := args[0] == "filter"
		col := 0
		if filter {
			col = slices.Index(header, args[2])
		}
		for {
			row, err := reader.Read()
			if err == io.EOF {
				break
			}
			check(err)
			rows++
			if args[0] == "lengths" {
				for _, cell := range row {
					total += len(cell)
				}
			} else if !filter {
				total += len(row)
			} else if row[col] == args[3] {
				total++
			}
		}
	}
	fmt.Println(rows, total)
}
