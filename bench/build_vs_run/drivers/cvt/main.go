package main

import (
	"bufio"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"

	cvt "charm.land/cvt"
)

func main() {
	cols, _ := strconv.Atoi(os.Args[1])
	rows, _ := strconv.Atoi(os.Args[2])
	flag := ""
	if len(os.Args) > 4 {
		flag = os.Args[4]
	}
	f, err := os.Open(os.Args[3])
	if err != nil {
		panic(err)
	}
	t := cvt.NewEmulator(cols, rows) // 10,000 lines of scrollback by default
	go io.Copy(io.Discard, t)        // replies: the README says they must be read
	buf := make([]byte, 65536)
	for {
		n, err := f.Read(buf)
		if n > 0 {
			t.Write(buf[:n])
		}
		if err != nil {
			break
		}
	}
	if flag == "-q" {
		return
	}
	t.WriteString("\x1b[?2026l") // the getters show a held-back frame until synchronized output ends
	w := bufio.NewWriter(os.Stdout)
	defer w.Flush()
	for y := range rows {
		var line strings.Builder
		for x := 0; x < cols; {
			c := t.CellAt(x, y)
			s, n := c.Content, max(c.Width, 1)
			if s == "" {
				s = " "
			}
			line.WriteString(s)
			x += n
		}
		fmt.Fprintln(w, strings.TrimRight(line.String(), " "))
	}
	p := t.CursorPosition()
	fmt.Fprintf(w, "cursor %d %d\n", p.Y, p.X)
}
