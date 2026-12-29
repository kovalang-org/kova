# Kova runtime headline

**Date:** 2026-12-29 · **Benchmark checkout:** `28519f4115b5c4a57bb366777a141a527b7e9660` · **Compiler:** `28519f411` (release) · **Host:** AMD Ryzen 5 8600G w/ Radeon 760M Graphics (Linux 7.2.13-100.fc43.x86_64), shared host.

Wall time, CPU time (user plus system) and peak memory of the same programs in Kova and in hand-written C, C++, Rust, Zig, Go and Blood, on all 9 single-input workloads with a hand-written C port: `sort-main`, `map-main`, `lru-main`, `trees-main`, `sieve-main`, `raytrace-main`, `nbody-main`, `spectralnorm-main`, `mandelbrot-main`. Every table uses this set, chosen by which ports exist, not by any result. The full results (`bench/RESULTS.md`) also compare Kova with Rust and Go on workloads that have no C port.

Every program was built in this session and timed on one CPU. Each workload ran one untimed output check per program, then 3 rounds back to back; a round runs the seven programs once, in an order that rotates from round to round, and checks each output.

**Warning:** System time above the full run's highest round on `map-main` C.

## Ratios

The figures to compare between machines are these: each language's wall time relative to Kova's, all seven measured on the same CPU in the same session. Absolute times, in the tables below, depend on the CPU. Each figure is the geometric mean of the workloads' ratios, the last row of [Wall time](#wall-time), so a workload at 2× Kova's time and one at 0.5× cancel out. Its range is the same mean of their lowest and of their highest round, from [Between rounds](#between-rounds). The counts say on how many workloads Kova is faster or slower in every round.

- C: 1.15× Kova's wall time, the geometric mean of 9 workloads (rounds 1.13–1.17×); Kova is faster on 5 of 9, slower on 4 and too close to call on 0.
- C++: 1.23× Kova's wall time, the geometric mean of 9 workloads (rounds 1.20–1.24×); Kova is faster on 6 of 9, slower on 3 and too close to call on 0.
- Rust: 1.10× Kova's wall time, the geometric mean of 9 workloads (rounds 1.07–1.12×); Kova is faster on 6 of 9, slower on 2 and too close to call on 1.
- Zig: 1.07× Kova's wall time, the geometric mean of 9 workloads (rounds 1.05–1.09×); Kova is faster on 4 of 9, slower on 4 and too close to call on 1.
- Go: 1.65× Kova's wall time, the geometric mean of 9 workloads (rounds 1.62–1.67×); Kova is faster on 8 of 9, slower on 0 and too close to call on 1.
- Blood: 1.23× Kova's wall time, the geometric mean of 9 workloads (rounds 1.19–1.25×); Kova is faster on 5 of 9, slower on 3 and too close to call on 1.

## Wall time

Each program's elapsed time, the median of the 3 rounds; in brackets, that time relative to Kova's. Lower is better; the lowest in each row is bold. The last row is the geometric mean of each language's ratios over the workloads.

| Workload | Kova | C | C++ | Rust | Zig | Go | Blood |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `sort` | 379 ms<br>(1×) | 1,369 ms<br>(3.61×) | 841 ms<br>(2.22×) | **343 ms**<br>(0.90×) | 858 ms<br>(2.26×) | 2,158 ms<br>(5.69×) | 555 ms<br>(1.46×) |
| `map` | **286 ms**<br>(1×) | 381 ms<br>(1.33×) | 895 ms<br>(3.13×) | 612 ms<br>(2.14×) | 389 ms<br>(1.36×) | 583 ms<br>(2.04×) | 315 ms<br>(1.10×) |
| `lru` | 384 ms<br>(1×) | **257 ms**<br>(0.67×) | 416 ms<br>(1.08×) | 428 ms<br>(1.11×) | 819 ms<br>(2.13×) | 448 ms<br>(1.17×) | 647 ms<br>(1.68×) |
| `trees` | **720 ms**<br>(1×) | 835 ms<br>(1.16×) | 1,260 ms<br>(1.75×) | 985 ms<br>(1.37×) | 805 ms<br>(1.12×) | 2,009 ms<br>(2.79×) | 1,538 ms<br>(2.14×) |
| `sieve` | 910 ms<br>(1×) | 990 ms<br>(1.09×) | 442 ms<br>(0.49×) | 1,013 ms<br>(1.11×) | **401 ms**<br>(0.44×) | 974 ms<br>(1.07×) | 1,044 ms<br>(1.15×) |
| `raytrace` | **220 ms**<br>(1×) | 230 ms<br>(1.05×) | 230 ms<br>(1.05×) | 229 ms<br>(1.04×) | 221 ms<br>(1.00×) | 439 ms<br>(2.00×) | 230 ms<br>(1.05×) |
| `nbody` | 296 ms<br>(1×) | 269 ms<br>(0.91×) | 276 ms<br>(0.93×) | 184 ms<br>(0.62×) | **179 ms**<br>(0.60×) | 294 ms<br>(0.99×) | 281 ms<br>(0.95×) |
| `spectralnorm` | 496 ms<br>(1×) | **484 ms**<br>(0.98×) | 511 ms<br>(1.03×) | 521 ms<br>(1.05×) | **484 ms**<br>(0.98×) | 518 ms<br>(1.05×) | **484 ms**<br>(0.98×) |
| `mandelbrot` | 524 ms<br>(1×) | **503 ms**<br>(0.96×) | 513 ms<br>(0.98×) | 551 ms<br>(1.05×) | 512 ms<br>(0.98×) | 553 ms<br>(1.05×) | 510 ms<br>(0.97×) |
| Geometric mean | **1×** | 1.15× | 1.23× | 1.10× | 1.07× | 1.65× | 1.23× |

Differences under 2% are within the spread between rounds: see [Between rounds](#between-rounds).

## CPU time

Median user plus system time, including all threads. Ratios here use Kova’s CPU time.

| Workload | Kova | C | C++ | Rust | Zig | Go | Blood |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `sort` | 377 ms<br>(1×) | 1,365 ms<br>(3.62×) | 838 ms<br>(2.22×) | **341 ms**<br>(0.90×) | 855 ms<br>(2.27×) | 2,150 ms<br>(5.70×) | 553 ms<br>(1.46×) |
| `map` | **284 ms**<br>(1×) | 379 ms<br>(1.33×) | 891 ms<br>(3.13×) | 610 ms<br>(2.14×) | 387 ms<br>(1.36×) | 581 ms<br>(2.04×) | 313 ms<br>(1.10×) |
| `lru` | 383 ms<br>(1×) | **255 ms**<br>(0.67×) | 415 ms<br>(1.08×) | 426 ms<br>(1.11×) | 816 ms<br>(2.13×) | 446 ms<br>(1.17×) | 644 ms<br>(1.68×) |
| `trees` | **717 ms**<br>(1×) | 833 ms<br>(1.16×) | 1,257 ms<br>(1.75×) | 982 ms<br>(1.37×) | 803 ms<br>(1.12×) | 2,000 ms<br>(2.79×) | 1,533 ms<br>(2.14×) |
| `sieve` | 906 ms<br>(1×) | 986 ms<br>(1.09×) | 441 ms<br>(0.49×) | 1,008 ms<br>(1.11×) | **400 ms**<br>(0.44×) | 969 ms<br>(1.07×) | 1,040 ms<br>(1.15×) |
| `raytrace` | **219 ms**<br>(1×) | 229 ms<br>(1.05×) | 229 ms<br>(1.04×) | 228 ms<br>(1.04×) | 220 ms<br>(1.00×) | 437 ms<br>(2.00×) | 226 ms<br>(1.03×) |
| `nbody` | 295 ms<br>(1×) | 268 ms<br>(0.91×) | 275 ms<br>(0.93×) | 183 ms<br>(0.62×) | **178 ms**<br>(0.60×) | 293 ms<br>(0.99×) | 281 ms<br>(0.95×) |
| `spectralnorm` | 494 ms<br>(1×) | 483 ms<br>(0.98×) | 510 ms<br>(1.03×) | 520 ms<br>(1.05×) | **482 ms**<br>(0.98×) | 517 ms<br>(1.05×) | 483 ms<br>(0.98×) |
| `mandelbrot` | 520 ms<br>(1×) | **499 ms**<br>(0.96×) | 511 ms<br>(0.98×) | 548 ms<br>(1.05×) | 508 ms<br>(0.98×) | 548 ms<br>(1.05×) | 508 ms<br>(0.98×) |
| Geometric mean | **1×** | 1.15× | 1.23× | 1.10× | 1.07× | 1.64× | 1.22× |

## Peak memory

Each program's peak resident memory (max RSS), the median of the 3 rounds; in brackets, relative to Kova's. Lower is better; the lowest in each row is bold. Where every program of a workload stays under 4 MiB, it holds almost no data and its peak is the process's own baseline (loader, C library, stack): those workloads share one row, with each language's lowest and highest value and ratio. Kova, Zig and Go programs are linked statically; C, C++, Rust and Blood programs load the C library (and C++ its standard library) at startup, which adds to their baseline. The geometric mean counts every workload.

| Workload | Kova | C | C++ | Rust | Zig | Go | Blood |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `sort` | 124 MiB<br>(1×) | 155 MiB<br>(1.24×) | 79.9 MiB<br>(0.64×) | 78.4 MiB<br>(0.63×) | **76.9 MiB**<br>(0.62×) | 232 MiB<br>(1.86×) | 110 MiB<br>(0.88×) |
| `map` | **84.0 MiB**<br>(1×) | 106 MiB<br>(1.26×) | 102 MiB<br>(1.22×) | 118 MiB<br>(1.41×) | 118 MiB<br>(1.40×) | 108 MiB<br>(1.28×) | 107 MiB<br>(1.27×) |
| `lru` | 11.4 MiB<br>(1×) | **8.24 MiB**<br>(0.72×) | 10.5 MiB<br>(0.92×) | 12.9 MiB<br>(1.13×) | 9.50 MiB<br>(0.83×) | 10.3 MiB<br>(0.90×) | 12.6 MiB<br>(1.10×) |
| `trees` | 32.3 MiB<br>(1×) | 33.9 MiB<br>(1.05×) | 35.8 MiB<br>(1.11×) | 34.0 MiB<br>(1.05×) | **16.7 MiB**<br>(0.52×) | 39.9 MiB<br>(1.24×) | 34.7 MiB<br>(1.07×) |
| `sieve` | 48.2 MiB<br>(1×) | 49.5 MiB<br>(1.03×) | 9.67 MiB<br>(0.20×) | 49.7 MiB<br>(1.03×) | **6.55 MiB**<br>(0.14×) | 97.9 MiB<br>(2.03×) | 49.3 MiB<br>(1.02×) |
| `nbody` | 0.809 MiB<br>(1×) | 2.05 MiB<br>(2.54×) | 4.09 MiB<br>(5.06×) | 2.08 MiB<br>(2.57×) | **0.766 MiB**<br>(0.95×) | 1.83 MiB<br>(2.27×) | 1.59 MiB<br>(1.97×) |
| `spectralnorm` | **0.809 MiB**<br>(1×) | 2.18 MiB<br>(2.70×) | 4.11 MiB<br>(5.08×) | 2.07 MiB<br>(2.56×) | 0.887 MiB<br>(1.10×) | 2.02 MiB<br>(2.49×) | 1.92 MiB<br>(2.38×) |
| `raytrace`, `mandelbrot` | 0.832–0.879 MiB<br>(1×) | 1.92–2.11 MiB<br>(2.30–2.40×) | 3.74–3.80 MiB<br>(4.32–4.50×) | 2.12–2.21 MiB<br>(2.52–2.55×) | 0.723–0.812 MiB<br>(0.86–0.93×) | 2.04–3.11 MiB<br>(2.31–3.74×) | 1.85–1.91 MiB<br>(2.16–2.23×) |
| Geometric mean | 1× | 1.53× | 1.63× | 1.53× | **0.70×** | 1.86× | 1.46× |

## How it was built and run

Kova programs are optimised release builds with runtime safety checks on: each package manifest leaves the release settings at their defaults (`checks = true`, `optimize = "speed"`, `min_cpu` the baseline). Every program does the same task and prints the same output. Each is written the ordinary way in its language, with its standard library only and nothing tuned; where a workload names an algorithm, every program uses it. So `sort` uses each language's standard sort (`qsort` in C), and `map` and `lru` its standard hash map and containers; C has no hash map, so its programs use a plain open-addressing table.

- Kova: `kova build --release`
- C: `clang --no-default-config -march=x86-64 -std=gnu11 -O2 -ffp-contract=off -lm`
- C++: `clang++ --no-default-config -march=x86-64 -std=c++20 -O2 -ffp-contract=off`
- Rust: `cargo build --release` (`sort-main`, `map-main`, `lru-main`, `trees-main`, `sieve-main`)
- Rust: `cargo build --release` with `RUSTFLAGS=-Ctarget-cpu=x86-64` (`raytrace-main`, `nbody-main`, `spectralnorm-main`, `mandelbrot-main`)
- Zig: `zig build -Doptimize=ReleaseSafe -Dcpu=baseline`
- Go: `go build -trimpath` (`sort-main`, `map-main`, `lru-main`, `trees-main`, `sieve-main`)
- Go: `go build -trimpath` with `GOAMD64=v1` (`raytrace-main`, `nbody-main`, `spectralnorm-main`, `mandelbrot-main`)
- Blood: `BLOOD_CPU=generic BLOOD_CC=clang blood build --release`
- What each language checks at run time: Kova checks integer overflow, bounds, handles to removed entries, narrowing conversions, shift amounts and division by zero. Rust checks bounds and division by zero; integer overflow wraps, because Cargo's release profile turns overflow checks off (the ports set no profile and use no `unsafe`). Zig, built ReleaseSafe, checks integer overflow, bounds, unwrapped nulls, narrowing conversions, access to an inactive union field and division by zero. Go checks bounds, nil pointers and division by zero; integer overflow wraps. Blood checks bounds, integer overflow, shift amounts and division by zero; narrowing integer conversions wrap. C checks nothing. C++ checks nothing either: libstdc++'s assertions (`_GLIBCXX_ASSERTIONS`) are off, as in an ordinary release build.
- Target CPU: every lane builds for the baseline x86-64 instruction set (SSE2, no AVX): Kova by its release default; C, C++, Rust and Go by their toolchains' defaults (Clang `-march=x86-64`, Rust `-Ctarget-cpu=x86-64`, Go `GOAMD64=v1`), which some of the commands above also state; Zig, which targets the building machine's CPU by default, by `-Dcpu=baseline`. Blood uses `BLOOD_CPU=generic` instead of its x86-64-v3 default and the same Clang as C.
- Go runs with `GOMAXPROCS=1`, what Go itself picks on the one CPU the programs run on; its garbage collector's work still counts, as CPU time includes every thread.
- Toolchains: clang version 21.1.8 (Fedora 21.1.8-6.fc43), libstdc++ 15 (20260722), rustc 1.98.0 (88d9e12ae 2026-08-18), cargo 1.98.0 (797e8a9bc 2026-08-05), go version go1.26.10-X:nodwarf5 linux/amd64, zig 0.17.1 (LLVM 22.1.8), blood 0.0.26 (#9278c48e, store vintage #33f2e756), ldd (GNU libc) 2.42.
- Host: AMD Ryzen 5 8600G w/ Radeon 760M Graphics; Linux 7.2.13-100.fc43.x86_64; timing CPU 5, governor powersave, 2.38–5.08 GHz; shared host, bench mode (isolated CPU, cache and memory bandwidth); test jobs held.
- Load at the start of timing: load average: 1.25, 0.81, 0.71; at the end: load average: 1.04, 0.91, 0.77; highest 1-minute load during timing 1.25 on 12 CPUs.
- Free 2 MiB blocks (order 9 and up in `/proc/buddyinfo`) at the start of timing, after bench mode compacted memory: 4,832; at the end: 4,818. Fewer than 512 reads as fragmented.

## Between rounds

Each language's wall time relative to Kova's, computed from each round alone: the lowest and highest of the 3 rounds, rounded outwards, and what they say. Where they span 1.0×, the difference is too close to call.

| Workload | C / Kova | C++ / Kova | Rust / Kova | Zig / Kova | Go / Kova | Blood / Kova |
| --- | --- | --- | --- | --- | --- | --- |
| `sort` | 3.59–3.64×<br>Kova faster | 2.21–2.23×<br>Kova faster | 0.90–0.92×<br>Kova slower | 2.24–2.28×<br>Kova faster | 5.67–5.79×<br>Kova faster | 1.45–1.50×<br>Kova faster |
| `map` | 1.31–1.36×<br>Kova faster | 3.11–3.17×<br>Kova faster | 2.10–2.17×<br>Kova faster | 1.35–1.38×<br>Kova faster | 2.03–2.05×<br>Kova faster | 1.07–1.12×<br>Kova faster |
| `lru` | 0.64–0.68×<br>Kova slower | 1.03–1.10×<br>Kova faster | 1.06–1.15×<br>Kova faster | 2.03–2.17×<br>Kova faster | 1.11–1.19×<br>Kova faster | 1.61–1.73×<br>Kova faster |
| `trees` | 1.14–1.18×<br>Kova faster | 1.71–1.77×<br>Kova faster | 1.32–1.40×<br>Kova faster | 1.09–1.14×<br>Kova faster | 2.77–2.83×<br>Kova faster | 2.07–2.17×<br>Kova faster |
| `sieve` | 1.07–1.11×<br>Kova faster | 0.48–0.50×<br>Kova slower | 1.09–1.13×<br>Kova faster | 0.43–0.45×<br>Kova slower | 1.05–1.09×<br>Kova faster | 1.14–1.16×<br>Kova faster |
| `raytrace` | 1.00–1.08×<br>Kova faster | 1.00–1.07×<br>Kova faster | 0.99–1.06×<br>too close to call | 0.97–1.02×<br>too close to call | 1.91–2.04×<br>Kova faster | 0.98–1.07×<br>too close to call |
| `nbody` | 0.88–0.92×<br>Kova slower | 0.89–0.94×<br>Kova slower | 0.60–0.63×<br>Kova slower | 0.60–0.63×<br>Kova slower | 0.97–1.02×<br>too close to call | 0.92–0.98×<br>Kova slower |
| `spectralnorm` | 0.96–0.99×<br>Kova slower | 1.02–1.04×<br>Kova faster | 1.02–1.06×<br>Kova faster | 0.96–0.98×<br>Kova slower | 1.04–1.05×<br>Kova faster | 0.96–0.98×<br>Kova slower |
| `mandelbrot` | 0.95–0.98×<br>Kova slower | 0.97–0.98×<br>Kova slower | 1.03–1.07×<br>Kova faster | 0.96–0.99×<br>Kova slower | 1.05–1.07×<br>Kova faster | 0.95–0.99×<br>Kova slower |

## User and system time

Medians of the 3 rounds. Kova's heap asks for transparent huge pages; on a host short of free 2 MiB blocks, Kova rows pay direct compaction as system time. "Full run" is the lowest and highest system share of one round in the project's full benchmark run of 2026-12-11 (commit `8ad490cad`); a share more than 2 percentage points above its highest is bold: read that row as inflated.

| Workload | Lane | User (ms) | System (ms) | System share | Full run |
| --- | --- | --- | --- | --- | --- |
| `sort-main` | Kova | 351.9 | 23.8 | 6.3% | 4.4%–5.1% |
| `sort-main` | C | 1,291.2 | 71.7 | 5.3% | 8.5%–10.2% |
| `sort-main` | C++ | 808.3 | 28.9 | 3.5% | — |
| `sort-main` | Rust | 312.2 | 28.8 | 8.4% | 10.0%–11.9% |
| `sort-main` | Zig | 821.8 | 32.7 | 3.8% | — |
| `sort-main` | Go | 2,038.2 | 108.3 | 5.0% | 5.7%–8.0% |
| `sort-main` | Blood | 504.8 | 47.9 | 8.7% | — |
| `map-main` | Kova | 276.5 | 8.0 | 2.8% | 2.4%–3.3% |
| `map-main` | C | 300.8 | 79.7 | **21.0%** | 10.3%–13.5% |
| `map-main` | C++ | 840.7 | 55.7 | 6.3% | — |
| `map-main` | Rust | 545.0 | 64.7 | 10.6% | 9.4%–11.4% |
| `map-main` | Zig | 320.7 | 66.7 | 17.2% | — |
| `map-main` | Go | 536.3 | 43.8 | 7.5% | 6.2%–9.8% |
| `map-main` | Blood | 263.3 | 49.8 | 15.9% | — |
| `lru-main` | Kova | 381.7 | 2.0 | 0.5% | 0.0%–0.4% |
| `lru-main` | C | 250.4 | 4.0 | 1.6% | 0.5%–1.3% |
| `lru-main` | C++ | 409.8 | 4.0 | 1.0% | — |
| `lru-main` | Rust | 420.4 | 6.0 | 1.4% | 1.3%–1.3% |
| `lru-main` | Zig | 810.7 | 5.0 | 0.6% | — |
| `lru-main` | Go | 441.7 | 6.9 | 1.6% | 1.0%–1.2% |
| `lru-main` | Blood | 634.2 | 6.9 | 1.1% | — |
| `trees-main` | Kova | 715.3 | 2.0 | 0.3% | 0.2%–0.7% |
| `trees-main` | C | 817.8 | 14.9 | 1.8% | 1.6%–2.2% |
| `trees-main` | C++ | 1,239.9 | 17.9 | 1.4% | — |
| `trees-main` | Rust | 966.9 | 14.9 | 1.5% | 1.3%–2.0% |
| `trees-main` | Zig | 792.6 | 8.9 | 1.1% | — |
| `trees-main` | Go | 1,960.3 | 32.8 | 1.6% | 1.5%–2.2% |
| `trees-main` | Blood | 1,431.3 | 101.5 | 6.6% | — |
| `sieve-main` | Kova | 902.9 | 3.0 | 0.3% | 0.1%–0.3% |
| `sieve-main` | C | 902.2 | 79.5 | 8.1% | 8.1%–8.9% |
| `sieve-main` | C++ | 434.5 | 6.0 | 1.4% | — |
| `sieve-main` | Rust | 926.0 | 76.7 | 7.6% | 8.3%–9.0% |
| `sieve-main` | Zig | 391.0 | 8.9 | 2.2% | — |
| `sieve-main` | Go | 930.4 | 38.8 | 4.0% | 4.1%–4.5% |
| `sieve-main` | Blood | 963.9 | 78.6 | 7.6% | — |
| `raytrace-main` | Kova | 218.0 | 0.0 | 0.0% | 0.0%–0.4% |
| `raytrace-main` | C | 228.9 | 0.0 | 0.0% | 0.0%–0.4% |
| `raytrace-main` | C++ | 228.8 | 0.0 | 0.0% | — |
| `raytrace-main` | Rust | 228.1 | 0.0 | 0.0% | 0.0%–0.4% |
| `raytrace-main` | Zig | 219.9 | 0.0 | 0.0% | — |
| `raytrace-main` | Go | 436.1 | 1.0 | 0.2% | 0.2%–0.4% |
| `raytrace-main` | Blood | 225.6 | 0.0 | 0.0% | — |
| `nbody-main` | Kova | 295.5 | 0.0 | 0.0% | 0.0%–0.3% |
| `nbody-main` | C | 268.5 | 0.0 | 0.0% | 0.0%–0.4% |
| `nbody-main` | C++ | 274.1 | 1.0 | 0.4% | — |
| `nbody-main` | Rust | 182.3 | 1.0 | 0.5% | 0.0%–0.5% |
| `nbody-main` | Zig | 178.0 | 0.0 | 0.0% | — |
| `nbody-main` | Go | 291.6 | 1.0 | 0.3% | 0.3%–0.7% |
| `nbody-main` | Blood | 280.5 | 0.0 | 0.0% | — |
| `spectralnorm-main` | Kova | 494.1 | 0.0 | 0.0% | 0.0%–0.2% |
| `spectralnorm-main` | C | 482.7 | 0.0 | 0.0% | 0.0%–0.2% |
| `spectralnorm-main` | C++ | 509.9 | 0.0 | 0.0% | — |
| `spectralnorm-main` | Rust | 519.5 | 0.0 | 0.0% | 0.0%–0.4% |
| `spectralnorm-main` | Zig | 482.1 | 0.0 | 0.0% | — |
| `spectralnorm-main` | Go | 515.7 | 1.0 | 0.2% | 0.2%–0.4% |
| `spectralnorm-main` | Blood | 482.6 | 0.0 | 0.0% | — |
| `mandelbrot-main` | Kova | 519.6 | 1.0 | 0.2% | 0.4%–0.8% |
| `mandelbrot-main` | C | 497.4 | 4.0 | 0.8% | 0.0%–0.2% |
| `mandelbrot-main` | C++ | 508.6 | 2.0 | 0.4% | — |
| `mandelbrot-main` | Rust | 546.9 | 1.0 | 0.2% | 0.0%–0.7% |
| `mandelbrot-main` | Zig | 505.5 | 3.0 | 0.6% | — |
| `mandelbrot-main` | Go | 548.1 | 1.0 | 0.2% | 0.4%–0.7% |
| `mandelbrot-main` | Blood | 507.6 | 0.0 | 0.0% | — |
