# Kova runtime headline

**Date:** 2026-12-10 · **Benchmark checkout:** `96a8da7d9cbd0b6410e645180f19b3b1d40884be` · **Compiler:** `e9a8ee780` (ReleaseFast) · **Host:** AMD Ryzen 5 8600G w/ Radeon 760M Graphics (Linux 7.2.13-100.fc43.x86_64), shared host.

CPU time (user plus system, not wall time) and peak memory of the same programs in Kova and in hand-written C, Rust and Go, on the 9 workloads written in all four languages: `sort-main`, `map-main`, `lru-main`, `trees-main`, `sieve-main`, `raytrace-main`, `nbody-main`, `spectralnorm-main`, `mandelbrot-main`. These are all the workloads with a hand-written C port; the set follows from which ports exist, not from any result, and every table uses it. The full results (`bench/RESULTS.md`) also compare Kova with Rust and Go on workloads that have no C port.

Every program was built and timed in this session, on one CPU. Each workload ran one untimed output check per program, then 3 rounds back to back; a round runs the four programs once, in an order that rotates from round to round, and checks each output.

## Ratios

The figures to compare between machines are these: each language's CPU time relative to Kova's, all four measured on the same CPU in the same session. Absolute times, in the tables below, depend on the CPU. Each figure is the median of the workloads' ratios, the median row of [CPU time](#cpu-time); its range is the same median of their lowest and of their highest round, from [Between rounds](#between-rounds).

- C: the median workload takes 0.96× Kova's CPU time (rounds 0.94–0.99×) across 9 workloads.
- Rust: the median workload takes 1.03× Kova's CPU time (rounds 1.03–1.06×) across 9 workloads.
- Go: the median workload takes 1.55× Kova's CPU time (rounds 1.52–1.58×) across 9 workloads; Kova is faster on 8 of 9, slower on 1 and too close to call on 0.

## CPU time

Each program's CPU time, the median of the 3 rounds; in brackets, that time relative to Kova's. Lower is better; the lowest in each row is bold. The median row is the median of each language's ratios over the workloads.

| Workload | Kova | C | Rust | Go |
| --- | --- | --- | --- | --- |
| `sort` | 625 ms<br>(1×) | 555 ms<br>(0.89×) | **461 ms**<br>(0.74×) | 2,172 ms<br>(3.48×) |
| `map` | 373 ms<br>(1×) | **326 ms**<br>(0.87×) | 611 ms<br>(1.64×) | 577 ms<br>(1.55×) |
| `lru` | 582 ms<br>(1×) | **380 ms**<br>(0.65×) | 416 ms<br>(0.72×) | 1,079 ms<br>(1.86×) |
| `trees` | **752 ms**<br>(1×) | 839 ms<br>(1.12×) | 929 ms<br>(1.24×) | 1,998 ms<br>(2.66×) |
| `sieve` | **910 ms**<br>(1×) | 990 ms<br>(1.09×) | 1,011 ms<br>(1.11×) | 1,140 ms<br>(1.25×) |
| `raytrace` | **227 ms**<br>(1×) | 228 ms<br>(1.00×) | 230 ms<br>(1.01×) | 445 ms<br>(1.96×) |
| `nbody` | 313 ms<br>(1×) | 271 ms<br>(0.86×) | **183 ms**<br>(0.59×) | 291 ms<br>(0.93×) |
| `spectralnorm` | 488 ms<br>(1×) | **478 ms**<br>(0.98×) | 513 ms<br>(1.05×) | 511 ms<br>(1.05×) |
| `mandelbrot` | 523 ms<br>(1×) | **502 ms**<br>(0.96×) | 541 ms<br>(1.03×) | 547 ms<br>(1.05×) |
| Median | 1× | **0.96×** | 1.03× | 1.55× |

Differences under 2% are within the spread between rounds: see [Between rounds](#between-rounds).

## Peak memory

Each program's peak resident memory (max RSS), the median of the 3 rounds; in brackets, relative to Kova's. Lower is better; the lowest in each row is bold. Where every program of a workload stays under 4 MiB, it holds almost no data and its peak is the process's own baseline (loader, C library, stack): those workloads share one row, with each language's lowest and highest value and ratio. The median row counts every workload.

| Workload | Kova | C | Rust | Go |
| --- | --- | --- | --- | --- |
| `sort` | 126 MiB<br>(1×) | **116 MiB**<br>(0.92×) | 117 MiB<br>(0.92×) | 255 MiB<br>(2.03×) |
| `map` | 86.0 MiB<br>(1×) | **67.3 MiB**<br>(0.78×) | 118 MiB<br>(1.38×) | 110 MiB<br>(1.28×) |
| `lru` | 11.5 MiB<br>(1×) | **8.17 MiB**<br>(0.71×) | 12.9 MiB<br>(1.13×) | 26.0 MiB<br>(2.27×) |
| `trees` | 34.2 MiB<br>(1×) | **33.6 MiB**<br>(0.98×) | 34.1 MiB<br>(1.00×) | 44.7 MiB<br>(1.31×) |
| `sieve` | **48.2 MiB**<br>(1×) | 49.2 MiB<br>(1.02×) | 49.6 MiB<br>(1.03×) | 98.0 MiB<br>(2.03×) |
| `raytrace`, `nbody`, `spectralnorm`, `mandelbrot` | 2.18–2.25 MiB<br>(1×) | 2.05–2.16 MiB<br>(0.94–0.99×) | 2.10–2.26 MiB<br>(0.95–1.03×) | 2.02–3.11 MiB<br>(0.89–1.43×) |
| Median | 1× | **0.96×** | 1.01× | 1.31× |

## How it was built and run

Kova programs are optimised release builds with runtime safety checks on: each package manifest leaves the release settings at their defaults (`checks = true`, `optimize = "speed"`, `min_cpu` the baseline). C, Rust and Go are idiomatic ports of the same algorithm and data layout, checked against the same output.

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
- Load at the start of timing: load average: 0.37, 1.38, 25.84; at the end: load average: 1.27, 1.38, 23.46; highest 1-minute load during timing 1.27.
- Free 2 MiB blocks (order 9 and up in `/proc/buddyinfo`) at the start of timing, after bench mode compacted memory: 1,432; at the end: 1,453. Fewer than 512 reads as fragmented.

## Between rounds

Each language's time relative to Kova's, computed from each round alone: the lowest and highest of the 3 rounds, rounded outwards, and what they say. Where they span 1.0×, the difference is too close to call.

| Workload | C / Kova | Rust / Kova | Go / Kova |
| --- | --- | --- | --- |
| `sort` | 0.88–0.90×<br>Kova slower | 0.72–0.75×<br>Kova slower | 3.44–3.49×<br>Kova faster |
| `map` | 0.85–0.88×<br>Kova slower | 1.62–1.66×<br>Kova faster | 1.52–1.58×<br>Kova faster |
| `lru` | 0.65–0.66×<br>Kova slower | 0.70–0.74×<br>Kova slower | 1.85–1.88×<br>Kova faster |
| `trees` | 1.09–1.12×<br>Kova faster | 1.20–1.25×<br>Kova faster | 2.59–2.68×<br>Kova faster |
| `sieve` | 1.08–1.11×<br>Kova faster | 1.09–1.12×<br>Kova faster | 1.25–1.26×<br>Kova faster |
| `raytrace` | 0.99–1.01×<br>too close to call | 1.00–1.02×<br>Kova faster | 1.94–1.97×<br>Kova faster |
| `nbody` | 0.85–0.90×<br>Kova slower | 0.58–0.61×<br>Kova slower | 0.92–0.97×<br>Kova slower |
| `spectralnorm` | 0.96–1.01×<br>too close to call | 1.03–1.06×<br>Kova faster | 1.03–1.07×<br>Kova faster |
| `mandelbrot` | 0.94–0.99×<br>Kova slower | 1.03–1.06×<br>Kova faster | 1.03–1.07×<br>Kova faster |

## User and system time

Medians of the 3 rounds. Kova's heap asks for transparent huge pages; on a host short of free 2 MiB blocks, Kova rows pay direct compaction as system time. "Full run" is the lowest and highest system share of one round in the project's full benchmark run of 2026-12-10 (commit `876fc5bb8`); a share more than 2 percentage points above its highest is bold: read that row as inflated.

| Workload | Lane | User (ms) | System (ms) | System share | Full run |
| --- | --- | --- | --- | --- | --- |
| `sort-main` | Kova | 604.2 | 23.9 | 3.8% | 3.1%–4.5% |
| `sort-main` | C | 504.9 | 49.9 | 9.0% | 7.1%–9.2% |
| `sort-main` | Rust | 414.7 | 45.8 | 9.9% | 8.8%–12.7% |
| `sort-main` | Go | 2,046.4 | 121.5 | 5.6% | 5.0%–5.9% |
| `map-main` | Kova | 365.4 | 9.9 | 2.7% | 1.6%–2.7% |
| `map-main` | C | 289.5 | 36.8 | 11.3% | 8.9%–11.7% |
| `map-main` | Rust | 543.2 | 67.7 | 11.1% | 9.9%–12.0% |
| `map-main` | Go | 531.2 | 45.8 | 7.9% | 7.1%–9.2% |
| `lru-main` | Kova | 580.5 | 1.0 | 0.2% | 0.0%–0.2% |
| `lru-main` | C | 373.0 | 5.0 | 1.3% | 0.3%–1.6% |
| `lru-main` | Rust | 411.2 | 5.0 | 1.2% | 0.9%–1.4% |
| `lru-main` | Go | 1,070.3 | 12.9 | 1.2% | 1.1%–1.7% |
| `trees-main` | Kova | 748.7 | 3.0 | 0.4% | 0.1%–0.6% |
| `trees-main` | C | 820.8 | 14.9 | 1.8% | 1.3%–2.1% |
| `trees-main` | Rust | 914.4 | 13.9 | 1.5% | 1.3%–2.0% |
| `trees-main` | Go | 1,966.9 | 30.9 | 1.5% | 1.0%–1.9% |
| `sieve-main` | Kova | 906.5 | 2.0 | 0.2% | 0.3%–0.4% |
| `sieve-main` | C | 913.5 | 81.6 | 8.2% | 7.5%–8.4% |
| `sieve-main` | Rust | 931.7 | 77.7 | 7.7% | 7.5%–8.5% |
| `sieve-main` | Go | 1,095.6 | 45.8 | 4.0% | 3.1%–4.4% |
| `raytrace-main` | Kova | 227.3 | 0.0 | 0.0% | 0.0%–0.0% |
| `raytrace-main` | C | 228.0 | 0.0 | 0.0% | 0.0%–0.8% |
| `raytrace-main` | Rust | 229.1 | 0.0 | 0.0% | 0.0%–0.9% |
| `raytrace-main` | Go | 445.4 | 0.0 | 0.0% | 0.0%–0.2% |
| `nbody-main` | Kova | 312.2 | 0.0 | 0.0% | 0.0%–0.3% |
| `nbody-main` | C | 268.7 | 1.0 | 0.4% | 0.0%–0.4% |
| `nbody-main` | Rust | 183.3 | 0.0 | 0.0% | 0.0%–0.5% |
| `nbody-main` | Go | 290.9 | 1.0 | 0.3% | 0.0%–0.3% |
| `spectralnorm-main` | Kova | 487.0 | 1.0 | 0.2% | 0.0%–0.4% |
| `spectralnorm-main` | C | 477.4 | 1.0 | 0.2% | 0.0%–0.4% |
| `spectralnorm-main` | Rust | 511.3 | 0.0 | 0.0% | 0.0%–0.2% |
| `spectralnorm-main` | Go | 511.3 | 0.0 | 0.0% | 0.0%–0.6% |
| `mandelbrot-main` | Kova | 519.3 | 3.0 | 0.6% | 0.2%–0.8% |
| `mandelbrot-main` | C | 499.5 | 1.0 | 0.2% | 0.2%–0.9% |
| `mandelbrot-main` | Rust | 538.6 | 1.0 | 0.2% | 0.0%–0.5% |
| `mandelbrot-main` | Go | 544.4 | 3.0 | 0.5% | 0.6%–1.3% |
