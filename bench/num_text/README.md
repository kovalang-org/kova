# Numbers to and from text

One [scoreboard](../README.md) program with two inputs measures how fast each language writes numbers as text and reads them back. Each lane makes rows of an `i64` and an `f64` from xorshift32, writes them as lines `int,float` into one buffer with the language's ordinary decimal form, then reads every line back with its ordinary parser and checks that each value reads back bit for bit.

- `num_text/prices`, 4,000,000 lines: counts below 10^6 and amounts below 10^6 with two decimals (`f64(n) / 100.0`), short text that Kova, Go and Rust read with one exact floating-point operation.
- `num_text/roundtrip`, 300,000 lines: any `i64`, and any finite `f64` made from 64 random bits: every exponent, subnormals included. Its shortest text has mostly 16 or 17 digits, too many for that one operation.

| Lane | Writes | Reads |
|---|---|---|
| [Kova](kova/src/main.kova) | `out->append("${int},${float}\n")`: the shortest text that reads back | `i64.parse`, `f64.parse` |
| [C](c/main.c) | `snprintf` with `%lld,%.17g`: C has no shortest form, so 17 digits | `strtoll`, `strtod` |
| [Go](go/main.go) | `strconv.AppendInt`, `strconv.AppendFloat(…, 'g', -1, 64)` | `strconv.ParseInt`, `strconv.ParseFloat` |
| [Rust](rust/src/main.rs) | `writeln!` with `{},{:?}` | `str::parse` |

Rust writes the float with `{:?}`, not `{}`. Both write the shortest digits that read back, but `{}` never writes an exponent, so a random `f64` would take 164 bytes on average (a subnormal over 300) where the other lanes take about 22, and Rust's roundtrip lane would write and read about 7 times the text of the others. `{:?}` switches to an exponent below 1e-4 and from 1e16 up, as Kova does: on both inputs Rust writes the same text as Kova, byte for byte, except the last digit of a few values that lie exactly halfway between two shortest forms (77 of the 300,000 in `roundtrip`), where each picks a different one.

Every lane prints the sum of the ints and the sum of the floats' bit patterns, each wrapping at 2^64, then the nanoseconds the writing and the reading took (monotonic clock). The scoreboard checks the two sums and measures the whole process, input generation included, independently of the printed times. Work is lines.

From the repository root, check both inputs or run one by hand:

```sh
python3 bench/bench.py bench/out/num-text-check --kova "$(command -v kova)" --smoke --only num_text
kova build --release --out-dir=out bench/num_text/kova && out/num_text roundtrip
clang -O2 -o num-text-c bench/num_text/c/main.c && ./num-text-c prices
```
