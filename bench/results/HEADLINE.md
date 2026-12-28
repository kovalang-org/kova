# Kova runtime headline

**Date:** 2026-12-28 · **Benchmark checkout:** `bf75ad9b12d7e1ce80f23eb22a0245182bb5541e` · **Compiler:** `bf75ad9b1` (release) · **Host:** AMD Ryzen 5 8600G w/ Radeon 760M Graphics (Linux 7.2.13-100.fc43.x86_64), shared host.

Wall time, CPU time (user plus system) and peak memory of the same programs in Kova and in hand-written C, C++, Rust, Zig and Go, on all 9 single-input workloads with a hand-written C port: `sort-main`, `map-main`, `lru-main`, `trees-main`, `sieve-main`, `raytrace-main`, `nbody-main`, `spectralnorm-main`, `mandelbrot-main`. Every table uses this set, chosen by which ports exist, not by any result. The full results (`bench/RESULTS.md`) also compare Kova with Rust and Go on workloads that have no C port.

Every program was built in this session and timed on one CPU. Each workload ran one untimed output check per program, then 3 rounds back to back; a round runs the six programs once, in an order that rotates from round to round, and checks each output.

**Warning:** System time above the full run's highest round on `map-main` C.

## Ratios

The figures to compare between machines are these: each language's wall time relative to Kova's, all six measured on the same CPU in the same session. Absolute times, in the tables below, depend on the CPU. Each figure is the geometric mean of the workloads' ratios, the last row of [Wall time](#wall-time), so a workload at 2× Kova's time and one at 0.5× cancel out. Its range is the same mean of their lowest and of their highest round, from [Between rounds](#between-rounds). The counts say on how many workloads Kova is faster or slower in every round.

- C: 1.11× Kova's wall time, the geometric mean of 9 workloads (rounds 1.09–1.13×); Kova is faster on 6 of 9, slower on 3 and too close to call on 0.
- C++: 1.17× Kova's wall time, the geometric mean of 9 workloads (rounds 1.14–1.19×); Kova is faster on 5 of 9, slower on 3 and too close to call on 1.
- Rust: 1.04× Kova's wall time, the geometric mean of 9 workloads (rounds 1.03–1.07×); Kova is faster on 6 of 9, slower on 2 and too close to call on 1.
- Zig: 1.03× Kova's wall time, the geometric mean of 9 workloads (rounds 1.00–1.04×); Kova is faster on 4 of 9, slower on 3 and too close to call on 2.
- Go: 1.57× Kova's wall time, the geometric mean of 9 workloads (rounds 1.53–1.59×); Kova is faster on 8 of 9, slower on 0 and too close to call on 1.

## Wall time

Each program's elapsed time, the median of the 3 rounds; in brackets, that time relative to Kova's. Lower is better; the lowest in each row is bold. The last row is the geometric mean of each language's ratios over the workloads.

| Workload | Kova | C | C++ | Rust | Zig | Go |
| --- | --- | --- | --- | --- | --- | --- |
| `sort` | 541 ms<br>(1×) | 1,359 ms<br>(2.51×) | 835 ms<br>(1.54×) | **340 ms**<br>(0.63×) | 857 ms<br>(1.58×) | 2,153 ms<br>(3.98×) |
| `map` | **297 ms**<br>(1×) | 378 ms<br>(1.27×) | 893 ms<br>(3.01×) | 609 ms<br>(2.05×) | 397 ms<br>(1.34×) | 582 ms<br>(1.96×) |
| `lru` | 426 ms<br>(1×) | **259 ms**<br>(0.61×) | 424 ms<br>(0.99×) | 429 ms<br>(1.01×) | 829 ms<br>(1.94×) | 458 ms<br>(1.07×) |
| `trees` | **711 ms**<br>(1×) | 872 ms<br>(1.23×) | 1,250 ms<br>(1.76×) | 1,009 ms<br>(1.42×) | 806 ms<br>(1.13×) | 2,005 ms<br>(2.82×) |
| `sieve` | 920 ms<br>(1×) | 995 ms<br>(1.08×) | 438 ms<br>(0.48×) | 1,007 ms<br>(1.09×) | **405 ms**<br>(0.44×) | 975 ms<br>(1.06×) |
| `raytrace` | **217 ms**<br>(1×) | 230 ms<br>(1.06×) | 234 ms<br>(1.08×) | 230 ms<br>(1.06×) | 220 ms<br>(1.02×) | 441 ms<br>(2.03×) |
| `nbody` | 297 ms<br>(1×) | 280 ms<br>(0.94×) | 275 ms<br>(0.93×) | 185 ms<br>(0.63×) | **182 ms**<br>(0.61×) | 297 ms<br>(1.00×) |
| `spectralnorm` | 489 ms<br>(1×) | 497 ms<br>(1.02×) | 520 ms<br>(1.06×) | 514 ms<br>(1.05×) | **485 ms**<br>(0.99×) | 517 ms<br>(1.06×) |
| `mandelbrot` | 517 ms<br>(1×) | **504 ms**<br>(0.97×) | 510 ms<br>(0.99×) | 545 ms<br>(1.05×) | 509 ms<br>(0.98×) | 553 ms<br>(1.07×) |
| Geometric mean | **1×** | 1.11× | 1.17× | 1.04× | 1.03× | 1.57× |

Differences under 2% are within the spread between rounds: see [Between rounds](#between-rounds).

## CPU time

Median user plus system time, including all threads. Ratios here use Kova’s CPU time.

| Workload | Kova | C | C++ | Rust | Zig | Go |
| --- | --- | --- | --- | --- | --- | --- |
| `sort` | 539 ms<br>(1×) | 1,355 ms<br>(2.51×) | 832 ms<br>(1.54×) | **339 ms**<br>(0.63×) | 855 ms<br>(1.59×) | 2,146 ms<br>(3.98×) |
| `map` | **295 ms**<br>(1×) | 376 ms<br>(1.27×) | 890 ms<br>(3.01×) | 606 ms<br>(2.05×) | 395 ms<br>(1.34×) | 579 ms<br>(1.96×) |
| `lru` | 424 ms<br>(1×) | **258 ms**<br>(0.61×) | 422 ms<br>(0.99×) | 427 ms<br>(1.01×) | 826 ms<br>(1.94×) | 456 ms<br>(1.07×) |
| `trees` | **709 ms**<br>(1×) | 870 ms<br>(1.23×) | 1,246 ms<br>(1.76×) | 1,005 ms<br>(1.42×) | 803 ms<br>(1.13×) | 1,997 ms<br>(2.82×) |
| `sieve` | 916 ms<br>(1×) | 991 ms<br>(1.08×) | 436 ms<br>(0.48×) | 1,003 ms<br>(1.09×) | **404 ms**<br>(0.44×) | 971 ms<br>(1.06×) |
| `raytrace` | **216 ms**<br>(1×) | 229 ms<br>(1.06×) | 234 ms<br>(1.08×) | 229 ms<br>(1.06×) | 220 ms<br>(1.02×) | 440 ms<br>(2.03×) |
| `nbody` | 296 ms<br>(1×) | 279 ms<br>(0.94×) | 274 ms<br>(0.93×) | 185 ms<br>(0.62×) | **182 ms**<br>(0.61×) | 296 ms<br>(1.00×) |
| `spectralnorm` | 487 ms<br>(1×) | 495 ms<br>(1.02×) | 518 ms<br>(1.06×) | 513 ms<br>(1.05×) | **483 ms**<br>(0.99×) | 516 ms<br>(1.06×) |
| `mandelbrot` | 513 ms<br>(1×) | **500 ms**<br>(0.97×) | 508 ms<br>(0.99×) | 542 ms<br>(1.06×) | 505 ms<br>(0.98×) | 550 ms<br>(1.07×) |
| Geometric mean | **1×** | 1.11× | 1.17× | 1.04× | 1.03× | 1.57× |

## Peak memory

Each program's peak resident memory (max RSS), the median of the 3 rounds; in brackets, relative to Kova's. Lower is better; the lowest in each row is bold. Where every program of a workload stays under 4 MiB, it holds almost no data and its peak is the process's own baseline (loader, C library, stack): those workloads share one row, with each language's lowest and highest value and ratio. Kova, Zig and Go programs are linked statically; C, C++ and Rust programs load the C library (and C++ its standard library) at startup, which adds to their baseline. The geometric mean counts every workload.

| Workload | Kova | C | C++ | Rust | Zig | Go |
| --- | --- | --- | --- | --- | --- | --- |
| `sort` | 124 MiB<br>(1×) | 154 MiB<br>(1.24×) | 79.9 MiB<br>(0.64×) | 78.4 MiB<br>(0.63×) | **76.9 MiB**<br>(0.62×) | 232 MiB<br>(1.87×) |
| `map` | **84.0 MiB**<br>(1×) | 106 MiB<br>(1.26×) | 102 MiB<br>(1.22×) | 118 MiB<br>(1.41×) | 118 MiB<br>(1.40×) | 107 MiB<br>(1.27×) |
| `lru` | 11.4 MiB<br>(1×) | **8.30 MiB**<br>(0.73×) | 10.6 MiB<br>(0.92×) | 13.0 MiB<br>(1.13×) | 9.50 MiB<br>(0.83×) | 10.4 MiB<br>(0.91×) |
| `trees` | 32.3 MiB<br>(1×) | 34.1 MiB<br>(1.05×) | 35.7 MiB<br>(1.10×) | 34.1 MiB<br>(1.05×) | **16.7 MiB**<br>(0.52×) | 46.8 MiB<br>(1.45×) |
| `sieve` | 48.2 MiB<br>(1×) | 49.5 MiB<br>(1.03×) | 9.63 MiB<br>(0.20×) | 49.7 MiB<br>(1.03×) | **6.55 MiB**<br>(0.14×) | 97.9 MiB<br>(2.03×) |
| `nbody` | 0.812 MiB<br>(1×) | 1.93 MiB<br>(2.38×) | 4.12 MiB<br>(5.07×) | 2.08 MiB<br>(2.56×) | **0.766 MiB**<br>(0.94×) | 1.83 MiB<br>(2.25×) |
| `spectralnorm` | **0.723 MiB**<br>(1×) | 2.16 MiB<br>(2.99×) | 4.11 MiB<br>(5.69×) | 2.20 MiB<br>(3.05×) | 0.887 MiB<br>(1.23×) | 2.02 MiB<br>(2.79×) |
| `raytrace`, `mandelbrot` | 0.770–0.809 MiB<br>(1×) | 2.05–2.18 MiB<br>(2.53–2.84×) | 3.70–3.85 MiB<br>(4.57–5.00×) | 2.19–2.20 MiB<br>(2.72–2.85×) | 0.762–0.766 MiB<br>(0.94–1.00×) | 2.04–3.11 MiB<br>(2.64–3.85×) |
| Geometric mean | 1× | 1.58× | 1.68× | 1.59× | **0.72×** | 1.95× |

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
- What each language checks at run time: Kova checks integer overflow, bounds, handles to removed entries, narrowing conversions, shift amounts and division by zero. Rust checks bounds and division by zero; integer overflow wraps, because Cargo's release profile turns overflow checks off (the ports set no profile and use no `unsafe`). Zig, built ReleaseSafe, checks integer overflow, bounds, unwrapped nulls, narrowing conversions, access to an inactive union field and division by zero. Go checks bounds, nil pointers and division by zero; integer overflow wraps. C checks nothing. C++ checks nothing either: libstdc++'s assertions (`_GLIBCXX_ASSERTIONS`) are off, as in an ordinary release build.
- Target CPU: every lane builds for the baseline x86-64 instruction set (SSE2, no AVX): Kova by its release default; C, C++, Rust and Go by their toolchains' defaults (Clang `-march=x86-64`, Rust `-Ctarget-cpu=x86-64`, Go `GOAMD64=v1`), which some of the commands above also state; Zig, which targets the building machine's CPU by default, by `-Dcpu=baseline`.
- Go runs with `GOMAXPROCS=1`, what Go itself picks on the one CPU the programs run on; its garbage collector's work still counts, as CPU time includes every thread.
- Toolchains: clang version 21.1.8 (Fedora 21.1.8-6.fc43), libstdc++ 15 (20260722), rustc 1.98.0 (88d9e12ae 2026-08-18), cargo 1.98.0 (797e8a9bc 2026-08-05), go version go1.26.10-X:nodwarf5 linux/amd64, zig 0.17.1 (LLVM 22.1.8), ldd (GNU libc) 2.42.
- Host: AMD Ryzen 5 8600G w/ Radeon 760M Graphics; Linux 7.2.13-100.fc43.x86_64; timing CPU 5, governor powersave, 2.38–5.08 GHz; shared host, bench mode (isolated CPU, cache and memory bandwidth); test jobs held.
- Load at the start of timing: load average: 0.95, 0.62, 0.27; at the end: load average: 1.01, 0.79, 0.38; highest 1-minute load during timing 1.10 on 12 CPUs.
- Free 2 MiB blocks (order 9 and up in `/proc/buddyinfo`) at the start of timing, after bench mode compacted memory: 8,053; at the end: 8,028. Fewer than 512 reads as fragmented.

## Between rounds

Each language's wall time relative to Kova's, computed from each round alone: the lowest and highest of the 3 rounds, rounded outwards, and what they say. Where they span 1.0×, the difference is too close to call.

| Workload | C / Kova | C++ / Kova | Rust / Kova | Zig / Kova | Go / Kova |
| --- | --- | --- | --- | --- | --- |
| `sort` | 2.49–2.53×<br>Kova faster | 1.53–1.57×<br>Kova faster | 0.62–0.65×<br>Kova slower | 1.57–1.60×<br>Kova faster | 3.96–3.99×<br>Kova faster |
| `map` | 1.23–1.31×<br>Kova faster | 2.95–3.03×<br>Kova faster | 2.01–2.06×<br>Kova faster | 1.27–1.35×<br>Kova faster | 1.93–1.98×<br>Kova faster |
| `lru` | 0.60–0.61×<br>Kova slower | 0.95–1.01×<br>too close to call | 0.98–1.02×<br>too close to call | 1.90–1.97×<br>Kova faster | 1.06–1.08×<br>Kova faster |
| `trees` | 1.21–1.25×<br>Kova faster | 1.73–1.83×<br>Kova faster | 1.40–1.47×<br>Kova faster | 1.11–1.15×<br>Kova faster | 2.79–2.84×<br>Kova faster |
| `sieve` | 1.07–1.09×<br>Kova faster | 0.47–0.49×<br>Kova slower | 1.09–1.11×<br>Kova faster | 0.43–0.45×<br>Kova slower | 1.05–1.07×<br>Kova faster |
| `raytrace` | 1.02–1.08×<br>Kova faster | 1.02–1.11×<br>Kova faster | 1.04–1.06×<br>Kova faster | 0.98–1.03×<br>too close to call | 1.95–2.04×<br>Kova faster |
| `nbody` | 0.91–0.95×<br>Kova slower | 0.89–0.94×<br>Kova slower | 0.60–0.63×<br>Kova slower | 0.59–0.62×<br>Kova slower | 0.96–1.01×<br>too close to call |
| `spectralnorm` | 1.00–1.08×<br>Kova faster | 1.04–1.07×<br>Kova faster | 1.04–1.16×<br>Kova faster | 0.94–1.02×<br>too close to call | 1.00–1.08×<br>Kova faster |
| `mandelbrot` | 0.96–0.98×<br>Kova slower | 0.97–0.99×<br>Kova slower | 1.04–1.07×<br>Kova faster | 0.97–0.99×<br>Kova slower | 1.04–1.09×<br>Kova faster |

## User and system time

Medians of the 3 rounds. Kova's heap asks for transparent huge pages; on a host short of free 2 MiB blocks, Kova rows pay direct compaction as system time. "Full run" is the lowest and highest system share of one round in the project's full benchmark run of 2026-12-11 (commit `8ad490cad`); a share more than 2 percentage points above its highest is bold: read that row as inflated.

| Workload | Lane | User (ms) | System (ms) | System share | Full run |
| --- | --- | --- | --- | --- | --- |
| `sort-main` | Kova | 516.7 | 21.9 | 4.1% | 4.4%–5.1% |
| `sort-main` | C | 1,286.6 | 68.6 | 5.1% | 8.5%–10.2% |
| `sort-main` | C++ | 800.5 | 31.9 | 3.8% | — |
| `sort-main` | Rust | 304.2 | 34.8 | 10.3% | 10.0%–11.9% |
| `sort-main` | Zig | 827.2 | 26.9 | 3.1% | — |
| `sort-main` | Go | 2,031.1 | 114.5 | 5.3% | 5.7%–8.0% |
| `map-main` | Kova | 284.4 | 10.0 | 3.4% | 2.4%–3.3% |
| `map-main` | C | 300.6 | 79.6 | **21.2%** | 10.3%–13.5% |
| `map-main` | C++ | 839.2 | 50.8 | 5.7% | — |
| `map-main` | Rust | 538.7 | 67.7 | 11.2% | 9.4%–11.4% |
| `map-main` | Zig | 329.7 | 65.7 | 16.6% | — |
| `map-main` | Go | 525.7 | 51.7 | 8.9% | 6.2%–9.8% |
| `lru-main` | Kova | 424.5 | 0.0 | 0.0% | 0.0%–0.4% |
| `lru-main` | C | 255.4 | 3.0 | 1.2% | 0.5%–1.3% |
| `lru-main` | C++ | 416.9 | 5.0 | 1.2% | — |
| `lru-main` | Rust | 421.1 | 7.0 | 1.6% | 1.3%–1.3% |
| `lru-main` | Zig | 821.6 | 4.0 | 0.5% | — |
| `lru-main` | Go | 451.1 | 5.0 | 1.1% | 1.0%–1.2% |
| `trees-main` | Kova | 705.9 | 3.0 | 0.4% | 0.2%–0.7% |
| `trees-main` | C | 858.0 | 12.9 | 1.5% | 1.6%–2.2% |
| `trees-main` | C++ | 1,229.5 | 16.9 | 1.4% | — |
| `trees-main` | Rust | 995.3 | 12.0 | 1.2% | 1.3%–2.0% |
| `trees-main` | Zig | 795.5 | 9.9 | 1.2% | — |
| `trees-main` | Go | 1,968.4 | 31.9 | 1.6% | 1.5%–2.2% |
| `sieve-main` | Kova | 914.4 | 2.0 | 0.2% | 0.1%–0.3% |
| `sieve-main` | C | 909.3 | 81.6 | 8.2% | 8.1%–8.9% |
| `sieve-main` | C++ | 430.0 | 5.9 | 1.4% | — |
| `sieve-main` | Rust | 923.3 | 79.6 | 7.9% | 8.3%–9.0% |
| `sieve-main` | Zig | 397.7 | 6.0 | 1.5% | — |
| `sieve-main` | Go | 931.1 | 41.8 | 4.3% | 4.1%–4.5% |
| `raytrace-main` | Kova | 216.3 | 0.0 | 0.0% | 0.0%–0.4% |
| `raytrace-main` | C | 228.8 | 0.0 | 0.0% | 0.0%–0.4% |
| `raytrace-main` | C++ | 231.6 | 1.0 | 0.4% | — |
| `raytrace-main` | Rust | 228.2 | 1.0 | 0.4% | 0.0%–0.4% |
| `raytrace-main` | Zig | 219.6 | 0.0 | 0.0% | — |
| `raytrace-main` | Go | 438.9 | 1.0 | 0.2% | 0.2%–0.4% |
| `nbody-main` | Kova | 295.7 | 0.0 | 0.0% | 0.0%–0.3% |
| `nbody-main` | C | 277.7 | 1.0 | 0.4% | 0.0%–0.4% |
| `nbody-main` | C++ | 272.9 | 0.0 | 0.0% | — |
| `nbody-main` | Rust | 183.7 | 1.0 | 0.5% | 0.0%–0.5% |
| `nbody-main` | Zig | 180.6 | 0.0 | 0.0% | — |
| `nbody-main` | Go | 295.0 | 2.0 | 0.7% | 0.3%–0.7% |
| `spectralnorm-main` | Kova | 486.4 | 1.0 | 0.2% | 0.0%–0.2% |
| `spectralnorm-main` | C | 494.4 | 0.0 | 0.0% | 0.0%–0.2% |
| `spectralnorm-main` | C++ | 518.4 | 0.0 | 0.0% | — |
| `spectralnorm-main` | Rust | 511.8 | 1.0 | 0.2% | 0.0%–0.4% |
| `spectralnorm-main` | Zig | 482.4 | 1.0 | 0.2% | — |
| `spectralnorm-main` | Go | 514.6 | 1.0 | 0.2% | 0.2%–0.4% |
| `mandelbrot-main` | Kova | 511.4 | 3.0 | 0.6% | 0.4%–0.8% |
| `mandelbrot-main` | C | 499.3 | 2.0 | 0.4% | 0.0%–0.2% |
| `mandelbrot-main` | C++ | 505.7 | 2.0 | 0.4% | — |
| `mandelbrot-main` | Rust | 540.2 | 1.0 | 0.2% | 0.0%–0.7% |
| `mandelbrot-main` | Zig | 502.4 | 3.0 | 0.6% | — |
| `mandelbrot-main` | Go | 548.7 | 5.0 | 0.9% | 0.4%–0.7% |
