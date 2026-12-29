# Streaming CSV

Run `python3 bench/csv/run.py` from the repository root on x86-64 Linux. It fetches sources and samples, builds the ports, checks every result and prints the table. `out/readings.csv` keeps every checked sample, including the one-row Sep runs. Use a release `kova` on PATH (or set `KOVA` to its absolute path), Python 3.12+, curl, Clang, Zig, Go, Rust with Cargo, rootless Podman and permission to count user instructions with Linux perf. No local .NET installation is needed. The files are in `out/` (about 0.6 GB, plus Cargo's `rust/target/` and the SDK container image).

## What is timed

One synchronous worker on one logical CPU, one process per measurement, including startup, open, close and any runtime or JIT threads on that CPU. [measure.c](measure.c) uses `wait4` for user + system CPU and peak RSS, a monotonic clock for elapsed time, and `perf_event_open` for inherited `instructions:u` from exec. GB/s is decimal file bytes divided by **wall** seconds; Ins/B uses the same bytes. The timer runs inside the Sep container, so starting Podman is not timed. The offline run keeps the calling CPU set and allows the perf syscall. Input generation, hashing and output verification are outside the timer.

Read from a regular file warmed by a full SHA-256 pass. No mmap, preloaded input or parallel splitting. Use 64 KiB where configurable (zsv's read buffer requires a 32 KiB maximum row; Sep has a 64 KiB stream reader and starts with 32 Ki UTF-16 characters; zsv's writer fixes its buffer at 256 KiB). Write to a new regular file, including flushing to the page cache, not `fsync`.

Each program prints two decimal integers separated by a space and a newline: data rows processed, then the result below. The header is read or written once, not counted. [inputs.py](inputs.py) uses Python's `csv` as an independent reference on one block and scales the totals. The driver also checks the SHA-256 of the entire output of every writer against the corresponding input, including quoting, header and final LF.

| Command following the executable | Result |
|---|---|
| `count FILE` | Sum of actual field counts, not rows times header width. |
| `lengths FILE` | Sum every cell length after unescaping, in bytes. Sep counts UTF-16 code units; zsv-fast counts raw bytes, including quoting. Both have separate reference sums. |
| `filter FILE NAME VALUE` | Number of matches for exact equality on the decoded field. Resolve NAME once from the header. |
| `struct FILE INPUT` | Deserialize by name and sum numbers as below. Ignore unrequested columns. |
| `write FILE PAIRS HEADER… A… B…` | Emit the six header arguments, then two six-cell text rows A and B, repeated PAIRS times. Sum data fields. |
| `write-struct FILE PAIRS HEADER… A… B…` | Same file from two typed records, constructed once. Serialize on each iteration; sum `id + amount`. |

Writers use only the two generated inputs so they time writing, not reading another CSV. No port implements its own struct mapper. Only `csv` and Kova have the required mapping API here: Serde on `simd-csv` is for selectors, and [Sep](https://github.com/nietras/Sep/tree/v0.19.0#frequently-asked-questions-faq) offers individual column conversion, not object mapping. `csv` derives the writer header from declaration order rather than placing fields by a supplied header as Kova does. For short and quoted struct reads, both Rust readers offer two results: `borrowed` borrows four `&str` fields until the next record; `owned` uses `String` like Kova, so the record can be kept. Both struct writers use owned text. Cities and NFL have no text fields in the result.

## Files

| INPUT | Bytes | Data rows | Filter | Struct fields and sum |
|---|---:|---:|---|---|
| cities | 122,279,485 | 2,559,360 | `Country` = `us` | optional integer `Population` (empty → 0) + `Latitude` as double × 1,000 truncated toward zero per row |
| nfl | 130,999,473 | 959,904 | `off` = `NE` | integer `offscore + defscore` |
| short | 100,000,032 | 8,000,000 | `status` = `a` | all six fields: integer `id`, text `status,name,note,unit`, integer `amount`; sum `id + amount` |
| quoted | 102,400,032 | 1,600,000 | `status` = `paid "yes"` | same as short |

The two downloads are the [rust-csv benchmark samples](https://github.com/BurntSushi/rust-csv/tree/05612e87e6e92910d40d7214b70952b8434fef9b/examples/data/bench), identical by SHA-256 to [csv-race's files](https://github.com/peymanmortazavi/csv-race/tree/a1b278ac56acab067b516b27e9638398b06a3a9e/data). The [repository licence](https://github.com/BurntSushi/rust-csv/blob/05612e87e6e92910d40d7214b70952b8434fef9b/COPYING) is MIT or Unlicense; no separate licence is given there for the NFL play descriptions. These files are downloaded for local measurement, not redistributed here.

* `worldcitiespop.csv` has five quoted records in 20,000, despite the description “no quotes”. Drop those five and repeat the rest 128 times. [MaxMind WorldCities Open Data License](https://www.kaggle.com/datasets/max-mind/world-cities-database) (© 2008 MaxMind Inc.): This product includes data created by MaxMind, available from http://www.maxmind.com/
* `nfl.csv`: repeat the 9,999 plays 96 times; 13 descriptions per block contain quotes.
* `short` and `quoted` deliberately repeat pairs, not random records. The former stresses tiny fields and the latter has four quoted fields per row, doubled quotes, commas and embedded LF. These regular patterns can be easier to predict than production data. All four final byte streams and both downloads have pinned digests.

## Ports and checks

[csv-race's results](https://github.com/peymanmortazavi/csv-race/blob/a1b278ac56acab067b516b27e9638398b06a3a9e/result-all.csv) put csv-zero first on these small samples. Its [commands](https://github.com/peymanmortazavi/csv-race/blob/a1b278ac56acab067b516b27e9638398b06a3a9e/Makefile) use Zig ReleaseFast, zsv (labelled `zsc` in the results) and the copying simd-csv reader. That ranking is not a prediction for larger streams, different builds or operations beyond counting. Here the [ordinary release rules](../README.md#how-ports-are-written) apply, with the named CSV libraries as the subject of comparison.

| Peer | Version, API and instruction set on this CPU |
|---|---|
| Kova | `--release`, baseline x86-64, `std::csv` Reader and Writer over file streams, 64 KiB buffers. |
| csv-zero | [0.5.0](https://github.com/peymanmortazavi/csv-zero/tree/v0.5.0), Zig 0.17.1 ReleaseSafe baseline. Field iterator and Emitter, compile-time SSE2 baseline (32-byte logical vectors), no width tracking. |
| zsv / zsv-fast | [1.4.4](https://github.com/liquidaty/zsv/tree/v1.4.4), Clang 21.1.8 `-O2 -march=x86-64`, SSE2. Push callbacks with the default permissive scanner or the fast scanner, and one shared writer. No row-only shortcut. |
| simd / zero | [simd-csv 0.19.0](https://docs.rs/crate/simd-csv/0.19.0), Rust 1.98.0, `Reader` with reused `ByteRecord` / `ZeroCopyReader`, plus `Writer`. Baseline x86-64, SSE2 delimiter search, runtime AVX2 via `memchr` where applicable. |
| csv | [1.4.0](https://docs.rs/csv/1.4.0/csv/), Rust 1.98.0, reused `ByteRecord` or `StringRecord` with Serde 1.0.230, `Writer::write_byte_record` for repeated text rows. Baseline x86-64, scalar CSV state machine. Crates pinned by `rust/Cargo.lock`. |
| Sep | [0.19.0](https://github.com/nietras/Sep/tree/v0.19.0), .NET SDK 10.0.405, runtime 10.0.16, Release. [Runtime parser selection](https://github.com/nietras/Sep/blob/v0.19.0/src/Sep/Internals/SepParserFactory.cs) prefers AVX-512BW here. SDK image pinned by digest and package by `sep/packages.lock.json`. UTF-16 spans; enable unescaping for filters and lengths and escaping for writes. |
| Go | [encoding/csv 1.27.5](https://pkg.go.dev/encoding/csv@go1.27.5), `ReuseRecord`, `GOAMD64=v1`, `GOMAXPROCS=1`. Baseline with runtime AVX2 in byte searches. Go selects the pinned toolchain because the library ships with it. |

Read the four positions beside **each measurement** as follows. `-` means skipped or not applicable.

1. `U` unescapes all doubled quotes (on write, checks cells and escapes as needed). `L` is lazy: none on count, only the accessed column on filter.
2. `W` checks width.
3. `Q` checks quoting, `P` rejects some nonstandard quoting but is not a strict validator. No input quote validation on write.
4. `V` validates UTF-8 across the whole record, `S` on selected fields including numeric tokens, `T` only in struct text fields, `D` decodes with replacement or encodes UTF-16. A dash means no separate validation of the file's bytes; some writer arguments are already text.

The [fast zsv scanner](https://github.com/liquidaty/zsv/blob/v1.4.4/src/zsv_scan_delim_fast.c#L599) can return raw quoted cells. Its quoted filter produced **0 instead of 800,000**; no time is credited. The other three filter columns are unquoted. The regular scanner passes all four. Go and Kova unescape and check width and quotes without requiring UTF-8 on ordinary reads. Their dialects differ: Go rejects a quote inside plain text. On struct reads `csv` uses `StringRecord` and validates the entire record. `csv bytes` uses `ByteRecord`: Serde skips ignored cells without checking UTF-8 but checks the selected strings and numbers. Kova checks UTF-8 only for text fields going into the struct (none on cities or NFL). Kova validates struct text again on write. On text writes, both Rust writers escape and check width without transcoding. Rust csv builds the two byte records once; C caches cell lengths once. Neither pre-escapes the cells.

Counting is not reading every cell. Kova checks and unescapes the row before returning it, but `len()` does not construct the individual field views. Regular zsv supplies decoded cell descriptors, both copying Rust readers fill byte records, and Go constructs strings. The zero-copy Rust reader indexes cells, Sep decodes the stream and locates column spans, and Zig advances one field at a time; those three need not unescape until asked. Fast zsv leaves quoting intact even on access. Use `lengths` to include accessing **all** fields, not a scan of their contents.

## Measurements

Kova `12a8519176`, Ryzen 5 8600G, Fedora 43, Linux 7.2.13, CPU 5. One-minute load 1.66 → 1.29. Three passes through all applicable lanes per operation, medians by column, range = minimum–maximum CPU ms. All 145 combinations passed the output checks on every pass.

**Against the fastest measured peer:** 4 wins, 5 ties, 11 losses for Kova. Each ratio is Kova CPU divided by peer CPU, so lower is better. A tie means within 5% of the peer or overlapping CPU ranges. The fastest peer can leave quotes intact or borrow text. The last column compares ordinary reads only with readers that unescape every field and check width (11 wins, 1 tie, 0 losses). Neither comparison uses the supplementary ReleaseFast or startup-adjusted figures.

| Input | Operation | Fastest peer | CPU ratio | Kova | Against unescaping width-checkers |
|---|---|---|---:|---|---|
| cities | count | zsv-fast `--P-` | 1.23× | loss | simd 0.71× (win) |
| cities | lengths | zsv-fast `--P-` | 1.03× | tie | zero 0.94× (win) |
| cities | filter | zsv-fast `--P-` | 1.17× | loss | simd 0.74× (win) |
| cities | struct | csv bytes `UW-S` | 0.93× | win |  |
| nfl | count | zsv-fast `--P-` | 1.04× | tie | simd 0.80× (win) |
| nfl | lengths | simd `UW--` | 1.00× | tie | simd 1.00× (tie) |
| nfl | filter | zsv-fast `--P-` | 1.05× | tie | simd 0.82× (win) |
| nfl | struct | csv `UW-V` | 0.66× | win |  |
| short | count | zsv-fast `--P-` | 1.16× | loss | simd 0.54× (win) |
| short | lengths | zsv-fast `--P-` | 0.98× | tie | zero 0.85× (win) |
| short | filter | zsv-fast `--P-` | 1.17× | loss | simd 0.63× (win) |
| short | struct | csv borrowed `UW-V` | 2.17× | loss |  |
| short | write | csv `UW--` | 0.87× | win |  |
| short | write-struct | csv `UW--` | 1.77× | loss |  |
| quoted | count | zsv-fast `--P-` | 2.41× | loss | csv 0.84× (win) |
| quoted | lengths | zsv-fast `--P-` | 1.94× | loss | csv 0.93× (win) |
| quoted | filter | csv `UW--` | 0.87× | win | csv 0.87× (win) |
| quoted | struct | csv borrowed `UW-V` | 1.87× | loss |  |
| quoted | write | simd `UW--` | 1.07× | loss |  |
| quoted | write-struct | csv `UW--` | 1.35× | loss |  |

**Different work:** On quoted lengths Kova takes 0.93× Rust csv's CPU but 1.94× raw zsv-fast's; the latter counts quotes as data. On cities and NFL numeric reads Kova takes 0.93× and 0.65× Rust csv's CPU with `ByteRecord`. Neither checks UTF-8 in skipped cells; only Rust checks it in numeric tokens. On short and quoted reads of records a program can keep, Kova takes 1.57× and 1.37× Rust's CPU with `ByteRecord`, 1.59× and 1.55× with `StringRecord`. Writing those structs takes 1.77× and 1.35×.

**Startup and builds:** Sep net divides bytes by median wall minus median wall for the same operation on the header and one data row. This estimates throughput without startup, not necessarily without later JIT work. Quoted count moves from 0.672 to 0.959 GB/s, versus Kova's 0.953 including startup. `Fast` is csv-zero ReleaseFast as in csv-race, not a contender under the ordinary build rules. Count throughput goes from 0.709/1.039/0.233/0.805 to 1.166/1.660/0.465/1.017 GB/s (cities/NFL/short/quoted).

### Where Kova spends the time

`perf record -e cycles:u -F 4000` on a separate release build with `--internal-symbols`, one run per operation:

* `Scan.plain` accounts for 59% of cities count samples and 43% and 68% of cities and NFL filter samples. On short count, `read_row` itself takes 34% and the plain scanner 32%; Kova executes 25.39 vs raw zsv's 18.80 instructions/byte.
* On quoted count and lengths, 75% and 67% go to `Scan.indexed`, which checks quote placement and decodes doubled quotes. Quoted lengths cost 23.75 vs raw zsv's 8.54 instructions/byte. Quoted text writes spend 92% in `Output.encode`.
* For short and quoted struct reads the generated deserializer, `next_field` and `next_key_in` together take 52% and 41%. The short read costs 264.70 vs 190.61 instructions/byte for the owned Rust struct from a `ByteRecord`. On struct writes the generated serializer and its dispatch take 29% and 23%; `Output.encode` takes 9% and 22%. Kova checks header placement and text on each record.

### All readings by operation

For struct reads, `V` checks the whole Rust record, `S` only selected fields including numbers, `T` only the text Kova hands out, and `Kova numeric` checks no text. The borrowed Rust result cannot outlive the reused record. Sep's last column is the startup-adjusted estimate; all other columns include startup.

| Input | Operation | Lane | Checks | CPU ms | Range | RSS MiB | Wall ms | GB/s | Ins/B | Sep net GB/s |
|---|---|---|---|---:|---:|---:|---:|---:|---:|---:|
| cities | count | csv-zero | L-Q- | 171.8 | 171.4–175.6 | 0.7 | 172.5 | 0.709 | 15.13 |  |
| cities | count | Fast | L-Q- | 104.5 | 104.0–105.8 | 0.6 | 104.8 | 1.166 | 12.79 |  |
| cities | count | zsv | U--- | 105.0 | 104.6–106.1 | 1.7 | 105.5 | 1.159 | 14.20 |  |
| cities | count | zsv-fast | --P- | 59.2 | 59.1–59.7 | 1.8 | 59.5 | 2.054 | 6.76 |  |
| cities | count | simd | UW-- | 102.3 | 102.1–102.6 | 2.3 | 102.7 | 1.191 | 12.58 |  |
| cities | count | zero | LW-- | 87.5 | 86.2–87.5 | 2.3 | 87.8 | 1.393 | 10.70 |  |
| cities | count | csv | UW-- | 182.8 | 181.6–186.3 | 2.4 | 183.4 | 0.667 | 20.50 |  |
| cities | count | Sep | LW-D | 134.1 | 132.3–137.5 | 37.5 | 136.4 | 0.896 | 9.67 | 1.349 |
| cities | count | Kova | UWQ- | 72.7 | 71.7–73.4 | 0.4 | 73.1 | 1.672 | 8.54 |  |
| cities | count | Go | UWQ- | 377.7 | 376.1–381.9 | 6.6 | 379.4 | 0.322 | 47.81 |  |
| cities | lengths | csv-zero | U-Q- | 180.5 | 180.3–182.2 | 0.7 | 181.2 | 0.675 | 18.35 |  |
| cities | lengths | zsv | U--- | 147.2 | 144.6–150.7 | 1.7 | 147.7 | 0.828 | 18.13 |  |
| cities | lengths | zsv-fast | --P- | 93.5 | 93.2–95.8 | 1.8 | 93.9 | 1.303 | 10.70 |  |
| cities | lengths | simd | UW-- | 110.2 | 109.1–110.9 | 2.3 | 110.7 | 1.105 | 14.53 |  |
| cities | lengths | zero | UW-- | 103.1 | 100.4–105.7 | 2.3 | 103.5 | 1.182 | 14.24 |  |
| cities | lengths | csv | UW-- | 195.8 | 193.9–196.0 | 2.3 | 196.4 | 0.623 | 22.61 |  |
| cities | lengths | Sep | UW-D | 165.1 | 161.2–169.5 | 37.3 | 167.9 | 0.728 | 15.23 | 0.978 |
| cities | lengths | Kova | UWQ- | 96.4 | 96.1–97.4 | 0.4 | 97.0 | 1.260 | 13.92 |  |
| cities | lengths | Go | UWQ- | 369.4 | 367.2–370.6 | 6.9 | 371.2 | 0.329 | 48.67 |  |
| cities | filter | csv-zero | L-Q- | 181.5 | 181.2–183.4 | 0.7 | 182.2 | 0.671 | 16.97 |  |
| cities | filter | zsv | U--- | 114.0 | 113.6–116.2 | 1.7 | 114.5 | 1.068 | 15.07 |  |
| cities | filter | zsv-fast | --P- | 68.0 | 67.7–68.1 | 1.7 | 68.3 | 1.790 | 7.64 |  |
| cities | filter | simd | UW-- | 108.4 | 108.0–108.9 | 2.4 | 108.9 | 1.123 | 13.31 |  |
| cities | filter | zero | LW-- | 92.4 | 92.0–95.7 | 2.4 | 92.8 | 1.317 | 11.71 |  |
| cities | filter | csv | UW-- | 193.2 | 189.0–196.5 | 2.4 | 193.8 | 0.631 | 21.36 |  |
| cities | filter | Sep | LW-D | 141.4 | 140.9–146.1 | 37.7 | 144.3 | 0.848 | 11.33 | 1.210 |
| cities | filter | Kova | UWQ- | 79.9 | 79.6–82.2 | 0.4 | 80.3 | 1.523 | 10.19 |  |
| cities | filter | Go | UWQ- | 372.5 | 371.9–376.1 | 6.9 | 374.2 | 0.327 | 48.37 |  |
| cities | struct | csv | UW-V | 365.0 | 364.7–368.6 | 2.4 | 366.0 | 0.334 | 42.29 |  |
| cities | struct | csv bytes | UW-S | 347.7 | 345.5–352.9 | 2.3 | 348.9 | 0.350 | 41.75 |  |
| cities | struct | Kova numeric | UWQ- | 321.7 | 319.6–330.3 | 0.4 | 322.6 | 0.379 | 39.42 |  |
| nfl | count | csv-zero | L-Q- | 125.5 | 122.4–125.7 | 0.7 | 126.0 | 1.039 | 10.28 |  |
| nfl | count | Fast | L-Q- | 78.6 | 77.6–78.7 | 0.6 | 78.9 | 1.660 | 8.66 |  |
| nfl | count | zsv | U--- | 120.1 | 119.6–133.6 | 1.7 | 120.6 | 1.086 | 15.23 |  |
| nfl | count | zsv-fast | --P- | 49.1 | 48.3–49.9 | 1.7 | 49.4 | 2.653 | 4.62 |  |
| nfl | count | simd | UW-- | 64.3 | 63.5–66.4 | 2.2 | 64.6 | 2.029 | 6.93 |  |
| nfl | count | zero | LW-- | 54.8 | 54.3–57.6 | 2.4 | 55.2 | 2.375 | 5.58 |  |
| nfl | count | csv | UW-- | 131.6 | 131.3–132.6 | 2.3 | 132.2 | 0.991 | 15.93 |  |
| nfl | count | Sep | LW-D | 110.2 | 106.5–111.3 | 37.4 | 112.5 | 1.165 | 5.62 | 1.892 |
| nfl | count | Kova | UWQ- | 51.1 | 49.5–52.3 | 0.4 | 57.4 | 2.283 | 4.98 |  |
| nfl | count | Go | UWQ- | 239.4 | 238.0–246.7 | 7.0 | 240.6 | 0.544 | 30.35 |  |
| nfl | lengths | csv-zero | U-Q- | 132.4 | 131.9–134.1 | 0.7 | 132.9 | 0.986 | 12.38 |  |
| nfl | lengths | zsv | U--- | 149.7 | 149.4–150.3 | 1.7 | 150.3 | 0.872 | 17.71 |  |
| nfl | lengths | zsv-fast | --P- | 73.4 | 72.8–75.1 | 1.7 | 73.7 | 1.778 | 7.10 |  |
| nfl | lengths | simd | UW-- | 70.4 | 69.1–71.6 | 2.3 | 70.8 | 1.851 | 8.09 |  |
| nfl | lengths | zero | UW-- | 74.0 | 73.6–76.8 | 2.4 | 74.4 | 1.761 | 7.81 |  |
| nfl | lengths | csv | UW-- | 139.3 | 138.2–142.8 | 2.2 | 139.9 | 0.937 | 17.15 |  |
| nfl | lengths | Sep | UW-D | 129.6 | 126.9–131.4 | 37.4 | 131.5 | 0.996 | 9.72 | 1.499 |
| nfl | lengths | Kova | UWQ- | 70.2 | 68.1–71.2 | 0.4 | 70.7 | 1.852 | 8.44 |  |
| nfl | lengths | Go | UWQ- | 247.0 | 245.3–251.0 | 7.1 | 248.2 | 0.528 | 30.74 |  |
| nfl | filter | csv-zero | L-Q- | 127.1 | 126.7–129.6 | 0.7 | 127.6 | 1.026 | 10.86 |  |
| nfl | filter | zsv | U--- | 123.4 | 122.4–123.5 | 1.8 | 123.9 | 1.057 | 15.41 |  |
| nfl | filter | zsv-fast | --P- | 50.9 | 50.5–52.3 | 1.8 | 51.2 | 2.558 | 4.80 |  |
| nfl | filter | simd | UW-- | 65.1 | 63.8–65.9 | 2.3 | 65.4 | 2.003 | 7.05 |  |
| nfl | filter | zero | LW-- | 56.7 | 56.0–57.0 | 2.3 | 57.0 | 2.297 | 5.81 |  |
| nfl | filter | csv | UW-- | 133.7 | 133.6–133.8 | 2.3 | 134.3 | 0.975 | 16.11 |  |
| nfl | filter | Sep | LW-D | 111.5 | 110.3–112.8 | 37.5 | 114.2 | 1.147 | 6.54 | 1.840 |
| nfl | filter | Kova | UWQ- | 53.4 | 51.9–56.6 | 0.4 | 53.7 | 2.438 | 5.36 |  |
| nfl | filter | Go | UWQ- | 241.0 | 239.7–241.4 | 7.0 | 242.2 | 0.541 | 30.34 |  |
| nfl | struct | csv | UW-V | 210.3 | 209.4–214.7 | 2.3 | 211.0 | 0.621 | 25.64 |  |
| nfl | struct | csv bytes | UW-S | 212.3 | 204.1–213.2 | 2.3 | 212.9 | 0.615 | 24.15 |  |
| nfl | struct | Kova numeric | UWQ- | 138.2 | 136.0–139.0 | 0.4 | 138.7 | 0.945 | 15.47 |  |
| short | count | csv-zero | L-Q- | 428.4 | 426.9–428.8 | 0.7 | 429.7 | 0.233 | 45.38 |  |
| short | count | Fast | L-Q- | 214.5 | 214.2–218.9 | 0.6 | 215.2 | 0.465 | 38.98 |  |
| short | count | zsv | U--- | 199.8 | 199.7–200.1 | 1.8 | 200.3 | 0.499 | 39.31 |  |
| short | count | zsv-fast | --P- | 104.3 | 104.2–105.6 | 1.7 | 104.8 | 0.955 | 18.80 |  |
| short | count | simd | UW-- | 222.8 | 219.2–227.3 | 2.3 | 223.5 | 0.447 | 41.13 |  |
| short | count | zero | LW-- | 183.6 | 178.7–184.7 | 2.3 | 184.2 | 0.543 | 34.65 |  |
| short | count | csv | UW-- | 260.6 | 254.0–263.0 | 2.4 | 261.5 | 0.382 | 48.17 |  |
| short | count | Sep | LW-D | 225.5 | 223.3–225.6 | 37.7 | 228.4 | 0.438 | 22.73 | 0.541 |
| short | count | Kova | UWQ- | 120.9 | 120.9–121.5 | 0.4 | 121.5 | 0.823 | 25.39 |  |
| short | count | Go | UWQ- | 771.1 | 767.5–771.1 | 6.7 | 773.7 | 0.129 | 149.56 |  |
| short | lengths | csv-zero | U-Q- | 458.9 | 455.4–461.2 | 0.7 | 460.2 | 0.217 | 55.94 |  |
| short | lengths | zsv | U--- | 302.9 | 301.9–305.4 | 1.7 | 304.0 | 0.329 | 52.35 |  |
| short | lengths | zsv-fast | --P- | 193.9 | 193.5–194.5 | 1.8 | 194.6 | 0.514 | 31.84 |  |
| short | lengths | simd | UW-- | 244.7 | 242.6–246.7 | 2.3 | 245.6 | 0.407 | 47.69 |  |
| short | lengths | zero | UW-- | 222.7 | 220.3–227.5 | 2.3 | 223.4 | 0.448 | 45.25 |  |
| short | lengths | csv | UW-- | 278.0 | 275.6–281.1 | 2.3 | 279.2 | 0.358 | 55.37 |  |
| short | lengths | Sep | UW-D | 288.4 | 284.8–289.5 | 37.4 | 291.0 | 0.344 | 41.02 | 0.404 |
| short | lengths | Kova | UWQ- | 189.3 | 188.4–193.3 | 0.4 | 191.9 | 0.521 | 43.07 |  |
| short | lengths | Go | UWQ- | 783.9 | 783.0–791.2 | 6.9 | 786.6 | 0.127 | 152.84 |  |
| short | filter | csv-zero | L-Q- | 460.4 | 456.3–463.2 | 0.7 | 461.7 | 0.217 | 52.38 |  |
| short | filter | zsv | U--- | 218.4 | 218.4–220.0 | 1.7 | 219.3 | 0.456 | 42.55 |  |
| short | filter | zsv-fast | --P- | 128.8 | 128.2–130.5 | 1.7 | 129.2 | 0.774 | 22.04 |  |
| short | filter | simd | UW-- | 238.7 | 236.5–239.3 | 2.4 | 239.4 | 0.418 | 43.77 |  |
| short | filter | zero | LW-- | 200.7 | 200.6–200.9 | 2.2 | 201.4 | 0.497 | 38.25 |  |
| short | filter | csv | UW-- | 275.8 | 274.0–277.1 | 2.3 | 276.6 | 0.362 | 51.37 |  |
| short | filter | Sep | LW-D | 230.9 | 228.7–231.3 | 37.7 | 233.7 | 0.428 | 29.42 | 0.527 |
| short | filter | Kova | UWQ- | 150.7 | 147.5–151.8 | 0.4 | 151.3 | 0.661 | 31.71 |  |
| short | filter | Go | UWQ- | 790.9 | 785.4–791.5 | 7.0 | 793.8 | 0.126 | 152.76 |  |
| short | struct | csv borrowed | UW-V | 859.9 | 857.5–934.9 | 2.3 | 862.5 | 0.116 | 128.33 |  |
| short | struct | csv bytes borrowed | UW-S | 911.0 | 908.1–917.0 | 2.4 | 913.9 | 0.109 | 144.29 |  |
| short | struct | csv bytes owned | UW-S | 1193.5 | 1186.0–1199.6 | 2.4 | 1197.2 | 0.084 | 190.61 |  |
| short | struct | csv owned | UW-V | 1173.6 | 1168.2–1204.2 | 2.4 | 1177.6 | 0.085 | 176.41 |  |
| short | struct | Kova owned | UWQT | 1869.0 | 1857.6–1896.1 | 0.4 | 1874.8 | 0.053 | 264.70 |  |
| short | write | csv-zero | U--- | 360.6 | 358.8–361.2 | 0.7 | 361.8 | 0.276 | 69.68 |  |
| short | write | zsv | U--- | 467.7 | 459.0–471.8 | 1.8 | 469.3 | 0.213 | 63.76 |  |
| short | write | simd | UW-- | 268.7 | 262.1–273.8 | 2.3 | 269.8 | 0.371 | 40.09 |  |
| short | write | csv | UW-- | 266.9 | 260.7–277.4 | 2.3 | 267.9 | 0.373 | 46.67 |  |
| short | write | Sep | UW-D | 2365.7 | 2358.6–2372.4 | 39.2 | 2375.5 | 0.042 | 310.92 | 0.043 |
| short | write | Kova | UW-- | 231.8 | 227.2–235.0 | 0.5 | 232.7 | 0.430 | 39.17 |  |
| short | write | Go | U--- | 557.4 | 548.5–557.4 | 2.0 | 559.4 | 0.179 | 100.45 |  |
| short | write-struct | csv | UW-- | 587.1 | 585.1–598.5 | 2.4 | 589.2 | 0.170 | 94.85 |  |
| short | write-struct | Kova | UW-T | 1040.4 | 1016.8–1052.1 | 0.5 | 1043.6 | 0.096 | 147.69 |  |
| quoted | count | csv-zero | L-Q- | 126.7 | 124.7–127.0 | 0.7 | 127.2 | 0.805 | 17.03 |  |
| quoted | count | Fast | L-Q- | 100.3 | 98.0–104.6 | 0.6 | 100.7 | 1.017 | 14.56 |  |
| quoted | count | zsv | U--- | 149.6 | 148.4–151.4 | 1.7 | 150.1 | 0.682 | 27.51 |  |
| quoted | count | zsv-fast | --P- | 43.4 | 43.1–44.1 | 1.7 | 43.6 | 2.346 | 6.00 |  |
| quoted | count | simd | UW-- | 157.1 | 156.1–157.4 | 2.3 | 157.6 | 0.650 | 27.24 |  |
| quoted | count | zero | LW-- | 123.9 | 122.8–125.0 | 2.3 | 124.5 | 0.823 | 20.32 |  |
| quoted | count | csv | UW-- | 124.1 | 119.7–127.4 | 2.4 | 124.5 | 0.822 | 22.87 |  |
| quoted | count | Sep | LW-D | 150.2 | 147.3–157.4 | 37.5 | 152.3 | 0.672 | 13.21 | 0.959 |
| quoted | count | Kova | UWQ- | 104.5 | 103.2–106.9 | 0.4 | 107.4 | 0.953 | 20.20 |  |
| quoted | count | Go | UWQ- | 281.6 | 277.1–283.1 | 6.6 | 282.8 | 0.362 | 49.41 |  |
| quoted | lengths | csv-zero | U-Q- | 223.8 | 223.8–233.7 | 0.7 | 224.6 | 0.456 | 30.34 |  |
| quoted | lengths | zsv | U--- | 171.0 | 170.9–174.5 | 1.7 | 171.7 | 0.596 | 30.05 |  |
| quoted | lengths | zsv-fast | --P- | 62.0 | 61.5–62.9 | 1.7 | 62.3 | 1.644 | 8.54 |  |
| quoted | lengths | simd | UW-- | 164.9 | 164.0–168.0 | 2.4 | 165.6 | 0.618 | 28.52 |  |
| quoted | lengths | zero | UW-- | 261.5 | 261.2–261.7 | 2.4 | 262.5 | 0.390 | 45.68 |  |
| quoted | lengths | csv | UW-- | 128.8 | 128.3–129.8 | 2.4 | 129.4 | 0.791 | 24.27 |  |
| quoted | lengths | Sep | UW-D | 628.1 | 626.5–646.4 | 37.3 | 631.8 | 0.162 | 92.88 | 0.174 |
| quoted | lengths | Kova | UWQ- | 119.9 | 119.9–120.2 | 0.4 | 120.8 | 0.848 | 23.75 |  |
| quoted | lengths | Go | UWQ- | 286.9 | 284.3–290.9 | 6.6 | 288.1 | 0.355 | 50.11 |  |
| quoted | filter | csv-zero | L-Q- | 163.3 | 161.3–166.7 | 0.7 | 163.9 | 0.625 | 22.26 |  |
| quoted | filter | zsv | U--- | 155.3 | 154.5–160.9 | 1.7 | 155.9 | 0.657 | 27.97 |  |
| quoted | filter | simd | UW-- | 157.1 | 155.7–162.8 | 2.4 | 157.7 | 0.649 | 27.58 |  |
| quoted | filter | zero | LW-- | 164.8 | 161.5–166.8 | 2.4 | 165.4 | 0.619 | 27.84 |  |
| quoted | filter | csv | UW-- | 128.8 | 125.3–154.4 | 2.3 | 129.3 | 0.792 | 23.32 |  |
| quoted | filter | Sep | LW-D | 307.0 | 304.7–312.7 | 37.8 | 309.5 | 0.331 | 38.37 | 0.389 |
| quoted | filter | Kova | UWQ- | 111.5 | 109.8–111.8 | 0.4 | 112.2 | 0.913 | 21.21 |  |
| quoted | filter | Go | UWQ- | 285.8 | 282.6–286.5 | 6.6 | 287.3 | 0.356 | 49.82 |  |
| quoted | struct | csv borrowed | UW-V | 257.1 | 252.3–264.7 | 2.4 | 257.9 | 0.397 | 39.08 |  |
| quoted | struct | csv bytes borrowed | UW-S | 280.7 | 279.5–282.2 | 2.3 | 281.6 | 0.364 | 46.36 |  |
| quoted | struct | csv bytes owned | UW-S | 351.7 | 349.2–362.5 | 2.3 | 352.9 | 0.290 | 55.30 |  |
| quoted | struct | csv owned | UW-V | 310.5 | 308.2–323.8 | 2.3 | 311.5 | 0.329 | 48.36 |  |
| quoted | struct | Kova owned | UWQT | 481.9 | 471.5–493.9 | 0.4 | 483.3 | 0.212 | 71.72 |  |
| quoted | write | csv-zero | U--- | 210.0 | 207.6–210.0 | 0.7 | 210.9 | 0.486 | 35.56 |  |
| quoted | write | zsv | U--- | 211.9 | 208.6–217.6 | 1.8 | 212.7 | 0.481 | 30.94 |  |
| quoted | write | simd | UW-- | 125.4 | 124.8–129.4 | 2.4 | 126.1 | 0.812 | 19.82 |  |
| quoted | write | csv | UW-- | 161.9 | 158.2–162.8 | 2.3 | 163.5 | 0.626 | 26.45 |  |
| quoted | write | Sep | UW-D | 1356.6 | 1351.6–1382.4 | 38.9 | 1363.8 | 0.075 | 151.75 | 0.077 |
| quoted | write | Kova | UW-- | 133.7 | 131.7–134.9 | 0.5 | 134.6 | 0.761 | 19.19 |  |
| quoted | write | Go | U--- | 400.9 | 400.2–404.2 | 2.0 | 402.6 | 0.254 | 69.54 |  |
| quoted | write-struct | csv | UW-- | 220.7 | 220.3–226.0 | 2.3 | 221.5 | 0.462 | 33.37 |  |
| quoted | write-struct | Kova | UW-T | 297.5 | 293.0–301.3 | 0.5 | 298.6 | 0.343 | 43.87 |  |
