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

Kova `09f517b066`, Ryzen 5 8600G, Fedora 43, Linux 7.2.13, CPU 5. Three passes through all applicable lanes per operation, medians by column, range = minimum–maximum CPU ms. All 145 combinations passed the output checks on every pass.

**Against the fastest peer:** 11 losses, 5 ties, 4 wins for Kova. Wall ms shows Kova / fastest peer by wall time. CPU ratio is Kova / peer; below 0.95 wins, above 1.05 loses, otherwise a tie, before rounding. The fastest peer can leave quotes intact or borrow text. The last column restricts ordinary reads to readers that unescape every field and check width (0 losses, 1 tie, 11 wins). Both comparisons exclude ReleaseFast and subtract Sep's measured startup for each metric.

| Input | Operation | Wall ms | Fastest CPU peer | CPU ratio | Kova | Against unescaping width-checkers |
|---|---|---|---|---:|---|---|
| cities | count | 73.0 / 60.1 zsv-fast | zsv-fast `--P-` | 1.21× | loss | simd 0.70× (win) |
| cities | lengths | 96.5 / 94.9 zsv-fast | zsv-fast `--P-` | 1.02× | tie | zero 0.93× (win) |
| cities | filter | 81.9 / 68.9 zsv-fast | zsv-fast `--P-` | 1.19× | loss | simd 0.72× (win) |
| cities | struct | 326.2 / 354.9 csv bytes | csv bytes `UW-S` | 0.92× | win |  |
| nfl | count | 53.6 / 48.5 zsv-fast | zsv-fast `--P-` | 1.02× | tie | simd 0.77× (win) |
| nfl | lengths | 70.9 / 71.3 simd | simd `UW--` | 0.98× | tie | simd 0.98× (tie) |
| nfl | filter | 53.6 / 51.3 zsv-fast | zsv-fast `--P-` | 1.04× | tie | simd 0.81× (win) |
| nfl | struct | 138.3 / 201.0 csv bytes | csv bytes `UW-S` | 0.69× | win |  |
| short | count | 120.4 / 104.7 zsv-fast | zsv-fast `--P-` | 1.15× | loss | simd 0.54× (win) |
| short | lengths | 190.4 / 194.1 zsv-fast | zsv-fast `--P-` | 0.98× | tie | zero 0.85× (win) |
| short | filter | 148.9 / 129.1 zsv-fast | zsv-fast `--P-` | 1.15× | loss | simd 0.62× (win) |
| short | struct | 1956.4 / 912.3 csv bytes borrowed | csv bytes borrowed `UW-S` | 2.15× | loss |  |
| short | write | 229.1 / 260.7 simd | simd `UW--` | 0.88× | win |  |
| short | write-struct | 1056.7 / 585.4 csv | csv `UW--` | 1.80× | loss |  |
| quoted | count | 114.3 / 43.8 zsv-fast | zsv-fast `--P-` | 2.53× | loss | csv 0.88× (win) |
| quoted | lengths | 120.8 / 61.9 zsv-fast | zsv-fast `--P-` | 1.95× | loss | csv 0.93× (win) |
| quoted | filter | 113.1 / 127.9 csv | csv `UW--` | 0.88× | win | csv 0.88× (win) |
| quoted | struct | 481.5 / 272.2 csv bytes borrowed | csv bytes borrowed `UW-S` | 1.77× | loss |  |
| quoted | write | 136.3 / 125.1 simd | simd `UW--` | 1.08× | loss |  |
| quoted | write-struct | 297.2 / 220.5 csv | csv `UW--` | 1.35× | loss |  |

**Different work:** Even among records a program can keep, short and quoted struct reads take Kova 1.65× and 1.39× Rust csv's CPU with `ByteRecord`, 1.62× and 1.55× with `StringRecord`. On quoted lengths Kova takes 1.95× raw zsv-fast's CPU but 0.93× Rust csv's; zsv-fast counts quotes as data.

**Startup and builds:** For Sep subtract median time on the header and one data row from median time on the full file, for the same operation. This removes startup, not necessarily later JIT work. Quoted count moves from 0.664 to 0.940 GB/s, versus Kova's 0.896 including startup. `Fast` is csv-zero ReleaseFast as in csv-race, not a contender under the ordinary build rules.

### Where Kova spends the time

`perf record -e cycles:u -F 4000` on a separate release build with `--internal-symbols`, one run per operation:

* `Scan.plain` accounts for 64% of cities count samples and 36% and 65% of cities and NFL filter samples. On short count, `read_row` itself and the plain scanner take 28% and 47%; Kova executes 25.39 vs raw zsv's 18.80 instructions/byte.
* On quoted count and lengths, 78% and 62% go to `Scan.indexed`, which checks quote placement and decodes doubled quotes. Quoted lengths cost 23.75 vs raw zsv's 8.54 instructions/byte. Quoted text writes spend 88% in `Output.encode`.
* For short and quoted struct reads the generated deserializer, `next_field` and `next_key_in` together take 54% and 46%. The short read costs 264.70 vs 190.61 instructions/byte for the owned Rust struct from a `ByteRecord`. On struct writes the generated serializer and its dispatch take 31% and 20%; `Output.encode` takes 11% and 23%. Kova checks header placement and text on each record.

### All readings by operation

For struct reads, `V` checks the whole Rust record, `S` only selected fields including numbers, `T` only the text Kova hands out, and `Kova numeric` checks no text. The borrowed Rust result cannot outlive the reused record. Sep's last column is the startup-adjusted estimate; all other columns include startup.

| Input | Operation | Lane | Checks | CPU ms | Range | RSS MiB | Wall ms | GB/s | Ins/B | Sep net GB/s |
|---|---|---|---|---:|---:|---:|---:|---:|---:|---:|
| cities | count | csv-zero | L-Q- | 172.9 | 168.2–176.1 | 0.7 | 174.9 | 0.699 | 15.13 |  |
| cities | count | Fast | L-Q- | 106.4 | 103.5–108.7 | 0.5 | 108.3 | 1.129 | 12.79 |  |
| cities | count | zsv | U--- | 107.2 | 106.0–107.5 | 1.7 | 107.7 | 1.136 | 14.20 |  |
| cities | count | zsv-fast | --P- | 59.8 | 58.5–59.8 | 1.7 | 60.1 | 2.035 | 6.76 |  |
| cities | count | simd | UW-- | 103.1 | 101.5–105.1 | 2.3 | 103.6 | 1.181 | 12.58 |  |
| cities | count | zero | LW-- | 86.9 | 86.2–89.2 | 2.3 | 87.3 | 1.401 | 10.70 |  |
| cities | count | csv | UW-- | 184.1 | 180.1–184.9 | 2.3 | 184.8 | 0.662 | 20.50 |  |
| cities | count | Sep | LW-D | 139.9 | 136.2–153.9 | 37.4 | 142.4 | 0.859 | 9.67 | 1.264 |
| cities | count | Kova | UWQ- | 72.6 | 70.5–73.2 | 0.4 | 73.0 | 1.674 | 8.54 |  |
| cities | count | Go | UWQ- | 371.1 | 368.5–382.8 | 7.0 | 372.8 | 0.328 | 47.88 |  |
| cities | lengths | csv-zero | U-Q- | 180.7 | 180.0–180.8 | 0.7 | 181.4 | 0.674 | 18.35 |  |
| cities | lengths | zsv | U--- | 145.0 | 144.5–148.8 | 1.7 | 145.6 | 0.840 | 18.13 |  |
| cities | lengths | zsv-fast | --P- | 94.4 | 93.2–94.5 | 1.8 | 94.9 | 1.289 | 10.70 |  |
| cities | lengths | simd | UW-- | 110.5 | 110.1–141.7 | 2.3 | 111.0 | 1.101 | 14.53 |  |
| cities | lengths | zero | UW-- | 102.8 | 100.9–105.6 | 2.3 | 103.2 | 1.185 | 14.24 |  |
| cities | lengths | csv | UW-- | 193.8 | 190.9–198.2 | 2.3 | 194.5 | 0.629 | 22.61 |  |
| cities | lengths | Sep | UW-D | 167.1 | 162.6–168.4 | 37.2 | 170.2 | 0.718 | 15.23 | 0.971 |
| cities | lengths | Kova | UWQ- | 95.8 | 95.3–98.1 | 0.4 | 96.5 | 1.267 | 13.92 |  |
| cities | lengths | Go | UWQ- | 374.9 | 370.1–376.0 | 6.9 | 376.6 | 0.325 | 48.76 |  |
| cities | filter | csv-zero | L-Q- | 181.4 | 181.2–181.5 | 0.7 | 182.2 | 0.671 | 16.97 |  |
| cities | filter | zsv | U--- | 114.9 | 114.5–116.1 | 1.8 | 115.5 | 1.059 | 15.07 |  |
| cities | filter | zsv-fast | --P- | 68.5 | 67.5–78.6 | 1.7 | 68.9 | 1.775 | 7.64 |  |
| cities | filter | simd | UW-- | 112.7 | 110.2–112.8 | 2.3 | 113.2 | 1.080 | 13.31 |  |
| cities | filter | zero | LW-- | 93.8 | 93.6–94.0 | 2.4 | 94.3 | 1.297 | 11.71 |  |
| cities | filter | csv | UW-- | 194.8 | 185.3–196.1 | 2.3 | 195.5 | 0.625 | 21.36 |  |
| cities | filter | Sep | LW-D | 141.4 | 138.2–143.9 | 37.7 | 143.5 | 0.852 | 11.33 | 1.221 |
| cities | filter | Kova | UWQ- | 81.4 | 79.0–83.4 | 0.4 | 81.9 | 1.494 | 10.19 |  |
| cities | filter | Go | UWQ- | 377.5 | 375.9–380.9 | 6.6 | 379.3 | 0.322 | 48.84 |  |
| cities | struct | csv | UW-V | 364.9 | 362.6–369.6 | 2.3 | 366.2 | 0.334 | 42.29 |  |
| cities | struct | csv bytes | UW-S | 353.7 | 353.5–355.6 | 2.3 | 354.9 | 0.345 | 41.75 |  |
| cities | struct | Kova numeric | UWQ- | 324.9 | 323.9–390.1 | 0.4 | 326.2 | 0.375 | 38.29 |  |
| nfl | count | csv-zero | L-Q- | 123.4 | 121.9–123.8 | 0.7 | 123.9 | 1.057 | 10.28 |  |
| nfl | count | Fast | L-Q- | 78.9 | 78.6–79.3 | 0.5 | 79.3 | 1.653 | 8.66 |  |
| nfl | count | zsv | U--- | 120.9 | 119.1–121.0 | 1.8 | 121.5 | 1.079 | 15.23 |  |
| nfl | count | zsv-fast | --P- | 48.2 | 47.9–48.4 | 1.7 | 48.5 | 2.703 | 4.62 |  |
| nfl | count | simd | UW-- | 63.8 | 63.3–64.3 | 2.3 | 64.1 | 2.044 | 6.93 |  |
| nfl | count | zero | LW-- | 54.9 | 54.9–55.6 | 2.3 | 55.2 | 2.372 | 5.58 |  |
| nfl | count | csv | UW-- | 133.2 | 133.1–135.1 | 2.4 | 133.8 | 0.979 | 15.93 |  |
| nfl | count | Sep | LW-D | 108.5 | 107.0–114.3 | 37.4 | 110.6 | 1.184 | 5.62 | 1.949 |
| nfl | count | Kova | UWQ- | 49.2 | 48.6–53.2 | 0.4 | 53.6 | 2.443 | 4.98 |  |
| nfl | count | Go | UWQ- | 243.5 | 241.8–249.2 | 7.1 | 244.8 | 0.535 | 30.20 |  |
| nfl | lengths | csv-zero | U-Q- | 132.6 | 131.0–133.5 | 0.7 | 133.2 | 0.983 | 12.38 |  |
| nfl | lengths | zsv | U--- | 149.4 | 149.2–150.3 | 1.7 | 150.0 | 0.873 | 17.71 |  |
| nfl | lengths | zsv-fast | --P- | 74.0 | 73.9–75.5 | 1.8 | 74.3 | 1.763 | 7.10 |  |
| nfl | lengths | simd | UW-- | 70.9 | 70.5–71.5 | 2.3 | 71.3 | 1.839 | 8.09 |  |
| nfl | lengths | zero | UW-- | 75.2 | 75.0–76.5 | 2.3 | 75.5 | 1.734 | 7.81 |  |
| nfl | lengths | csv | UW-- | 140.0 | 137.9–145.7 | 2.3 | 140.5 | 0.932 | 17.15 |  |
| nfl | lengths | Sep | UW-D | 132.9 | 130.0–133.2 | 37.5 | 135.4 | 0.967 | 9.72 | 1.424 |
| nfl | lengths | Kova | UWQ- | 69.8 | 68.4–70.5 | 0.4 | 70.9 | 1.848 | 8.44 |  |
| nfl | lengths | Go | UWQ- | 248.6 | 242.3–254.2 | 7.1 | 249.9 | 0.524 | 30.64 |  |
| nfl | filter | csv-zero | L-Q- | 127.2 | 126.8–127.2 | 0.7 | 127.7 | 1.026 | 10.86 |  |
| nfl | filter | zsv | U--- | 124.3 | 124.1–124.8 | 1.7 | 124.8 | 1.050 | 15.41 |  |
| nfl | filter | zsv-fast | --P- | 51.0 | 50.5–52.0 | 1.7 | 51.3 | 2.555 | 4.80 |  |
| nfl | filter | simd | UW-- | 65.5 | 65.4–66.5 | 2.3 | 65.8 | 1.991 | 7.05 |  |
| nfl | filter | zero | LW-- | 55.6 | 55.4–58.0 | 2.3 | 55.9 | 2.345 | 5.81 |  |
| nfl | filter | csv | UW-- | 134.8 | 133.8–137.3 | 2.3 | 135.3 | 0.968 | 16.11 |  |
| nfl | filter | Sep | LW-D | 109.9 | 108.9–110.8 | 37.5 | 112.4 | 1.165 | 6.54 | 1.919 |
| nfl | filter | Kova | UWQ- | 53.1 | 52.6–55.3 | 0.4 | 53.6 | 2.443 | 5.36 |  |
| nfl | filter | Go | UWQ- | 244.0 | 244.0–249.6 | 7.0 | 245.2 | 0.534 | 30.21 |  |
| nfl | struct | csv | UW-V | 212.7 | 210.3–217.9 | 2.4 | 213.5 | 0.614 | 25.64 |  |
| nfl | struct | csv bytes | UW-S | 200.3 | 198.5–203.0 | 2.3 | 201.0 | 0.652 | 24.15 |  |
| nfl | struct | Kova numeric | UWQ- | 137.8 | 137.5–138.7 | 0.4 | 138.3 | 0.947 | 15.47 |  |
| short | count | csv-zero | L-Q- | 424.2 | 424.2–426.8 | 0.7 | 425.5 | 0.235 | 45.38 |  |
| short | count | Fast | L-Q- | 215.6 | 214.4–218.4 | 0.5 | 216.3 | 0.462 | 38.98 |  |
| short | count | zsv | U--- | 201.4 | 200.1–202.0 | 1.8 | 202.2 | 0.495 | 39.31 |  |
| short | count | zsv-fast | --P- | 104.2 | 103.7–105.0 | 1.7 | 104.7 | 0.956 | 18.80 |  |
| short | count | simd | UW-- | 220.4 | 219.6–220.5 | 2.3 | 221.2 | 0.452 | 41.13 |  |
| short | count | zero | LW-- | 185.4 | 179.0–186.6 | 2.3 | 186.0 | 0.538 | 34.65 |  |
| short | count | csv | UW-- | 259.9 | 257.9–265.0 | 2.3 | 260.9 | 0.383 | 48.17 |  |
| short | count | Sep | LW-D | 227.1 | 225.3–229.0 | 37.6 | 230.0 | 0.435 | 22.73 | 0.542 |
| short | count | Kova | UWQ- | 119.8 | 119.7–123.3 | 0.4 | 120.4 | 0.831 | 25.39 |  |
| short | count | Go | UWQ- | 774.9 | 766.1–775.9 | 6.7 | 777.9 | 0.129 | 149.65 |  |
| short | lengths | csv-zero | U-Q- | 461.0 | 460.7–464.0 | 0.7 | 462.6 | 0.216 | 55.94 |  |
| short | lengths | zsv | U--- | 302.7 | 302.6–304.4 | 1.7 | 303.7 | 0.329 | 52.35 |  |
| short | lengths | zsv-fast | --P- | 193.4 | 192.7–193.8 | 1.8 | 194.1 | 0.515 | 31.84 |  |
| short | lengths | simd | UW-- | 248.7 | 243.6–248.8 | 2.3 | 249.5 | 0.401 | 47.69 |  |
| short | lengths | zero | UW-- | 223.6 | 219.9–226.3 | 2.4 | 224.4 | 0.446 | 45.25 |  |
| short | lengths | csv | UW-- | 278.3 | 276.6–283.3 | 2.3 | 279.2 | 0.358 | 55.37 |  |
| short | lengths | Sep | UW-D | 287.8 | 286.3–290.5 | 37.3 | 290.8 | 0.344 | 41.02 | 0.406 |
| short | lengths | Kova | UWQ- | 189.7 | 187.5–190.2 | 0.4 | 190.4 | 0.525 | 43.07 |  |
| short | lengths | Go | UWQ- | 783.8 | 782.4–796.4 | 6.7 | 786.8 | 0.127 | 153.15 |  |
| short | filter | csv-zero | L-Q- | 464.0 | 460.3–464.6 | 0.7 | 465.5 | 0.215 | 52.38 |  |
| short | filter | zsv | U--- | 220.4 | 218.9–221.4 | 1.8 | 221.2 | 0.452 | 42.55 |  |
| short | filter | zsv-fast | --P- | 128.6 | 128.2–128.6 | 1.7 | 129.1 | 0.775 | 22.04 |  |
| short | filter | simd | UW-- | 239.1 | 238.4–246.7 | 2.4 | 239.9 | 0.417 | 43.77 |  |
| short | filter | zero | LW-- | 197.3 | 196.3–198.4 | 2.3 | 198.0 | 0.505 | 38.25 |  |
| short | filter | csv | UW-- | 275.9 | 273.6–283.4 | 2.3 | 276.9 | 0.361 | 51.37 |  |
| short | filter | Sep | LW-D | 230.9 | 230.5–235.2 | 37.6 | 233.8 | 0.428 | 29.42 | 0.528 |
| short | filter | Kova | UWQ- | 148.1 | 147.7–149.4 | 0.4 | 148.9 | 0.672 | 31.71 |  |
| short | filter | Go | UWQ- | 789.6 | 785.3–790.4 | 6.6 | 792.5 | 0.126 | 152.76 |  |
| short | struct | csv borrowed | UW-V | 940.4 | 937.5–1104.1 | 2.4 | 943.2 | 0.106 | 128.33 |  |
| short | struct | csv bytes borrowed | UW-S | 909.4 | 899.4–1011.3 | 2.3 | 912.3 | 0.110 | 144.29 |  |
| short | struct | csv bytes owned | UW-S | 1185.5 | 1176.2–1189.9 | 2.3 | 1188.9 | 0.084 | 190.61 |  |
| short | struct | csv owned | UW-V | 1203.9 | 1195.9–1371.1 | 2.3 | 1207.5 | 0.083 | 176.41 |  |
| short | struct | Kova owned | UWQT | 1950.7 | 1857.7–1962.9 | 0.4 | 1956.4 | 0.051 | 264.70 |  |
| short | write | csv-zero | U--- | 359.6 | 358.2–361.5 | 0.7 | 360.9 | 0.277 | 69.68 |  |
| short | write | zsv | U--- | 470.1 | 457.8–473.3 | 1.8 | 471.7 | 0.212 | 63.76 |  |
| short | write | simd | UW-- | 259.8 | 259.7–268.3 | 2.3 | 260.7 | 0.384 | 40.09 |  |
| short | write | csv | UW-- | 271.6 | 266.3–278.0 | 2.3 | 272.6 | 0.367 | 46.67 |  |
| short | write | Sep | UW-D | 2367.4 | 2356.9–2367.5 | 39.3 | 2376.9 | 0.042 | 311.26 | 0.043 |
| short | write | Kova | UW-- | 228.0 | 227.0–237.7 | 0.5 | 229.1 | 0.437 | 39.33 |  |
| short | write | Go | U--- | 548.0 | 542.9–553.0 | 2.0 | 550.0 | 0.182 | 100.45 |  |
| short | write-struct | csv | UW-- | 583.7 | 581.3–588.7 | 2.3 | 585.4 | 0.171 | 94.85 |  |
| short | write-struct | Kova | UW-T | 1053.4 | 1050.5–1053.5 | 0.5 | 1056.7 | 0.095 | 147.85 |  |
| quoted | count | csv-zero | L-Q- | 125.3 | 124.8–130.8 | 0.7 | 125.8 | 0.814 | 17.03 |  |
| quoted | count | Fast | L-Q- | 101.1 | 99.4–105.5 | 0.5 | 101.5 | 1.009 | 14.56 |  |
| quoted | count | zsv | U--- | 151.2 | 149.5–161.3 | 1.7 | 151.7 | 0.675 | 27.51 |  |
| quoted | count | zsv-fast | --P- | 43.6 | 42.6–45.7 | 1.7 | 43.8 | 2.338 | 6.00 |  |
| quoted | count | simd | UW-- | 154.8 | 154.3–159.9 | 2.3 | 155.3 | 0.659 | 27.24 |  |
| quoted | count | zero | LW-- | 126.3 | 126.0–127.8 | 2.3 | 126.8 | 0.807 | 20.32 |  |
| quoted | count | csv | UW-- | 125.7 | 120.2–126.2 | 2.3 | 126.2 | 0.811 | 22.87 |  |
| quoted | count | Sep | LW-D | 152.0 | 150.5–159.1 | 37.6 | 154.2 | 0.664 | 13.21 | 0.940 |
| quoted | count | Kova | UWQ- | 110.5 | 108.2–119.7 | 0.4 | 114.3 | 0.896 | 20.20 |  |
| quoted | count | Go | UWQ- | 286.7 | 285.1–289.3 | 6.6 | 287.9 | 0.356 | 49.48 |  |
| quoted | lengths | csv-zero | U-Q- | 224.9 | 223.2–225.5 | 0.7 | 225.7 | 0.454 | 30.34 |  |
| quoted | lengths | zsv | U--- | 171.1 | 169.5–175.1 | 1.7 | 171.7 | 0.596 | 30.05 |  |
| quoted | lengths | zsv-fast | --P- | 61.6 | 61.0–63.0 | 1.7 | 61.9 | 1.654 | 8.54 |  |
| quoted | lengths | simd | UW-- | 161.6 | 161.0–163.6 | 2.3 | 162.2 | 0.631 | 28.52 |  |
| quoted | lengths | zero | UW-- | 267.1 | 264.8–268.3 | 2.4 | 268.1 | 0.382 | 45.68 |  |
| quoted | lengths | csv | UW-- | 128.8 | 126.9–129.9 | 2.3 | 129.2 | 0.792 | 24.27 |  |
| quoted | lengths | Sep | UW-D | 626.5 | 622.3–658.7 | 37.3 | 630.6 | 0.162 | 92.88 | 0.174 |
| quoted | lengths | Kova | UWQ- | 120.1 | 118.6–121.8 | 0.4 | 120.8 | 0.847 | 23.75 |  |
| quoted | lengths | Go | UWQ- | 288.2 | 283.7–288.3 | 6.6 | 289.7 | 0.354 | 50.24 |  |
| quoted | filter | csv-zero | L-Q- | 162.5 | 162.4–163.2 | 0.7 | 163.1 | 0.628 | 22.26 |  |
| quoted | filter | zsv | U--- | 151.6 | 150.4–154.7 | 1.8 | 152.1 | 0.673 | 27.97 |  |
| quoted | filter | simd | UW-- | 156.7 | 155.5–156.8 | 2.3 | 157.3 | 0.651 | 27.58 |  |
| quoted | filter | zero | LW-- | 163.9 | 163.2–164.3 | 2.4 | 164.5 | 0.623 | 27.84 |  |
| quoted | filter | csv | UW-- | 127.4 | 123.8–127.6 | 2.4 | 127.9 | 0.801 | 23.32 |  |
| quoted | filter | Sep | LW-D | 317.9 | 309.3–318.5 | 37.7 | 320.5 | 0.319 | 38.37 | 0.368 |
| quoted | filter | Kova | UWQ- | 112.5 | 107.7–113.0 | 0.4 | 113.1 | 0.905 | 21.21 |  |
| quoted | filter | Go | UWQ- | 285.7 | 284.1–286.4 | 6.7 | 286.9 | 0.357 | 49.92 |  |
| quoted | struct | csv borrowed | UW-V | 271.4 | 263.8–277.2 | 2.3 | 272.3 | 0.376 | 39.08 |  |
| quoted | struct | csv bytes borrowed | UW-S | 271.2 | 264.7–271.6 | 2.3 | 272.2 | 0.376 | 46.36 |  |
| quoted | struct | csv bytes owned | UW-S | 345.7 | 340.7–347.7 | 2.3 | 346.7 | 0.295 | 55.30 |  |
| quoted | struct | csv owned | UW-V | 310.6 | 308.6–318.8 | 2.3 | 311.5 | 0.329 | 48.36 |  |
| quoted | struct | Kova owned | UWQT | 480.1 | 476.1–480.2 | 0.4 | 481.5 | 0.213 | 71.72 |  |
| quoted | write | csv-zero | U--- | 211.1 | 207.5–212.7 | 0.7 | 211.9 | 0.483 | 35.56 |  |
| quoted | write | zsv | U--- | 211.5 | 210.9–217.5 | 1.7 | 212.4 | 0.482 | 30.94 |  |
| quoted | write | simd | UW-- | 124.5 | 122.5–129.7 | 2.3 | 125.1 | 0.818 | 19.82 |  |
| quoted | write | csv | UW-- | 161.6 | 160.7–164.3 | 2.4 | 162.3 | 0.631 | 26.45 |  |
| quoted | write | Sep | UW-D | 1380.4 | 1350.2–1424.5 | 38.9 | 1387.0 | 0.074 | 151.75 | 0.076 |
| quoted | write | Kova | UW-- | 134.5 | 130.4–135.6 | 0.5 | 136.3 | 0.751 | 19.22 |  |
| quoted | write | Go | U--- | 402.2 | 400.0–407.5 | 2.0 | 403.8 | 0.254 | 69.54 |  |
| quoted | write-struct | csv | UW-- | 219.6 | 219.5–233.5 | 2.4 | 220.5 | 0.464 | 33.37 |  |
| quoted | write-struct | Kova | UW-T | 296.2 | 294.3–296.3 | 0.5 | 297.2 | 0.345 | 43.90 |  |
