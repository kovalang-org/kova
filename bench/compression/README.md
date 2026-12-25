# Compression

One codec on one input, after `python3 bench/compression/bench.py setup` (once; the first `run` also does what it needs of it):

```sh
python3 bench/compression/bench.py run --codec 'libdeflate(-base)?' --input dickens --task decode
python3 bench/compression/bench.py run --kova "$KOVA" --codec 'kova|.*-base|zlib' --input dickens --task decode
```

A measured row is saved and not measured again, so the second command times Kova alone and prints it beside the others. For how fast its decoder is, read the raw deflate rows; gzip's [flatter it](#crc-32). The driver by itself, for `perf record` or a debugger, with 20 calls on one file and the output of one more in `out/0`:

```sh
cache=~/.cache/kova-compression
mkdir -p out
$cache/drivers/libdeflate-base decode fresh 0 20 out $cache/streams/zlib-6/dickens/0
```

This benchmark says how far Kova's codecs are from the fastest C and Rust ones, for each input and each kind of input. Nothing else runs it. [What it says so far](#results) is below, and [RESULTS.md](RESULTS.md) has the tables by input.

## Run

It needs x86-64 Linux with `perf` (`kernel.perf_event_paranoid` of 2 or less), Python 3.11+, GCC, CMake, make, Cargo, and 3 GB of disk; or [an arm64 Mac](#on-a-mac). All it fetches and builds goes to `~/.cache/kova-compression`, or `$KOVA_COMPRESSION_CACHE`; delete that directory to start afresh. Every download is pinned by SHA-256.

- `bench.py setup` builds the codecs, prepares the inputs and makes the compressed streams: about ten minutes.
- `bench.py run` measures the rows that aren't saved yet and prints the tables. `--codec`, `--input`, `--kind`, `--task`, `--mode`, `--format`, `--level` and `--stream` choose rows, each by a regular expression that matches the whole name. `--again` measures saved rows anew, for one that looks wrong.
- `bench.py table` prints the tables from the saved rows, with the same choices. The last one, with instructions, branch misses, MB/s and memory, is of one kind: Silesia, or the one `--kind` names.
- `--kova PATH` builds [Kova's driver](kova/src/main.kova) with that compiler, `--release`, and adds its rows. They are measured again whenever the program differs. `--name` keeps the rows of two compilers apart, as `--name kova-before`.

On a [shared host](../README.md#run), measure through `heavy.sh`, whose `measure` class ends a command after 10 minutes; `--minutes` stops before that with status 75, and the same command then goes on:

```sh
until tools/heavy.sh measure -- python3 bench/compression/bench.py run --minutes 8; do [ $? = 75 ] || break; done
```

## Codecs

| Codec | Version | Baseline build (`-base`) |
|---|---|---|
| [libdeflate](https://github.com/ebiggers/libdeflate) | 1.27 | linked with its processor check replaced by one that reports SSE2 alone |
| [ISA-L](https://github.com/intel/isa-l) | 2.32.1, assembled by NASM 3.02 | `arch=noarch`, its portable C: its assembly starts at SSE4 |
| [zlib-ng](https://github.com/zlib-ng/zlib-ng) | 2.3.3 | `WITH_RUNTIME_CPU_DETECTION=OFF` |
| [zlib-rs](https://github.com/trifectatechfoundation/zlib-rs) | 0.6.10, through its C interface | without its `std` feature, which is what asks the processor |
| [zlib](https://github.com/madler/zlib) | 1.3.1 | has one build, for the baseline |
| [libzstd](https://github.com/facebook/zstd) | 1.5.7 | `DYNAMIC_BMI2=0`, which also leaves out its assembly |

`bench.py` pins their commits. All are built by GCC at `-O3`, and zlib-rs by Cargo with `lto` and one codegen unit, for plain x86-64: no `-march`, no profile. The baseline is the codec's own code: the C library they all call copies with AVX-512 here, in either build, and Kova has its own copy. As shipped, all but zlib pick newer instructions when they run. Kova has one build, for the baseline processor too, and it is in both sets of tables.

### CRC-32

Kova's CRC-32 isn't held to the baseline: `std::checksum` uses the processor's carry-less multiply when it has one. The `-base` builds don't, and libdeflate's, ISA-L's and zlib-rs's then compute it far more slowly: it is 31% of libdeflate-base's time on `dickens`. So the gzip tables at the baseline CPU flatter Kova, and must not be read as a comparison of decoders.

- **Raw deflate decides who has the fastest decoder.** It is the same streams without gzip's header and checksum.
- **gzip says what a user gets**, best read as shipped against shipped.

[Rattle's zlib example](https://github.com/anthropics/rattle/tree/main/rattle/examples/zlib) isn't here: its compiler has no released build, and making it takes four to six hours on 12 cores with 32 GiB of memory, by its own README.

## Inputs

| Kind | Inputs |
|---|---|
| `silesia` | the 12 files of the [Silesia corpus](https://sun.aei.polsl.pl/~sdeor/index.php?page=silesia) |
| `logs` | the first 32 MiB, to a whole line, of a web server's log (`access`, NASA, July 1995) and of an SSH server's (`sshd`, [Loghub](https://github.com/logpai/loghub), its `\r` removed), and an hour of GitHub's events as JSON lines (`events`, [GH Archive](https://www.gharchive.org), 26 MB) |
| `incompressible` | 16 MiB of a hash's output (`noise`) and of a zip file (`zipped`) |
| `bodies 1k`, `10k`, `100k` | 256, 64 and 16 pieces of that size, spread over the events (`json-1k`) and over the pages of Python's documentation (`html-1k`) |
| `empty` | no bytes |

A set of bodies counts as one input whose pieces are coded in turn. One small body coded again and again would teach the branch predictor its bits.

Every gzip decoder gets the same streams, from four encoders: zlib at 1 and 6, ISA-L at 1, libdeflate at 12. The raw deflate streams are those without their first 10 and last 8 bytes. Every zstd decoder gets libzstd's at 1, 3, 9 and 19. gzip and zstd streams have their format's checksum, which every decoder here verifies.

## Method

Each library has a small [driver](drivers/driver.c) with the same arguments, and Kova's takes them too. It does a number of rounds, each coding every file of the input once, on one thread:

- `fresh`: whole data in memory, with a new context and a new output buffer for each call, as `gzip::decompress` works. Raw deflate doesn't state its decoded size, and the C codecs are told it; `raw_deflate::decompress` takes no such hint, and grows its result.
- `reused`: the same with one context and buffer for all calls, for bodies.
- `stream`: a new context for each file, read 16 KiB at a time and decoded into a buffer of 64 KiB, as `gzip::Reader` works. libdeflate can't. Of the encoders only Kova's `gzip::Writer` and `zstd::Writer` are measured so.
- `lines`: Kova only, on the logs: `std::BufferedReader` over `gzip::Reader`. It does more than the others in its table, which find no lines.

After its rounds a driver does one more and writes the results, and `bench.py` compares them with the original, an encoder's after decoding them with zlib or libzstd. So every run is checked. A row is a run of n rounds less a run of none, divided by n: the start of the process, reading the inputs, the first touch of memory and the check are in both and drop out. n is large enough for a tenth of a second.

`cycles:u`, `instructions:u` and `branch-misses:u` come from `perf stat`, and are the lowest of three runs, or of fewer when they take over five seconds. MB/s (10^6 bytes of plain data) is from user and system CPU time, so unlike the cycles it has the kernel's work in it, such as giving pages to a new output buffer. Peak RSS is the whole process's: the input and output when whole, and little but the context when streaming.

Judge by cycles. They hardly depend on the clock, but do on what else uses the caches and memory, so the tables give the load average. A kind's figure is the geometric mean over its inputs and streams; the size of an encoder's output is the total over the kind's inputs.

ISA-L doesn't always write the same bytes: which matches it finds depends on what the memory it is given held before. Its sizes can differ by a little from run to run.

## Kova's formats

Kova's rows are the decoding of gzip and raw deflate, the encoding of gzip, and, as codec `kova-zstd`, both of zstd; what it encodes has the levels `fast` and `balanced`.

## On a Mac

The same commands work on arm64 macOS, with Xcode's command line tools (their `gcc` is Clang), Python 3.11+, CMake and Cargo. One command does it all (the x86-64 table, with twice as many rows, took about three hours):

```sh
python3 bench/compression/bench.py run --mode 'fresh|stream' > arm64.md
```

There the codecs have one row each, as shipped: every arm64 Mac has the instructions they look for. ISA-L's arm64 assembly is used; its makefile has to be told the processor, whose name on a Mac it doesn't know. The compressed streams are the same bytes as on x86-64, but for the byte of zlib's header that names the system.

There is no `perf`, so the counts are the kernel's own for the process: they include the kernel's work for it, which is most of a small body's row in `stream`, and there are no branch misses.

[An Apple M4 Pro's table](#on-arm64) is below. arm64 Linux hasn't been tried at all.

## Results

These are of x86-64; [arm64's](#on-arm64) are at the end. An AMD Ryzen 5 8600G (Zen 4), Fedora 43, GCC 15.3.1, Rust 1.98, on 25 December 2026, with other work on the machine: the load average was 1.3 to 17.5 on 12 threads. Kova's rows are of the compiler and `std` at commit efa943092, measured last, under a load of 2.4 to 18.8, half of them under 10 or more. Those of `Small`, which came later that day, are of commit 2a9a6ad5c. [RESULTS.md](RESULTS.md) has the output of `bench.py table --mode 'fresh|stream|lines'` with all of Kova's rows from there, measured under more load: what hadn't changed since took up to 2% more cycles than here. Of 125 decoding rows of the C and Rust codecs measured a second time, half came within 0.3% of the first count of cycles and nine in ten within 2.1%. Only `noise`, whole, moved much, by up to 39%: it is a copy of 16 MiB, as fast as the memory that other programs are using too. The gzip rows of the C and Rust codecs and all of libzstd's are from drivers built before those could decode raw deflate, with the same libraries; 11 of them measured again with the present drivers came within 1.5%, and `noise` within 5%.

**What changed on that day**, in cycles per byte: Kova in the morning, before a round of work on `std` and on the compiler's optimiser, and at efa943092, beside libdeflate as shipped. Take differences of a few percent as noise.

| Ryzen 5 8600G | bodies 1k | bodies 10k | bodies 100k | silesia | logs |
|---|---|---|---|---|---|
| Decoding raw deflate, whole | 12.1 → 10.5 | 4.69 → 4.18 | 2.79 → 2.68 | 4.60 → 4.37 | 1.81 → 1.75 |
| libdeflate | 9.12 | 3.33 | 1.99 | 3.71 | 1.45 |
| gzip, `Fast` | 60.0 → 37.6 | 15.6 → 13.4 | 10.6 → 9.42 | 18.2 → 15.7 | 7.81 → 6.78 |
| libdeflate 1 | 37.3 | 11.9 | 9.18 | 15.1 | 6.87 |
| gzip, `Balanced` | 76.7 → 65.6 | 24.9 → 22.7 | 20.8 → 19.5 | 40.0 → 32.9 | 17.5 → 16.0 |
| libdeflate 6 | 51.3 | 21.8 | 18.9 | 31.7 | 15.7 |

| Apple M4 Pro | bodies 1k | bodies 10k | bodies 100k | silesia | logs |
|---|---|---|---|---|---|
| Decoding raw deflate, whole | 9.10 → 7.45 | 3.01 → 2.66 | 1.73 → 1.64 | 3.15 → 3.00 | 1.15 → 1.10 |
| libdeflate | 7.72 | 2.04 | 1.26 | 2.62 | 0.856 |
| gzip, `Fast` | 36.9 → 24.5 | 9.58 → 8.47 | 7.19 → 6.67 | 12.6 → 11.8 | 5.42 → 5.08 |
| libdeflate 1 | 37.2 | 9.10 | 6.71 | 12.1 | 4.68 |
| gzip, `Balanced` | 43.1 → 37.0 | 14.9 → 14.1 | 13.1 → 12.4 | 26.8 → 22.8 | 10.5 → 9.98 |
| libdeflate 6 | 51.5 | 15.8 | 13.6 | 25.4 | 10.8 |

The sizes on Silesia went from 35.1% to 34.9% at `Fast` (libdeflate 1: 34.7%) and from 32.1% to 31.9% at `Balanced` (libdeflate 6: 31.9%).

In the tables below the first of each pair is at the baseline CPU and the second as shipped, in cycles per byte; Kova and zlib have one build. The fewest of each are bold.

**Decoding raw deflate**, whole data, which compares the decoders alone:

| Kind | Kova | libdeflate | ISA-L | zlib-ng | zlib-rs | zlib |
|---|---|---|---|---|---|---|
| silesia | 4.37 | **3.93**, **3.71** | 8.02, 4.24 | 5.37, 4.88 | 5.68, 4.72 | 8.26 |
| logs | 1.75 | **1.57**, **1.45** | 2.97, 1.72 | 2.22, 1.91 | 2.47, 1.84 | 3.38 |
| incompressible | 1.57 | 1.30, 1.40 | 1.52, 1.19 | 1.20, 1.16 | **1.15**, **1.13** | 1.28 |
| bodies 1k | 10.5 | **9.28**, **9.12** | 13.9, 11.5 | 14.1, 13.5 | 16.5, 16.7 | 16.3 |
| bodies 10k | 4.18 | **3.29**, **3.33** | 7.12, 4.19 | 4.83, 4.42 | 5.61, 4.69 | 7.14 |
| bodies 100k | 2.68 | **2.11**, **1.99** | 4.52, 2.52 | 3.22, 2.81 | 3.71, 2.80 | 5.12 |

**Decoding raw deflate as a stream:**

| Kind | Kova | ISA-L | zlib-ng | zlib-rs | zlib |
|---|---|---|---|---|---|
| silesia | **4.53** | 7.99, **4.30** | 5.89, 5.36 | 6.30, 5.25 | 8.85 |
| logs | **1.69** | 2.73, **1.61** | 2.19, 1.85 | 2.44, 1.79 | 3.41 |
| incompressible | 1.28 | 1.56, 1.33 | **0.98**, **0.99** | 0.99, 1.00 | 1.05 |
| bodies 1k | 14.2 | 15.4, **11.8** | **14.2**, 13.7 | 16.6, 15.9 | 16.9 |
| bodies 10k | **4.73** | 7.15, **4.27** | 4.95, 4.54 | 5.69, 4.76 | 7.29 |
| bodies 100k | **2.83** | 4.68, **2.71** | 3.40, 2.98 | 3.86, 2.92 | 5.37 |

- **libdeflate is the codec to beat at whole data**, at the baseline CPU and as shipped. Kova takes 1.18 times its cycles as shipped on Silesia, 1.21 on logs, and 1.16, 1.26 and 1.35 on bodies of 1, 10 and 100 KiB; of its baseline build's, 1.11 on Silesia and logs and 1.14 to 1.27 on bodies. At the baseline CPU Kova comes second but for incompressible data: it takes 19% fewer than zlib-ng on Silesia, 21% on logs and 13 to 26% on bodies.
- **As a stream at the baseline CPU, Kova is the fastest on Silesia, logs and bodies from 10 KiB**, with 23%, 23% and 4 to 17% fewer cycles than zlib-ng, and level with it on bodies of 1 KiB. As shipped ISA-L is the fastest on all of those, with Kova at 1.05 on Silesia and logs and 1.20, 1.11 and 1.04 on bodies of 1, 10 and 100 KiB.
- Incompressible data is copied, more than decoded, and the codecs that copy it best are close together. Kova takes 1.36 times the fewest cycles whole and 1.30 times as a stream, where it copies stored blocks once more than it has to.
- Newer instructions do little for libdeflate's decoder itself, 6% on Silesia. Nearly all they save it on gzip is the checksum's.
- An empty input shows the cost of a call. Three of the four streams hold it as a block of fixed codes, whose tables Kova builds in full: 1,850 cycles, against libdeflate's 4,800, ISA-L's 1,500 and zlib's and zlib-ng's 210 to 230, which have them ready. The fourth holds a stored block: 340 for Kova, 730 for libdeflate, 150 for ISA-L. As a stream Kova takes 2,800 to 3,100 more.

**Decoding gzip**, whole data. Here Kova has a fast CRC-32 at the baseline CPU, and libdeflate, ISA-L and zlib-rs don't, so **the first of each pair flatters Kova and says nothing of its decoder** ([why](#crc-32)). Compare it with the second:

| Kind | Kova | libdeflate | ISA-L | zlib-ng | zlib-rs | zlib |
|---|---|---|---|---|---|---|
| silesia | **4.65** | 5.86, **3.80** | 16.5, 4.34 | 5.80, 4.97 | 6.68, 4.96 | 9.03 |
| logs | **1.93** | 3.40, **1.54** | 11.2, 1.83 | 2.70, 2.00 | 3.47, 2.09 | 4.13 |
| incompressible | **2.04** | 3.91, **1.35** | 12.2, 1.47 | 2.21, 1.40 | 2.98, 1.80 | 2.81 |
| bodies 1k | **11.1** | **11.1**, **9.25** | 21.9, 11.7 | 15.0, 13.7 | 18.1, 16.5 | 17.4 |
| bodies 10k | **4.39** | 5.08, **3.41** | 15.1, 4.24 | 5.37, 4.48 | 6.56, 4.89 | 7.86 |
| bodies 100k | **2.83** | 3.88, **2.06** | 12.6, 2.56 | 3.70, 2.85 | 4.62, 3.00 | 5.80 |

**Decoding gzip as a stream**, the same way:

| Kind | Kova | ISA-L | zlib-ng | zlib-rs | zlib |
|---|---|---|---|---|---|
| silesia | **4.84** | 16.4, **4.37** | 6.41, 5.36 | 7.31, 5.66 | 9.64 |
| logs | **1.97** | 10.9, **1.68** | 2.71, 1.87 | 3.46, 2.15 | 4.17 |
| incompressible | **1.87** | 12.2, 1.51 | 2.18, **1.07** | 2.94, 2.11 | 2.72 |
| bodies 1k | **15.0** | 23.4, **12.0** | **15.1**, 13.7 | 17.8, 16.1 | 17.8 |
| bodies 10k | **5.09** | 15.3, **4.34** | 5.44, 4.53 | 6.61, 4.93 | 7.96 |
| bodies 100k | **3.12** | 12.7, **2.78** | 3.89, 2.98 | 4.81, 3.22 | 6.08 |

- **As shipped, libdeflate is the fastest at whole data**, and Kova takes 1.22 times its cycles on Silesia, 1.25 on logs and 1.20, 1.29 and 1.37 on bodies of 1, 10 and 100 KiB. ISA-L comes second, by 14 to 26%, but on bodies of 1 KiB Kova does. On incompressible data those two and zlib-ng are too close to call.
- **As shipped, ISA-L is the fastest at streams**, but for incompressible data, where zlib-ng is. Kova takes 1.11 times its cycles on Silesia, 1.17 on logs and 1.12 to 1.26 on bodies.
- zlib-ng has a fast CRC-32 for processors without a carry-less multiply, so its baseline build loses less than the others to it.

**Encoding gzip.** At the baseline CPU zlib-ng at level 1 is the fastest on Silesia, logs and bodies from 10 KiB (13.5 cycles per byte on Silesia), but leaves 44.4% of the size there; Kova's `Fast` comes next, with 15.7 and 34.9%, and then libdeflate at level 1, with 16.9 and 34.7%, but [the checksum flatters Kova](#crc-32) by about 1.7. As shipped ISA-L has the fast end to itself: 6.6 to 12.7 cycles per byte and 41.2% to 35.4% for its four levels. Above that libdeflate has the best sizes for the time: on Silesia no other codec is both smaller and faster than any of its levels 1 to 12, from 34.7% to 30.5%. zlib at level 6 takes 3.7 times the cycles of libdeflate at 6 and leaves 32.2%, against 31.9%. On logs and 100 KiB bodies, zlib-ng at levels 3 and 4 is on the curve too.

**Beside libdeflate as shipped, both of Kova's levels take 4% more cycles on Silesia.** `Fast` leaves 0.6% more bytes than its level 1, and `Balanced` the same as level 6. On logs and on bodies of 100 KiB `Fast` is within 3% of level 1 and leaves 2% fewer bytes, and `Balanced` within 3% of level 6. Small bodies are where Kova is behind: 13% more cycles than level 1 on those of 10 KiB, and 28% more than level 6 on those of 1 KiB. Here libdeflate is as shipped, so that both have a fast checksum:

| Level | Silesia | logs | incompressible | bodies 1k | bodies 10k | bodies 100k |
|---|---|---|---|---|---|---|
| Kova `Fast` | 15.7: 34.9% | 6.78: 11.6% | 6.43: 99.8% | 37.6: 39.5% | 13.4: 22.5% | 9.42: 17.2% |
| libdeflate 1 | 15.1: 34.7% | 6.87: 11.8% | 27.0: 99.7% | 37.3: 39.4% | 11.9: 22.5% | 9.18: 17.5% |
| Kova `Balanced` | 32.9: 31.9% | 16.0: 10.1% | 14.2: 99.7% | 65.6: 39.0% | 22.7: 21.3% | 19.5: 15.4% |
| libdeflate 5 | 28.4: 32.2% | 13.1: 10.3% | 38.6: 99.7% | 50.8: 39.1% | 20.6: 21.5% | 17.1: 15.7% |
| libdeflate 6 | 31.7: 31.9% | 15.7: 10.0% | 38.6: 99.7% | 51.3: 39.1% | 21.8: 21.3% | 18.9: 15.4% |
| Kova `Small` | 141: 31.0% | 45.7: 9.6% | 16.8: 99.7% | 197: 38.7% | 164: 21.1% | 46.3: 15.2% |
| libdeflate 9 | 59.6: 31.5% | 37.8: 9.5% | 39.1: 99.7% | 53.0: 39.0% | 26.7: 21.1% | 31.1: 15.1% |
| libdeflate 10 | 190: 30.6% | 168: 9.4% | 70.5: 99.7% | 155: 38.6% | 151: 20.8% | 189: 14.8% |

**`Small` lies between libdeflate's levels 9 and 10 on Silesia**, in time and in size. It takes 4.3 times `Balanced`'s cycles there for 3% fewer bytes, and 2.9 times on logs for 4% fewer; every input comes out smaller. On logs and bodies of 10 and 100 KiB level 9 is better, in less time. Where data is dense `Small` plans, and a plan takes as long on a small body as on a large file.

Only data that doesn't compress is much faster in Kova: it soon stops looking for matches there. `gzip::Writer` takes the same cycles as `gzip::compress` on large inputs, about 5% more on bodies of 10 KiB and 13 to 20% more on those of 1 KiB.

**Decoding zstd**, whole data. **libzstd leads in every kind**: Kova takes 1.09 to 1.25 times its baseline build's cycles, and 1.13 to 1.38 times the shipped one's.

| Kind | Kova | libzstd |
|---|---|---|
| silesia | 3.36 | **3.09**, **2.84** |
| logs | 1.90 | **1.74**, **1.67** |
| incompressible | 0.719 | **0.574**, **0.521** |
| bodies 1k | 8.61 | **7.05**, **6.84** |
| bodies 10k | 3.36 | **2.83**, **2.58** |
| bodies 100k | 2.29 | **2.09**, **2.00** |

**Decoding zstd as a stream**, where Kova takes 1.08 to 1.48 times the baseline build's and 1.13 to 1.51 times the shipped one's:

| Kind | Kova | libzstd |
|---|---|---|
| silesia | 3.54 | **3.12**, **2.89** |
| logs | 1.87 | **1.61**, **1.56** |
| incompressible | 0.663 | **0.498**, **0.482** |
| bodies 1k | 12.3 | **8.33**, **8.18** |
| bodies 10k | 3.95 | **2.95**, **2.73** |
| bodies 100k | 2.46 | **2.27**, **2.18** |

**Encoding zstd**, whole data at the baseline CPU, cycles per byte and the size left. libzstd's builds are within 4% of each other here:

| Level | Silesia | logs | incompressible | bodies 1k | bodies 10k | bodies 100k |
|---|---|---|---|---|---|---|
| Kova `Fast` | 10.0: 34.1% | 4.97: 10.2% | 2.80: 100.0% | 21.6: 40.9% | 10.9: 23.0% | 7.11: 16.2% |
| libzstd 1 | 7.74: 34.6% | 4.06: 9.8% | 1.57: 100.0% | 19.1: 40.8% | 8.26: 22.9% | 5.25: 16.3% |
| Kova `Balanced` | 14.9: 31.4% | 5.90: 9.4% | 2.95: 100.0% | 28.2: 40.5% | 13.9: 22.6% | 9.16: 15.6% |
| libzstd 3 | 13.4: 31.2% | 5.18: 9.4% | 2.27: 99.9% | 21.8: 40.4% | 10.0: 22.4% | 6.31: 15.6% |
| Kova `Small` | 75.7: 28.0% | 30.7: 7.8% | 6.61: 99.9% | 48.8: 39.6% | 33.8: 21.3% | 29.7: 14.3% |
| libzstd 9 | 54.0: 27.9% | 24.9: 7.5% | 3.52: 100.0% | 62.4: 39.6% | 66.3: 21.1% | 32.1: 14.2% |
| libzstd 19 | 1,076: 25.0% | 1,131: 6.0% | 548: 99.7% | 568: 39.4% | 876: 20.7% | 1,177: 13.5% |

- **libzstd leads here too**: at about the same sizes, Kova takes 1.11 times level 3's cycles at `Balanced` on Silesia and 1.29 times level 1's at `Fast`, and 1.29 and 1.13 times on bodies of 1 KiB. On logs level 1 is both smaller and faster than `Fast`. `Small` takes 5 times `Balanced`'s cycles for 11% fewer bytes on Silesia and 17% fewer on logs. Level 9 as shipped takes 53.4 on Silesia, for the same size, and 24.8 on logs for 3% fewer bytes; on bodies of 1, 10 and 100 KiB it takes 62.4, 66.2 and 31.8, all more than `Small`.
- `zstd::Writer` takes 1 to 9% more cycles than `zstd::compress`, and 13 to 17% more on bodies of 1 KiB, but on incompressible data at `Fast` 12% fewer.
- Beside [gzip](#results), `zstd::compress` takes 0.64 and 0.45 times `gzip::compress`'s cycles on Silesia, at `Fast` and `Balanced`, for 2% fewer bytes. On bodies of 1 to 100 KiB it takes 0.57 to 0.81 and 0.43 to 0.61 times as many, but `Balanced` leaves 1 to 6% more bytes than gzip's.
- Kova runs 1.5 to 1.9 times libzstd's instructions on Silesia, logs and bodies of 1 KiB.

Figures [published](https://github.com/zlib-ng/zlib-ng/discussions/2351) for decoding Silesia from gzip on one thread of a Ryzen 6600HS have the same order, with libdeflate and ISA-L farther ahead: 2.3 and 2.2 times zlib's speed, and zlib-ng 1.5. Here they are 2.0, 1.8 and 1.6, on zlib's streams of level 6. There each codec decodes what it wrote itself.

### On arm64

An Apple M4 Pro, macOS 27.2, Apple Clang 21.0.0, Rust 1.99.1, on 25 December 2026, each codec as shipped. [RESULTS.md](RESULTS.md#arm64-apple-m4-pro) has the output of `bench.py table --mode 'fresh|stream'`. The load average on 14 cores was 2.3 to 19.3 for the C and Rust codecs and 3.7 to 4.7 for Kova, measured last, at commit efa943092; those of `Small` are of 2a9a6ad5c, under 2.7 to 9.2. Of 120 decoding rows of libdeflate, zlib-ng and libzstd measured a second time, half came within 0.3% of the first count of cycles and nine in ten within 1.8%.

The counts have the kernel's work in them, unlike those above. As a stream, opening and reading a file is then most of a 1 KiB body's row. Compare the codecs of one machine, not one codec's cycles on two.

**Decoding raw deflate**, whole data:

| Kind | Kova | libdeflate | ISA-L | zlib-ng | zlib-rs | zlib |
|---|---|---|---|---|---|---|
| silesia | 3.00 | **2.62** | 6.93 | 4.70 | 4.26 | 7.31 |
| logs | 1.10 | **0.856** | 2.50 | 1.66 | 1.52 | 2.84 |
| incompressible | 0.614 | **0.501** | 0.709 | 0.608 | 0.591 | 0.636 |
| bodies 1k | **7.45** | 7.72 | 11.1 | 11.5 | 11.4 | 12.8 |
| bodies 10k | 2.66 | **2.04** | 5.24 | 3.93 | 3.61 | 5.52 |
| bodies 100k | 1.64 | **1.26** | 3.86 | 2.56 | 2.27 | 4.19 |

As a stream:

| Kind | Kova | ISA-L | zlib-ng | zlib-rs | zlib |
|---|---|---|---|---|---|
| silesia | **3.24** | 7.17 | 5.32 | 4.83 | 7.89 |
| logs | **1.17** | 2.62 | 1.84 | 1.69 | 3.04 |
| incompressible | **1.35** | 1.91 | 1.48 | 1.43 | 1.54 |
| bodies 1k | 44.1 | 43.7 | 43.0 | **42.8** | 44.0 |
| bodies 10k | **6.55** | 8.76 | 7.32 | 6.82 | 8.81 |
| bodies 100k | **2.19** | 4.31 | 3.01 | 2.78 | 4.75 |

- **As a stream Kova is the fastest but on bodies of 1 KiB**, with 33% fewer cycles than zlib-rs, the next, on Silesia, 31% on logs, and 4% and 21% on bodies of 10 and 100 KiB. ISA-L, the fastest there on x86-64 as shipped, takes about twice Kova's cycles on Silesia, logs and bodies of 100 KiB.
- **At whole data libdeflate leads, but on bodies of 1 KiB**, where Kova takes 4% fewer cycles. Elsewhere Kova comes second, but for incompressible data. It takes 1.15 times libdeflate's cycles on Silesia, 1.29 on logs and 1.30 on bodies of 10 and 100 KiB. On logs part of that is the result itself: `raw_deflate::decompress` isn't told its size, so it clears and grows it.
- gzip gives the same order. Kova's CRC-32 takes about three times libdeflate's cycles here, which shows only on data that decodes fast: 1.53 times libdeflate's cycles on incompressible data, against 1.23 without the checksum.

**Decoding zstd**, whole data and as a stream. The two are level on Silesia, on logs as a stream and on whole bodies of 1 KiB; elsewhere libzstd leads:

| Kind | Kova | libzstd | Kova, stream | libzstd, stream |
|---|---|---|---|---|
| silesia | **2.11** | 2.12 | **2.33** | 2.44 |
| logs | 1.08 | **1.03** | 1.19 | **1.18** |
| incompressible | 0.309 | **0.285** | 0.568 | **0.557** |
| bodies 1k | 6.80 | **6.79** | 43.2 | **38.6** |
| bodies 10k | 2.38 | **2.19** | 6.17 | **5.45** |
| bodies 100k | 1.42 | **1.27** | 1.93 | **1.70** |

**Encoding**, cycles per byte and the size left:

| Level | Silesia | logs | bodies 1k | bodies 10k | bodies 100k |
|---|---|---|---|---|---|
| gzip: Kova `Fast` | 11.8: 34.9% | 5.08: 11.6% | 24.5: 39.5% | 8.47: 22.5% | 6.67: 17.2% |
| libdeflate 1 | 12.1: 34.7% | 4.68: 11.8% | 37.2: 39.4% | 9.10: 22.5% | 6.71: 17.5% |
| Kova `Balanced` | 22.8: 31.9% | 9.98: 10.1% | 37.0: 39.0% | 14.1: 21.3% | 12.4: 15.4% |
| libdeflate 6 | 25.4: 31.9% | 10.8: 10.0% | 51.5: 39.1% | 15.8: 21.3% | 13.6: 15.4% |
| Kova `Small` | 106: 31.0% | 23.4: 9.6% | 142: 38.7% | 119: 21.1% | 28.6: 15.2% |
| libdeflate 9 | 51.9: 31.5% | 28.8: 9.5% | 51.9: 39.0% | 19.4: 21.1% | 24.5: 15.1% |
| libdeflate 10 | 162: 30.6% | 135: 9.4% | 137: 38.6% | 126: 20.8% | 164: 14.8% |
| zstd: Kova `Fast` | 6.60: 34.1% | 3.46: 10.2% | 14.5: 40.9% | 6.44: 23.0% | 4.19: 16.2% |
| libzstd 1 | 5.30: 34.6% | 2.89: 9.8% | 13.8: 40.8% | 6.03: 22.9% | 3.23: 16.3% |
| Kova `Balanced` | 10.1: 31.4% | 3.85: 9.4% | 18.4: 40.5% | 8.36: 22.6% | 5.10: 15.6% |
| libzstd 3 | 9.21: 31.2% | 3.37: 9.4% | 15.2: 40.4% | 7.24: 22.4% | 4.02: 15.6% |
| Kova `Small` | 41.6: 28.0% | 16.4: 7.8% | 30.3: 39.6% | 21.3: 21.3% | 18.8: 14.3% |
| libzstd 9 | 34.9: 27.9% | 15.7: 7.5% | 44.3: 39.6% | 54.9: 21.1% | 22.6: 14.2% |

- **gzip: Kova is ahead of libdeflate** but on logs at `Fast`, where it takes 9% more cycles for 2% fewer bytes. On Silesia `Fast` takes 3% fewer cycles than level 1 for 0.6% more bytes, and `Balanced` 10% fewer than level 6 for the same. On bodies of 1 KiB they take 34% and 28% fewer.
- **At `Small`** gzip lies between levels 9 and 10 on Silesia, as on x86-64, and zstd takes 1.19 times level 9's cycles there for as many bytes, and 0.39 to 0.83 times on bodies.
- **zstd: libzstd leads**, by 1.24 at `Fast` against its level 1 and 1.10 at `Balanced` against level 3 on Silesia, and by 1.05 and 1.22 on bodies of 1 KiB.
