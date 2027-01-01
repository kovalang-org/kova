# Output volume

One [scoreboard](../README.md) program takes `lines`, `fasta` or `print`. Each lane generates the same input in memory with xorshift32 (seed 2463534242) before starting the kernel clock.

- **`lines`** formats 5,000,000 records, 33 bytes per line: a seven-digit ID right-aligned to eight columns, an ASCII name left-aligned to twelve, a price with two decimal places, and a three-digit count. Prices are stored as integer cents and converted to a float at formatting time. The kernel includes the final flush.
- **`fasta`** writes 4,096 prebuilt sequence lines of 60 bases plus newline, 1,024 times, for 255,852,544 bytes. The repeated corpus models FASTA's fixed-width sequence body without timing sequence generation, headers or number formatting. Each writer receives one complete line per call and flushes before the clock stops.
- **`print`** prints the ID and count for 1,000,000 records with the ordinary print call, 12 bytes per line, with no explicit buffer. The C lane flushes before the clock stops.

| Lane | Buffered `lines` | Buffered `fasta` | Plain `print` |
|---|---|---|---|
| [Kova](kova/src/main.kova) | Interpolation into an owned `String` per line, then `BufferedWriter` over `FileWriter.stdout` | `BufferedWriter.write` | `stdout::print`, unbuffered |
| [C](c/main.c) | `printf` on redirected stdout (fully buffered) | `fwrite` | `printf`, still fully buffered when redirected |
| [Go](go/main.go) | `fmt.Fprintf` into `bufio.Writer` | `bufio.Writer.Write` | `fmt.Println`, unbuffered |
| [Rust](rust/src/main.rs) | `writeln!` into a `BufWriter` over locked stdout | `BufWriter.write_all` | `println!`, line-buffered |

Kova's formatted write follows the I/O guide. A caller can avoid the per-line allocation by clearing a reusable `String` and passing the interpolation directly to `String.append` before writing the line. For `fasta`, the indexed byte-array element is borrowed directly as a slice; the port doesn't copy a line before handing it to the writer.

The buffered lanes use their default capacities, not a capacity chosen for this workload. In particular, Rust's `BufWriter` defaults to 8 KiB; Go uses 4 KiB, Kova starts at 4 KiB and grows to 64 KiB, and C's stdio chooses its size for the destination (4 KiB for `/dev/null` on Linux with glibc). These are comparisons of the writers as normally used, not of equal-sized buffers or equal syscall counts.

The harness sends the payload on stdout to `/dev/null`: this keeps writes, buffering, and the non-terminal behavior of the print calls, but excludes storage or a pipe reader. Each program reports one line on stderr: the expected byte count (from the fixed line widths), a 64-bit FNV-style fold of every input record's ID, name index, cents and count (or the bytes of one FASTA corpus), then elapsed kernel nanoseconds. The oracle checks this summary, not the discarded payload. The scoreboard also accounts for CPU time of the whole process, including input generation and digesting, separately from the kernel time. This row is not in the headline set.

From the repository root:

```sh
python3 bench/bench.py bench/out/output-volume-check --kova "$(command -v kova)" --smoke --only output_volume
kova build --release --out-dir=out bench/output_volume/kova && out/output_volume lines >/dev/null
```
