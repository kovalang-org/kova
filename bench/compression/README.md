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

These are of x86-64; [arm64's](#on-arm64) are at the end. An AMD Ryzen 5 8600G (Zen 4), Fedora 43, GCC 15.3.1, Rust 1.98, on 25 December 2026, with other work on the machine: the load average was 1.3 to 17.5 on 12 threads. Kova's rows are of the compiler and `std` they were committed with, those of decoding under a load of 1.3 to 9.0, and those of zstd under 1.8 to 6.7. [RESULTS.md](RESULTS.md) has the output of `bench.py table --mode 'fresh|stream|lines'`, without the rows of the `Writer`s. Of 125 decoding rows of the C and Rust codecs measured a second time, half came within 0.3% of the first count of cycles and nine in ten within 2.1%. Only `noise`, whole, moved much, by up to 39%: it is a copy of 16 MiB, as fast as the memory that other programs are using too. The gzip rows of the C and Rust codecs and all of libzstd's are from drivers built before those could decode raw deflate, with the same libraries; 11 of them measured again with the present drivers came within 1.5%, and `noise` within 5%.

In these tables the first of each pair is at the baseline CPU and the second as shipped, in cycles per byte; Kova and zlib have one build. The fewest of each are bold.

**Decoding raw deflate**, whole data, which compares the decoders alone:

| Kind | Kova | libdeflate | ISA-L | zlib-ng | zlib-rs | zlib |
|---|---|---|---|---|---|---|
| silesia | 4.60 | **3.93**, **3.71** | 8.02, 4.24 | 5.37, 4.88 | 5.68, 4.72 | 8.26 |
| logs | 1.81 | **1.57**, **1.45** | 2.97, 1.72 | 2.22, 1.91 | 2.47, 1.84 | 3.38 |
| incompressible | 1.43 | 1.30, 1.40 | 1.52, 1.19 | 1.20, 1.16 | **1.15**, **1.13** | 1.28 |
| bodies 1k | 12.1 | **9.28**, **9.12** | 13.9, 11.5 | 14.1, 13.5 | 16.5, 16.7 | 16.3 |
| bodies 10k | 4.69 | **3.29**, **3.33** | 7.12, 4.19 | 4.83, 4.42 | 5.61, 4.69 | 7.14 |
| bodies 100k | 2.79 | **2.11**, **1.99** | 4.52, 2.52 | 3.22, 2.81 | 3.71, 2.80 | 5.12 |

**Decoding raw deflate as a stream:**

| Kind | Kova | ISA-L | zlib-ng | zlib-rs | zlib |
|---|---|---|---|---|---|
| silesia | **4.88** | 7.99, **4.30** | 5.89, 5.36 | 6.30, 5.25 | 8.85 |
| logs | **1.79** | 2.73, **1.61** | 2.19, 1.85 | 2.44, 1.79 | 3.41 |
| incompressible | 1.33 | 1.56, 1.33 | **0.98**, **0.99** | 0.99, 1.00 | 1.05 |
| bodies 1k | 15.9 | 15.4, **11.8** | **14.2**, 13.7 | 16.6, 15.9 | 16.9 |
| bodies 10k | 5.65 | 7.15, **4.27** | **4.95**, 4.54 | 5.69, 4.76 | 7.29 |
| bodies 100k | **3.14** | 4.68, **2.71** | 3.40, 2.98 | 3.86, 2.92 | 5.37 |

- **libdeflate is the codec to beat at whole data**, at the baseline CPU and as shipped. Kova takes 1.15 to 1.43 times its baseline build's cycles: 1.17 on Silesia, 1.15 on logs, and 1.30, 1.43 and 1.32 on bodies of 1, 10 and 100 KiB. It comes second there but for incompressible data: it takes 14% fewer than zlib-ng's baseline build on Silesia, 18% on logs and 3 to 14% on bodies.
- **As a stream at the baseline CPU, Kova is the fastest on Silesia, logs and bodies of 100 KiB**, with 17%, 18% and 8% fewer cycles than zlib-ng; on smaller bodies zlib-ng is, and Kova takes 1.12 times its cycles at 1 KiB and 1.14 at 10 KiB. As shipped ISA-L is the fastest on all of those, with Kova at 1.13 on Silesia, 1.11 on logs and 1.16 to 1.34 on bodies.
- Incompressible data is copied, more than decoded, and the codecs that copy it best are close together. Kova takes 1.25 times the fewest cycles whole and 1.35 times as a stream, where it copies stored blocks once more than it has to.
- Newer instructions do little for libdeflate's decoder itself, 6% on Silesia. Nearly all they save it on gzip is the checksum's.
- An empty input shows the cost of a call. Three of the four streams hold it as a block of fixed codes, whose tables Kova builds in full: 6,700 cycles, against libdeflate's 4,800, ISA-L's 1,500 and zlib's and zlib-ng's 210 to 230, which have them ready. The fourth holds a stored block: 350 for Kova, 730 for libdeflate, 150 for ISA-L. As a stream Kova takes 3,000 to 3,600 more.

**Decoding gzip**, whole data. Here Kova has a fast CRC-32 at the baseline CPU, and libdeflate, ISA-L and zlib-rs don't, so **the first of each pair flatters Kova and says nothing of its decoder** ([why](#crc-32)). Compare it with the second:

| Kind | Kova | libdeflate | ISA-L | zlib-ng | zlib-rs | zlib |
|---|---|---|---|---|---|---|
| silesia | **4.83** | 5.86, **3.80** | 16.5, 4.34 | 5.80, 4.97 | 6.68, 4.96 | 9.03 |
| logs | **1.96** | 3.40, **1.54** | 11.2, 1.83 | 2.70, 2.00 | 3.47, 2.09 | 4.13 |
| incompressible | **1.98** | 3.91, **1.35** | 12.2, 1.47 | 2.21, 1.40 | 2.98, 1.80 | 2.81 |
| bodies 1k | 12.5 | **11.1**, **9.25** | 21.9, 11.7 | 15.0, 13.7 | 18.1, 16.5 | 17.4 |
| bodies 10k | **4.68** | 5.08, **3.41** | 15.1, 4.24 | 5.37, 4.48 | 6.56, 4.89 | 7.86 |
| bodies 100k | **2.94** | 3.88, **2.06** | 12.6, 2.56 | 3.70, 2.85 | 4.62, 3.00 | 5.80 |

**Decoding gzip as a stream**, the same way:

| Kind | Kova | ISA-L | zlib-ng | zlib-rs | zlib |
|---|---|---|---|---|---|
| silesia | **5.17** | 16.4, **4.37** | 6.41, 5.36 | 7.31, 5.66 | 9.64 |
| logs | **2.06** | 10.9, **1.68** | 2.71, 1.87 | 3.46, 2.15 | 4.17 |
| incompressible | **1.93** | 12.2, 1.51 | 2.18, **1.07** | 2.94, 2.11 | 2.72 |
| bodies 1k | 16.6 | 23.4, **12.0** | **15.1**, 13.7 | 17.8, 16.1 | 17.8 |
| bodies 10k | 5.97 | 15.3, **4.34** | **5.44**, 4.53 | 6.61, 4.93 | 7.96 |
| bodies 100k | **3.41** | 12.7, **2.78** | 3.89, 2.98 | 4.81, 3.22 | 6.08 |

- **As shipped, libdeflate is the fastest at whole data**, and Kova takes 1.27 times its cycles on Silesia and logs and 1.36 to 1.43 on bodies. ISA-L comes second, by 14 to 26%. On incompressible data those two and zlib-ng are too close to call.
- **As shipped, ISA-L is the fastest at streams**, but for incompressible data, where zlib-ng is. Kova takes 1.18 times its cycles on Silesia, 1.23 on logs and 1.23 to 1.39 on bodies.
- zlib-ng has a fast CRC-32 for processors without a carry-less multiply, so its baseline build loses less than the others to it.

**Encoding gzip.** At the baseline CPU zlib-ng at level 1 is the fastest on Silesia, logs and bodies from 10 KiB (13.5 cycles per byte on Silesia), but leaves 44.4% of the size there; libdeflate at level 1 comes next, with 16.9 and 34.7%. As shipped ISA-L has the fast end to itself: 6.6 to 12.7 cycles per byte and 41.2% to 35.4% for its four levels. Above that libdeflate has the best sizes for the time: on Silesia no other codec is both smaller and faster than any of its levels 1 to 12, from 34.7% to 30.5%. zlib at level 6 takes 3.7 times the cycles of libdeflate at 6 and leaves 32.2%, against 31.9%. On logs and 100 KiB bodies, zlib-ng at levels 3 and 4 is on the curve too.

**On Silesia libdeflate leads both of Kova's levels, in time and in size.** `Fast` takes 8% more cycles than libdeflate at level 1 for 1% more bytes. `Balanced` takes 19% more than level 6 for 1% more bytes, and level 5 comes within 0.3% of its size with a quarter fewer cycles. These are gzip's rows, and [the checksum flatters Kova](#crc-32) by about 1.7 cycles per byte, as the decoding tables show; without it `Fast` is 20% behind and `Balanced` 26%. In the table `gzip::compress` is measured under a load average of 11.6 to 12.7:

| Level | Silesia | logs | incompressible | bodies 1k | bodies 10k | bodies 100k |
|---|---|---|---|---|---|---|
| Kova `Fast` | 18.2: 35.1% | 7.81: 12.0% | 7.74: 99.8% | 60.0: 39.7% | 15.6: 22.8% | 10.6: 17.6% |
| libdeflate 1 | 16.9: 34.7% | 8.58: 11.8% | 29.3: 99.7% | 39.1: 39.4% | 13.7: 22.5% | 10.9: 17.5% |
| Kova `Balanced` | 40.0: 32.1% | 17.5: 10.1% | 15.3: 99.7% | 76.7: 39.0% | 24.9: 21.3% | 20.8: 15.4% |
| libdeflate 5 | 30.2: 32.2% | 14.8: 10.3% | 40.5: 99.7% | 52.8: 39.1% | 22.4: 21.5% | 18.8: 15.7% |
| libdeflate 6 | 33.5: 31.9% | 17.4: 10.0% | 40.4: 99.7% | 53.2: 39.1% | 23.5: 21.3% | 20.7: 15.4% |

On logs and 100 KiB bodies the two are level in this table, so there too libdeflate leads by the checksum's share. On 1 KiB bodies Kova takes about half as much again, as it clears the encoder's tables for each. Only data that doesn't compress is faster in Kova: it soon stops looking for matches there. `gzip::Writer` takes the same cycles as `gzip::compress` on large inputs, about 5% more on bodies of 10 KiB and a tenth more on those of 1 KiB.

**Decoding zstd**, whole data. **libzstd leads in every kind**: Kova takes 1.23 to 1.57 times its baseline build's cycles.

| Kind | Kova | libzstd |
|---|---|---|
| silesia | 4.02 | **3.09**, **2.84** |
| logs | 2.14 | **1.74**, **1.67** |
| incompressible | 0.715 | **0.574**, **0.521** |
| bodies 1k | 11.1 | **7.05**, **6.84** |
| bodies 10k | 4.16 | **2.83**, **2.58** |
| bodies 100k | 2.69 | **2.09**, **2.00** |

**Decoding zstd as a stream**, where Kova takes 1.27 to 1.80 times as many:

| Kind | Kova | libzstd |
|---|---|---|
| silesia | 4.26 | **3.12**, **2.89** |
| logs | 2.17 | **1.61**, **1.56** |
| incompressible | 0.663 | **0.498**, **0.482** |
| bodies 1k | 14.9 | **8.33**, **8.18** |
| bodies 10k | 4.69 | **2.95**, **2.73** |
| bodies 100k | 2.88 | **2.27**, **2.18** |

**Encoding zstd**, whole data at the baseline CPU, cycles per byte and the size left. libzstd's builds are within 4% of each other here:

| Level | Silesia | logs | incompressible | bodies 1k | bodies 10k | bodies 100k |
|---|---|---|---|---|---|---|
| Kova `Fast` | 11.9: 34.3% | 5.81: 10.4% | 2.94: 100.0% | 37.0: 40.8% | 13.3: 23.1% | 8.05: 16.2% |
| libzstd 1 | 7.74: 34.6% | 4.06: 9.8% | 1.57: 100.0% | 19.1: 40.8% | 8.26: 22.9% | 5.25: 16.3% |
| Kova `Balanced` | 16.6: 31.4% | 6.65: 9.4% | 3.19: 100.0% | 40.4: 40.5% | 16.2: 22.6% | 10.1: 15.6% |
| libzstd 3 | 13.4: 31.2% | 5.18: 9.4% | 2.27: 99.9% | 21.8: 40.4% | 10.0: 22.4% | 6.31: 15.6% |
| libzstd 9 | 54.0: 27.9% | 24.9: 7.5% | 3.52: 100.0% | 62.4: 39.6% | 66.3: 21.1% | 32.1: 14.2% |
| libzstd 19 | 1,076: 25.0% | 1,131: 6.0% | 548: 99.7% | 568: 39.4% | 876: 20.7% | 1,177: 13.5% |

- **libzstd leads here too**: at about the same sizes, Kova takes 1.24 times level 3's cycles at `Balanced` on Silesia and 1.54 times level 1's at `Fast`, and 1.9 times on bodies of 1 KiB. On logs level 3 is both smaller and faster than `Fast`.
- `zstd::Writer` takes 0 to 7% more cycles than `zstd::compress`, but on incompressible data at `Fast` 12% fewer.
- Beside [gzip](#results), `zstd::compress` takes 0.65 and 0.42 times `gzip::compress`'s cycles on Silesia, at `Fast` and `Balanced`, for 2% fewer bytes. On bodies of 1 to 100 KiB it takes 0.62 to 0.85 and 0.49 to 0.65 times as many, but `Balanced` leaves 1 to 6% more bytes than gzip's.
- Kova runs two to three times libzstd's instructions. Its search for matches, half of the time, was rewritten line by line in C with the same checks: Clang's runs in 0.7 to 0.9 of the cycles and half of the instructions. What is left is in the code the compiler makes, in values kept on the stack and copied between registers.

Figures [published](https://github.com/zlib-ng/zlib-ng/discussions/2351) for decoding Silesia from gzip on one thread of a Ryzen 6600HS have the same order, with libdeflate and ISA-L farther ahead: 2.3 and 2.2 times zlib's speed, and zlib-ng 1.5. Here they are 2.0, 1.8 and 1.6, on zlib's streams of level 6. There each codec decodes what it wrote itself.

### On arm64

An Apple M4 Pro, macOS 27.2, Apple Clang 21.0.0, Rust 1.99.1, on 25 December 2026, each codec as shipped. [RESULTS.md](RESULTS.md#arm64-apple-m4-pro) has the output of `bench.py table --mode 'fresh|stream'`. The load average on 14 cores was 2.3 to 19.3 for the C and Rust codecs and 3.7 to 9.7 for Kova, measured last. Of 120 decoding rows of libdeflate, zlib-ng and libzstd measured a second time, half came within 0.3% of the first count of cycles and nine in ten within 1.8%.

The counts have the kernel's work in them, unlike those above. As a stream, opening and reading a file is then most of a 1 KiB body's row. Compare the codecs of one machine, not one codec's cycles on two.

**Decoding raw deflate**, whole data:

| Kind | Kova | libdeflate | ISA-L | zlib-ng | zlib-rs | zlib |
|---|---|---|---|---|---|---|
| silesia | 3.15 | **2.62** | 6.93 | 4.70 | 4.26 | 7.31 |
| logs | 1.15 | **0.856** | 2.50 | 1.66 | 1.52 | 2.84 |
| incompressible | 0.637 | **0.501** | 0.709 | 0.608 | 0.591 | 0.636 |
| bodies 1k | 9.10 | **7.72** | 11.1 | 11.5 | 11.4 | 12.8 |
| bodies 10k | 3.01 | **2.04** | 5.24 | 3.93 | 3.61 | 5.52 |
| bodies 100k | 1.73 | **1.26** | 3.86 | 2.56 | 2.27 | 4.19 |

As a stream:

| Kind | Kova | ISA-L | zlib-ng | zlib-rs | zlib |
|---|---|---|---|---|---|
| silesia | **3.47** | 7.17 | 5.32 | 4.83 | 7.89 |
| logs | **1.25** | 2.62 | 1.84 | 1.69 | 3.04 |
| incompressible | **1.41** | 1.91 | 1.48 | 1.43 | 1.54 |
| bodies 1k | 45.7 | 43.7 | 43.0 | **42.8** | 44.0 |
| bodies 10k | 7.22 | 8.76 | 7.32 | **6.82** | 8.81 |
| bodies 100k | **2.40** | 4.31 | 3.01 | 2.78 | 4.75 |

- **As a stream Kova is the fastest on Silesia, logs and bodies of 100 KiB**, with 28%, 26% and 14% fewer cycles than zlib-rs, the next. ISA-L, the fastest there on x86-64 as shipped, takes twice Kova's cycles or nearly.
- **At whole data libdeflate leads**, and Kova comes second but for incompressible data. It takes 1.20 times libdeflate's cycles on Silesia, 1.35 on logs and 1.18, 1.47 and 1.36 on bodies of 1, 10 and 100 KiB. On logs part of that is the result itself: `raw_deflate::decompress` isn't told its size, so it clears and grows it, a quarter of the time on `sshd`.
- gzip gives the same order. Kova's CRC-32 takes about three times libdeflate's cycles here, which shows only on data that decodes fast: 1.60 times libdeflate's cycles on incompressible data, against 1.27 without the checksum.

**Decoding zstd**, whole data and as a stream. libzstd leads in every kind:

| Kind | Kova | libzstd | Kova, stream | libzstd, stream |
|---|---|---|---|---|
| silesia | 2.30 | **2.12** | 2.52 | **2.44** |
| logs | 1.15 | **1.03** | 1.26 | **1.18** |
| incompressible | 0.316 | **0.285** | 0.576 | **0.557** |
| bodies 1k | 8.93 | **6.79** | 45.7 | **38.6** |
| bodies 10k | 2.77 | **2.19** | 6.58 | **5.45** |
| bodies 100k | 1.53 | **1.27** | 2.04 | **1.70** |

**Encoding**, cycles per byte and the size left:

| Level | Silesia | logs | bodies 1k | bodies 10k | bodies 100k |
|---|---|---|---|---|---|
| gzip: Kova `Fast` | 12.6: 35.1% | 5.42: 12.0% | 36.9: 39.7% | 9.58: 22.8% | 7.19: 17.6% |
| libdeflate 1 | 12.1: 34.7% | 4.68: 11.8% | 37.2: 39.4% | 9.10: 22.5% | 6.71: 17.5% |
| Kova `Balanced` | 26.8: 32.1% | 10.5: 10.1% | 43.1: 39.0% | 14.9: 21.3% | 13.1: 15.4% |
| libdeflate 6 | 25.4: 31.9% | 10.8: 10.0% | 51.5: 39.1% | 15.8: 21.3% | 13.6: 15.4% |
| zstd: Kova `Fast` | 7.42: 34.3% | 3.83: 10.4% | 22.0: 40.8% | 7.61: 23.1% | 4.61: 16.2% |
| libzstd 1 | 5.30: 34.6% | 2.89: 9.8% | 13.8: 40.8% | 6.03: 22.9% | 3.23: 16.3% |
| Kova `Balanced` | 11.0: 31.4% | 4.20: 9.4% | 24.0: 40.5% | 9.70: 22.6% | 5.68: 15.6% |
| libzstd 3 | 9.21: 31.2% | 3.37: 9.4% | 15.2: 40.4% | 7.24: 22.4% | 4.02: 15.6% |

- **gzip: Kova is near libdeflate.** On Silesia `Fast` takes 4% more cycles than level 1 and `Balanced` 6% more than level 6, each for 1% more bytes. But level 5 leaves 32.2% there, as `Balanced` does, in 18% fewer cycles than Kova's.
- **zstd: libzstd leads**, by 1.40 at `Fast` against its level 1 and 1.19 at `Balanced` against level 3 on Silesia, and by 1.6 on bodies of 1 KiB.
