# Kova runtime headline

**Date:** 2026-12-15 · **Benchmark checkout:** `4a37c149686522e5671fa9883149cfcd32652129` · **Compiler:** `4a37c1496` (ReleaseFast) · **Host:** AMD Ryzen 5 8600G w/ Radeon 760M Graphics (Linux 7.2.13-100.fc43.x86_64), shared host.

CPU time (user plus system, not wall time) and peak memory of the same programs in Kova and in hand-written C, Rust and Go, on all 9 single-input workloads with a hand-written C port: `sort-main`, `map-main`, `lru-main`, `trees-main`, `sieve-main`, `raytrace-main`, `nbody-main`, `spectralnorm-main`, `mandelbrot-main`. Every table uses this set, chosen by which ports exist, not by any result. The full results (`bench/RESULTS.md`) also compare Kova with Rust and Go on workloads that have no C port.

Every program was built and timed in this session, on one CPU. Each workload ran one untimed output check per program, then 3 rounds back to back; a round runs the four programs once, in an order that rotates from round to round, and checks each output.

## Ratios

The figures to compare between machines are these: each language's CPU time relative to Kova's, all four measured on the same CPU in the same session. Absolute times, in the tables below, depend on the CPU. Each figure is the median of the workloads' ratios, the median row of [CPU time](#cpu-time); its range is the same median of their lowest and of their highest round, from [Between rounds](#between-rounds).

- C: the median workload takes 1.00× Kova's CPU time (rounds 0.99–1.02×) across 9 workloads, too close to call.
- Rust: the median workload takes 1.05× Kova's CPU time (rounds 1.04–1.06×) across 9 workloads.
- Go: the median workload takes 1.80× Kova's CPU time (rounds 1.77–1.85×) across 9 workloads; Kova is faster on 8 of 9, slower on 1 and too close to call on 0.

## CPU time

Each program's CPU time, the median of the 3 rounds; in brackets, that time relative to Kova's. Lower is better; the lowest in each row is bold. The median row is the median of each language's ratios over the workloads.

| Workload | Kova | C | Rust | Go |
| --- | --- | --- | --- | --- |
| `sort` | 575 ms<br>(1×) | 554 ms<br>(0.96×) | **460 ms**<br>(0.80×) | 2,191 ms<br>(3.81×) |
| `map` | **323 ms**<br>(1×) | 331 ms<br>(1.03×) | 613 ms<br>(1.90×) | 582 ms<br>(1.80×) |
| `lru` | 433 ms<br>(1×) | **373 ms**<br>(0.86×) | 427 ms<br>(0.99×) | 1,107 ms<br>(2.56×) |
| `trees` | **746 ms**<br>(1×) | 828 ms<br>(1.11×) | 928 ms<br>(1.24×) | 2,005 ms<br>(2.69×) |
| `sieve` | **909 ms**<br>(1×) | 994 ms<br>(1.09×) | 1,014 ms<br>(1.12×) | 1,135 ms<br>(1.25×) |
| `raytrace` | **219 ms**<br>(1×) | 232 ms<br>(1.06×) | 232 ms<br>(1.06×) | 436 ms<br>(1.99×) |
| `nbody` | 303 ms<br>(1×) | 269 ms<br>(0.89×) | **184 ms**<br>(0.61×) | 293 ms<br>(0.97×) |
| `spectralnorm` | **484 ms**<br>(1×) | 485 ms<br>(1.00×) | 509 ms<br>(1.05×) | 514 ms<br>(1.06×) |
| `mandelbrot` | 515 ms<br>(1×) | **503 ms**<br>(0.98×) | 543 ms<br>(1.05×) | 547 ms<br>(1.06×) |
| Median | **1×** | **1.00×** | 1.05× | 1.80× |

Differences under 2% are within the spread between rounds: see [Between rounds](#between-rounds).

## Peak memory

Each program's peak resident memory (max RSS), the median of the 3 rounds; in brackets, relative to Kova's. Lower is better; the lowest in each row is bold. Where every program of a workload stays under 4 MiB, it holds almost no data and its peak is the process's own baseline (loader, C library, stack): those workloads share one row, with each language's lowest and highest value and ratio. The median row counts every workload.

| Workload | Kova | C | Rust | Go |
| --- | --- | --- | --- | --- |
| `sort` | 126 MiB<br>(1×) | **116 MiB**<br>(0.92×) | 117 MiB<br>(0.92×) | 289 MiB<br>(2.29×) |
| `map` | 86.0 MiB<br>(1×) | **67.4 MiB**<br>(0.78×) | 118 MiB<br>(1.37×) | 110 MiB<br>(1.28×) |
| `lru` | 11.4 MiB<br>(1×) | **8.18 MiB**<br>(0.71×) | 12.9 MiB<br>(1.13×) | 25.6 MiB<br>(2.24×) |
| `trees` | 34.2 MiB<br>(1×) | **33.6 MiB**<br>(0.98×) | 34.1 MiB<br>(1.00×) | 41.7 MiB<br>(1.22×) |
| `sieve` | **48.2 MiB**<br>(1×) | 49.1 MiB<br>(1.02×) | 49.7 MiB<br>(1.03×) | 98.0 MiB<br>(2.03×) |
| `raytrace`, `nbody`, `spectralnorm`, `mandelbrot` | 2.18–2.25 MiB<br>(1×) | 1.92–2.27 MiB<br>(0.87–1.01×) | 2.03–2.21 MiB<br>(0.92–1.02×) | 1.89–3.11 MiB<br>(0.86–1.43×) |
| Median | 1× | **0.94×** | 1.00× | 1.28× |

## How it was built and run

Kova programs are optimised release builds with runtime safety checks on: each package manifest leaves the release settings at their defaults (`checks = true`, `optimize = "speed"`, `min_cpu` the baseline). Every program does the same task and prints the same output. Each is written the ordinary way in its language, with its standard library only and nothing tuned; where a workload names an algorithm, every program uses it. So `sort` uses each language's standard sort (`qsort` in C), and `map` and `lru` its standard hash map and containers; C has no hash map, so its programs use a plain open-addressing table.

- Kova: `kova build --release`
- C: `clang -std=gnu11 -O2 -fstack-clash-protection -ffp-contract=off --param=max-inline-insns-single=200 --param=max-inline-insns-auto=30 -Wno-unused-command-line-argument` (`sort-main`, `map-main`, `lru-main`, `trees-main`, `sieve-main`)
- C: `clang --no-default-config -march=x86-64 -O2 -ffp-contract=off -lm` (`raytrace-main`, `nbody-main`, `spectralnorm-main`, `mandelbrot-main`)
- Rust: `cargo build --release` (`sort-main`, `map-main`, `lru-main`, `trees-main`, `sieve-main`)
- Rust: `cargo build --release` with `RUSTFLAGS=-Ctarget-cpu=x86-64` (`raytrace-main`, `nbody-main`, `spectralnorm-main`, `mandelbrot-main`)
- Go: `go build -trimpath` (`sort-main`, `map-main`, `lru-main`, `trees-main`, `sieve-main`)
- Go: `go build -trimpath` with `GOAMD64=v1` (`raytrace-main`, `nbody-main`, `spectralnorm-main`, `mandelbrot-main`)
- What each language checks at run time: Kova checks integer overflow, bounds, handles to removed entries, narrowing conversions, shift amounts and division by zero. Rust checks bounds and division by zero; integer overflow wraps, because Cargo's release profile turns overflow checks off (the ports set no profile and use no `unsafe`). Go checks bounds, nil pointers and division by zero; integer overflow wraps. C checks nothing.
- Target CPU: every lane builds for the baseline x86-64 instruction set (SSE2, no AVX): Kova by its release default; C, Rust and Go by their toolchains' defaults (Clang `-march=x86-64`, Rust `-Ctarget-cpu=x86-64`, Go `GOAMD64=v1`), which some of the commands above also state.
- Go runs with `GOMAXPROCS=1`, what Go itself picks on the one CPU the programs run on; its garbage collector's work still counts, as CPU time includes every thread.
- Toolchains: clang version 21.1.8 (Fedora 21.1.8-6.fc43), rustc 1.98.0 (88d9e12ae 2026-08-18), cargo 1.98.0 (797e8a9bc 2026-08-05), go version go1.26.10-X:nodwarf5 linux/amd64, zig 0.17.1, ldd (GNU libc) 2.42.
- Host: AMD Ryzen 5 8600G w/ Radeon 760M Graphics; Linux 7.2.13-100.fc43.x86_64; timing CPU 5, governor powersave, 2.38–5.08 GHz; shared host, bench mode (isolated CPU, cache and memory bandwidth); test jobs held.
- Load at the start of timing: load average: 1.82, 32.00, 45.37; at the end: load average: 1.52, 23.66, 41.09; highest 1-minute load during timing 1.82 on 12 CPUs.
- Free 2 MiB blocks (order 9 and up in `/proc/buddyinfo`) at the start of timing, after bench mode compacted memory: 2,774; at the end: 2,779. Fewer than 512 reads as fragmented.

## Between rounds

Each language's time relative to Kova's, computed from each round alone: the lowest and highest of the 3 rounds, rounded outwards, and what they say. Where they span 1.0×, the difference is too close to call.

| Workload | C / Kova | Rust / Kova | Go / Kova |
| --- | --- | --- | --- |
| `sort` | 0.96–0.98×<br>Kova slower | 0.79–0.82×<br>Kova slower | 3.79–3.82×<br>Kova faster |
| `map` | 1.00–1.04×<br>Kova faster | 1.87–1.93×<br>Kova faster | 1.77–1.85×<br>Kova faster |
| `lru` | 0.84–0.89×<br>Kova slower | 0.98–1.01×<br>too close to call | 2.53–2.59×<br>Kova faster |
| `trees` | 1.09–1.16×<br>Kova faster | 1.22–1.29×<br>Kova faster | 2.67–2.76×<br>Kova faster |
| `sieve` | 1.07–1.10×<br>Kova faster | 1.10–1.13×<br>Kova faster | 1.24–1.26×<br>Kova faster |
| `raytrace` | 1.04–1.07×<br>Kova faster | 1.05–1.08×<br>Kova faster | 1.98–2.04×<br>Kova faster |
| `nbody` | 0.88–0.93×<br>Kova slower | 0.60–0.63×<br>Kova slower | 0.95–0.98×<br>Kova slower |
| `spectralnorm` | 0.99–1.02×<br>too close to call | 1.04–1.06×<br>Kova faster | 1.06–1.08×<br>Kova faster |
| `mandelbrot` | 0.95–0.99×<br>Kova slower | 1.04–1.06×<br>Kova faster | 1.05–1.07×<br>Kova faster |

## User and system time

Medians of the 3 rounds. Kova's heap asks for transparent huge pages; on a host short of free 2 MiB blocks, Kova rows pay direct compaction as system time. "Full run" is the lowest and highest system share of one round in the project's full benchmark run of 2026-12-11 (commit `8ad490cad`); a share more than 2 percentage points above its highest is bold: read that row as inflated.

| Workload | Lane | User (ms) | System (ms) | System share | Full run |
| --- | --- | --- | --- | --- | --- |
| `sort-main` | Kova | 555.7 | 20.9 | 3.6% | 4.4%–5.1% |
| `sort-main` | C | 509.1 | 50.8 | 9.2% | 8.5%–10.2% |
| `sort-main` | Rust | 410.9 | 48.7 | 10.6% | 10.0%–11.9% |
| `sort-main` | Go | 2,044.5 | 147.3 | 6.7% | 5.7%–8.0% |
| `map-main` | Kova | 317.9 | 7.0 | 2.2% | 2.4%–3.3% |
| `map-main` | C | 295.4 | 36.9 | 11.1% | 10.3%–13.5% |
| `map-main` | Rust | 551.3 | 61.7 | 10.1% | 9.4%–11.4% |
| `map-main` | Go | 535.2 | 51.7 | 8.9% | 6.2%–9.8% |
| `lru-main` | Kova | 431.8 | 1.0 | 0.2% | 0.0%–0.4% |
| `lru-main` | C | 370.5 | 3.0 | 0.8% | 0.5%–1.3% |
| `lru-main` | Rust | 421.4 | 6.0 | 1.4% | 1.3%–1.3% |
| `lru-main` | Go | 1,095.1 | 11.9 | 1.1% | 1.0%–1.2% |
| `trees-main` | Kova | 744.1 | 2.0 | 0.3% | 0.2%–0.7% |
| `trees-main` | C | 815.4 | 15.9 | 1.9% | 1.6%–2.2% |
| `trees-main` | Rust | 913.9 | 16.9 | 1.8% | 1.3%–2.0% |
| `trees-main` | Go | 1,970.7 | 35.9 | 1.8% | 1.5%–2.2% |
| `sieve-main` | Kova | 906.7 | 2.0 | 0.2% | 0.1%–0.3% |
| `sieve-main` | C | 915.9 | 78.7 | 7.9% | 8.1%–8.9% |
| `sieve-main` | Rust | 937.8 | 82.6 | 8.2% | 8.3%–9.0% |
| `sieve-main` | Go | 1,088.4 | 46.8 | 4.1% | 4.1%–4.5% |
| `raytrace-main` | Kova | 218.2 | 1.0 | 0.5% | 0.0%–0.4% |
| `raytrace-main` | C | 232.0 | 1.0 | 0.4% | 0.0%–0.4% |
| `raytrace-main` | Rust | 231.4 | 1.0 | 0.4% | 0.0%–0.4% |
| `raytrace-main` | Go | 434.8 | 1.0 | 0.2% | 0.2%–0.4% |
| `nbody-main` | Kova | 301.8 | 1.0 | 0.3% | 0.0%–0.3% |
| `nbody-main` | C | 269.2 | 0.0 | 0.0% | 0.0%–0.4% |
| `nbody-main` | Rust | 183.6 | 0.0 | 0.0% | 0.0%–0.5% |
| `nbody-main` | Go | 292.1 | 1.0 | 0.3% | 0.3%–0.7% |
| `spectralnorm-main` | Kova | 482.3 | 1.0 | 0.2% | 0.0%–0.2% |
| `spectralnorm-main` | C | 484.9 | 1.0 | 0.2% | 0.0%–0.2% |
| `spectralnorm-main` | Rust | 508.5 | 0.0 | 0.0% | 0.0%–0.4% |
| `spectralnorm-main` | Go | 513.1 | 1.0 | 0.2% | 0.2%–0.4% |
| `mandelbrot-main` | Kova | 513.2 | 2.0 | 0.4% | 0.4%–0.8% |
| `mandelbrot-main` | C | 501.4 | 2.0 | 0.4% | 0.0%–0.2% |
| `mandelbrot-main` | Rust | 539.9 | 3.0 | 0.5% | 0.0%–0.7% |
| `mandelbrot-main` | Go | 544.8 | 4.0 | 0.7% | 0.4%–0.7% |
