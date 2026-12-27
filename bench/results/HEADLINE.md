# Kova runtime headline

**Date:** 2026-12-27 · **Benchmark checkout:** `5b860aa3ea84377833562831dee6632e0c18d2d4` · **Compiler:** `9877d425a` (release) · **Host:** AMD Ryzen 5 8600G w/ Radeon 760M Graphics (Linux 7.2.13-100.fc43.x86_64), shared host.

Wall time, CPU time (user plus system) and peak memory of the same programs in Kova and in hand-written C, C++, Rust, Zig and Go, on all 9 single-input workloads with a hand-written C port: `sort-main`, `map-main`, `lru-main`, `trees-main`, `sieve-main`, `raytrace-main`, `nbody-main`, `spectralnorm-main`, `mandelbrot-main`. Every table uses this set, chosen by which ports exist, not by any result. The full results (`bench/RESULTS.md`) also compare Kova with Rust and Go on workloads that have no C port.

Every program was built in this session and timed on one CPU. Each workload ran one untimed output check per program, then 3 rounds back to back; a round runs the six programs once, in an order that rotates from round to round, and checks each output.

**Warning:** System time above the full run's highest round on `map-main` C.

## Ratios

The figures to compare between machines are these: each language's wall time relative to Kova's, all six measured on the same CPU in the same session. Absolute times, in the tables below, depend on the CPU. Each figure is the geometric mean of the workloads' ratios, the last row of [Wall time](#wall-time), so a workload at 2× Kova's time and one at 0.5× cancel out. Its range is the same mean of their lowest and of their highest round, from [Between rounds](#between-rounds). The counts say on how many workloads Kova is faster or slower in every round.

- C: 1.09× Kova's wall time, the geometric mean of 9 workloads (rounds 1.06–1.11×); Kova is faster on 5 of 9, slower on 4 and too close to call on 0.
- C++: 1.15× Kova's wall time, the geometric mean of 9 workloads (rounds 1.13–1.17×); Kova is faster on 5 of 9, slower on 3 and too close to call on 1.
- Rust: 1.03× Kova's wall time, the geometric mean of 9 workloads (rounds 1.01–1.06×); Kova is faster on 6 of 9, slower on 3 and too close to call on 0.
- Zig: 1.01× Kova's wall time, the geometric mean of 9 workloads (rounds 0.99–1.03×), too close to call; Kova is faster on 5 of 9, slower on 3 and too close to call on 1.
- Go: 1.55× Kova's wall time, the geometric mean of 9 workloads (rounds 1.52–1.57×); Kova is faster on 7 of 9, slower on 1 and too close to call on 1.

## Wall time

Each program's elapsed time, the median of the 3 rounds; in brackets, that time relative to Kova's. Lower is better; the lowest in each row is bold. The last row is the geometric mean of each language's ratios over the workloads.

| Workload | Kova | C | C++ | Rust | Zig | Go |
| --- | --- | --- | --- | --- | --- | --- |
| `sort` | 559 ms<br>(1×) | 1,362 ms<br>(2.44×) | 848 ms<br>(1.52×) | **346 ms**<br>(0.62×) | 858 ms<br>(1.54×) | 2,185 ms<br>(3.91×) |
| `map` | **300 ms**<br>(1×) | 386 ms<br>(1.29×) | 894 ms<br>(2.98×) | 615 ms<br>(2.05×) | 392 ms<br>(1.31×) | 580 ms<br>(1.94×) |
| `lru` | 458 ms<br>(1×) | **262 ms**<br>(0.57×) | 424 ms<br>(0.92×) | 438 ms<br>(0.96×) | 837 ms<br>(1.83×) | 463 ms<br>(1.01×) |
| `trees` | **727 ms**<br>(1×) | 839 ms<br>(1.15×) | 1,250 ms<br>(1.72×) | 954 ms<br>(1.31×) | 800 ms<br>(1.10×) | 2,029 ms<br>(2.79×) |
| `sieve` | 898 ms<br>(1×) | 987 ms<br>(1.10×) | 450 ms<br>(0.50×) | 1,003 ms<br>(1.12×) | **399 ms**<br>(0.44×) | 965 ms<br>(1.07×) |
| `raytrace` | **218 ms**<br>(1×) | 237 ms<br>(1.09×) | 230 ms<br>(1.06×) | 234 ms<br>(1.08×) | 223 ms<br>(1.02×) | 449 ms<br>(2.06×) |
| `nbody` | 297 ms<br>(1×) | 269 ms<br>(0.91×) | 271 ms<br>(0.91×) | 184 ms<br>(0.62×) | **179 ms**<br>(0.60×) | 292 ms<br>(0.98×) |
| `spectralnorm` | 491 ms<br>(1×) | **481 ms**<br>(0.98×) | 515 ms<br>(1.05×) | 515 ms<br>(1.05×) | 486 ms<br>(0.99×) | 519 ms<br>(1.06×) |
| `mandelbrot` | 521 ms<br>(1×) | **505 ms**<br>(0.97×) | 509 ms<br>(0.98×) | 544 ms<br>(1.04×) | 506 ms<br>(0.97×) | 550 ms<br>(1.06×) |
| Geometric mean | **1×** | 1.09× | 1.15× | 1.03× | 1.01× | 1.55× |

Differences under 2% are within the spread between rounds: see [Between rounds](#between-rounds).

## CPU time

Median user plus system time, including all threads. Ratios here use Kova’s CPU time.

| Workload | Kova | C | C++ | Rust | Zig | Go |
| --- | --- | --- | --- | --- | --- | --- |
| `sort` | 557 ms<br>(1×) | 1,357 ms<br>(2.44×) | 846 ms<br>(1.52×) | **345 ms**<br>(0.62×) | 856 ms<br>(1.54×) | 2,178 ms<br>(3.91×) |
| `map` | **298 ms**<br>(1×) | 384 ms<br>(1.29×) | 891 ms<br>(2.99×) | 612 ms<br>(2.05×) | 391 ms<br>(1.31×) | 578 ms<br>(1.94×) |
| `lru` | 457 ms<br>(1×) | **261 ms**<br>(0.57×) | 422 ms<br>(0.92×) | 437 ms<br>(0.96×) | 835 ms<br>(1.83×) | 461 ms<br>(1.01×) |
| `trees` | **725 ms**<br>(1×) | 837 ms<br>(1.15×) | 1,247 ms<br>(1.72×) | 951 ms<br>(1.31×) | 798 ms<br>(1.10×) | 2,022 ms<br>(2.79×) |
| `sieve` | 895 ms<br>(1×) | 983 ms<br>(1.10×) | 448 ms<br>(0.50×) | 999 ms<br>(1.12×) | **398 ms**<br>(0.44×) | 961 ms<br>(1.07×) |
| `raytrace` | **217 ms**<br>(1×) | 236 ms<br>(1.09×) | 229 ms<br>(1.06×) | 234 ms<br>(1.08×) | 222 ms<br>(1.02×) | 448 ms<br>(2.06×) |
| `nbody` | 296 ms<br>(1×) | 269 ms<br>(0.91×) | 271 ms<br>(0.91×) | 183 ms<br>(0.62×) | **178 ms**<br>(0.60×) | 291 ms<br>(0.98×) |
| `spectralnorm` | 490 ms<br>(1×) | **480 ms**<br>(0.98×) | 514 ms<br>(1.05×) | 514 ms<br>(1.05×) | 485 ms<br>(0.99×) | 514 ms<br>(1.05×) |
| `mandelbrot` | 518 ms<br>(1×) | **502 ms**<br>(0.97×) | 506 ms<br>(0.98×) | 541 ms<br>(1.04×) | **502 ms**<br>(0.97×) | 546 ms<br>(1.06×) |
| Geometric mean | **1×** | 1.09× | 1.15× | 1.03× | 1.01× | 1.55× |

## Peak memory

Each program's peak resident memory (max RSS), the median of the 3 rounds; in brackets, relative to Kova's. Lower is better; the lowest in each row is bold. Where every program of a workload stays under 4 MiB, it holds almost no data and its peak is the process's own baseline (loader, C library, stack): those workloads share one row, with each language's lowest and highest value and ratio. Kova, Zig and Go programs are linked statically; C, C++ and Rust programs load the C library (and C++ its standard library) at startup, which adds to their baseline. The geometric mean counts every workload.

| Workload | Kova | C | C++ | Rust | Zig | Go |
| --- | --- | --- | --- | --- | --- | --- |
| `sort` | 124 MiB<br>(1×) | 154 MiB<br>(1.24×) | 80.0 MiB<br>(0.64×) | 78.5 MiB<br>(0.63×) | **76.9 MiB**<br>(0.62×) | 289 MiB<br>(2.33×) |
| `map` | **84.0 MiB**<br>(1×) | 106 MiB<br>(1.26×) | 102 MiB<br>(1.22×) | 118 MiB<br>(1.41×) | 118 MiB<br>(1.40×) | 110 MiB<br>(1.31×) |
| `lru` | 11.4 MiB<br>(1×) | **8.25 MiB**<br>(0.72×) | 10.6 MiB<br>(0.92×) | 12.9 MiB<br>(1.13×) | 9.50 MiB<br>(0.83×) | 10.4 MiB<br>(0.91×) |
| `trees` | 32.3 MiB<br>(1×) | 34.0 MiB<br>(1.05×) | 35.7 MiB<br>(1.10×) | 34.1 MiB<br>(1.05×) | **16.7 MiB**<br>(0.52×) | 47.0 MiB<br>(1.45×) |
| `sieve` | 48.2 MiB<br>(1×) | 49.5 MiB<br>(1.03×) | 9.75 MiB<br>(0.20×) | 49.7 MiB<br>(1.03×) | **6.55 MiB**<br>(0.14×) | 97.9 MiB<br>(2.03×) |
| `spectralnorm` | 0.809 MiB<br>(1×) | 2.18 MiB<br>(2.70×) | 4.20 MiB<br>(5.20×) | 2.21 MiB<br>(2.73×) | **0.723 MiB**<br>(0.89×) | 2.02 MiB<br>(2.49×) |
| `raytrace`, `nbody`, `mandelbrot` | 0.723–0.828 MiB<br>(1×) | 1.91–2.11 MiB<br>(2.30–2.92×) | 3.67–3.98 MiB<br>(4.42–5.36×) | 2.08–2.20 MiB<br>(2.65–3.02×) | 0.723–0.879 MiB<br>(0.94–1.22×) | 1.83–3.11 MiB<br>(2.39–3.76×) |
| Geometric mean | 1× | 1.57× | 1.67× | 1.59× | **0.72×** | 2.00× |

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
- Host: AMD Ryzen 5 8600G w/ Radeon 760M Graphics; Linux 7.2.13-100.fc43.x86_64; timing CPU 5, governor powersave, 2.38–5.08 GHz; shared host, bench mode (isolated CPU, cache and memory bandwidth).
- Load at the start of timing: load average: 1.36, 1.43, 1.49; at the end: load average: 1.21, 1.35, 1.45; highest 1-minute load during timing 1.49 on 12 CPUs.
- Free 2 MiB blocks (order 9 and up in `/proc/buddyinfo`) at the start of timing, after bench mode compacted memory: 1,017; at the end: 1,016. Fewer than 512 reads as fragmented.

## Between rounds

Each language's wall time relative to Kova's, computed from each round alone: the lowest and highest of the 3 rounds, rounded outwards, and what they say. Where they span 1.0×, the difference is too close to call.

| Workload | C / Kova | C++ / Kova | Rust / Kova | Zig / Kova | Go / Kova |
| --- | --- | --- | --- | --- | --- |
| `sort` | 2.42–2.47×<br>Kova faster | 1.51–1.59×<br>Kova faster | 0.61–0.64×<br>Kova slower | 1.52–1.62×<br>Kova faster | 3.91–3.94×<br>Kova faster |
| `map` | 1.21–1.33×<br>Kova faster | 2.92–2.99×<br>Kova faster | 2.03–2.08×<br>Kova faster | 1.28–1.33×<br>Kova faster | 1.90–1.94×<br>Kova faster |
| `lru` | 0.56–0.60×<br>Kova slower | 0.92–0.95×<br>Kova slower | 0.94–0.98×<br>Kova slower | 1.79–1.84×<br>Kova faster | 0.97–1.05×<br>too close to call |
| `trees` | 1.14–1.16×<br>Kova faster | 1.67–1.73×<br>Kova faster | 1.29–1.33×<br>Kova faster | 1.08–1.13×<br>Kova faster | 2.75–2.83×<br>Kova faster |
| `sieve` | 1.09–1.11×<br>Kova faster | 0.49–0.51×<br>Kova slower | 1.11–1.12×<br>Kova faster | 0.44–0.45×<br>Kova slower | 1.05–1.08×<br>Kova faster |
| `raytrace` | 1.05–1.12×<br>Kova faster | 1.05–1.07×<br>Kova faster | 1.06–1.12×<br>Kova faster | 1.02–1.03×<br>Kova faster | 2.01–2.08×<br>Kova faster |
| `nbody` | 0.89–0.93×<br>Kova slower | 0.89–0.93×<br>Kova slower | 0.60–0.64×<br>Kova slower | 0.59–0.61×<br>Kova slower | 0.96–0.99×<br>Kova slower |
| `spectralnorm` | 0.97–1.00×<br>Kova slower | 1.03–1.06×<br>Kova faster | 1.03–1.10×<br>Kova faster | 0.98–1.06×<br>too close to call | 1.05–1.06×<br>Kova faster |
| `mandelbrot` | 0.95–0.98×<br>Kova slower | 0.97–1.01×<br>too close to call | 1.04–1.09×<br>Kova faster | 0.96–0.99×<br>Kova slower | 1.05–1.07×<br>Kova faster |

## User and system time

Medians of the 3 rounds. Kova's heap asks for transparent huge pages; on a host short of free 2 MiB blocks, Kova rows pay direct compaction as system time. "Full run" is the lowest and highest system share of one round in the project's full benchmark run of 2026-12-11 (commit `8ad490cad`); a share more than 2 percentage points above its highest is bold: read that row as inflated.

| Workload | Lane | User (ms) | System (ms) | System share | Full run |
| --- | --- | --- | --- | --- | --- |
| `sort-main` | Kova | 534.7 | 21.9 | 3.9% | 4.4%–5.1% |
| `sort-main` | C | 1,292.2 | 64.7 | 4.8% | 8.5%–10.2% |
| `sort-main` | C++ | 805.8 | 30.9 | 3.7% | — |
| `sort-main` | Rust | 316.4 | 29.9 | 8.7% | 10.0%–11.9% |
| `sort-main` | Zig | 821.0 | 33.8 | 4.0% | — |
| `sort-main` | Go | 2,052.5 | 129.4 | 5.9% | 5.7%–8.0% |
| `map-main` | Kova | 287.5 | 9.9 | 3.3% | 2.4%–3.3% |
| `map-main` | C | 300.5 | 83.6 | **21.8%** | 10.3%–13.5% |
| `map-main` | C++ | 833.7 | 56.7 | 6.4% | — |
| `map-main` | Rust | 542.5 | 69.7 | 11.4% | 9.4%–11.4% |
| `map-main` | Zig | 324.7 | 66.7 | 17.1% | — |
| `map-main` | Go | 523.5 | 54.8 | 9.5% | 6.2%–9.8% |
| `lru-main` | Kova | 454.6 | 2.0 | 0.4% | 0.0%–0.4% |
| `lru-main` | C | 259.1 | 2.0 | 0.8% | 0.5%–1.3% |
| `lru-main` | C++ | 417.0 | 4.0 | 0.9% | — |
| `lru-main` | Rust | 433.9 | 5.0 | 1.1% | 1.3%–1.3% |
| `lru-main` | Zig | 831.5 | 4.0 | 0.5% | — |
| `lru-main` | Go | 452.9 | 6.9 | 1.5% | 1.0%–1.2% |
| `trees-main` | Kova | 722.9 | 3.0 | 0.4% | 0.2%–0.7% |
| `trees-main` | C | 820.8 | 15.9 | 1.9% | 1.6%–2.2% |
| `trees-main` | C++ | 1,229.9 | 14.9 | 1.2% | — |
| `trees-main` | Rust | 933.4 | 18.0 | 1.9% | 1.3%–2.0% |
| `trees-main` | Zig | 788.6 | 8.9 | 1.1% | — |
| `trees-main` | Go | 1,987.7 | 33.9 | 1.7% | 1.5%–2.2% |
| `sieve-main` | Kova | 893.0 | 4.0 | 0.4% | 0.1%–0.3% |
| `sieve-main` | C | 904.0 | 78.7 | 8.0% | 8.1%–8.9% |
| `sieve-main` | C++ | 447.2 | 2.0 | 0.4% | — |
| `sieve-main` | Rust | 921.2 | 78.7 | 7.9% | 8.3%–9.0% |
| `sieve-main` | Zig | 389.7 | 10.0 | 2.5% | — |
| `sieve-main` | Go | 921.1 | 39.8 | 4.1% | 4.1%–4.5% |
| `raytrace-main` | Kova | 216.0 | 1.0 | 0.5% | 0.0%–0.4% |
| `raytrace-main` | C | 235.3 | 1.0 | 0.4% | 0.0%–0.4% |
| `raytrace-main` | C++ | 228.4 | 1.0 | 0.4% | — |
| `raytrace-main` | Rust | 232.6 | 1.0 | 0.4% | 0.0%–0.4% |
| `raytrace-main` | Zig | 220.9 | 1.0 | 0.4% | — |
| `raytrace-main` | Go | 446.7 | 1.0 | 0.2% | 0.2%–0.4% |
| `nbody-main` | Kova | 296.2 | 0.0 | 0.0% | 0.0%–0.3% |
| `nbody-main` | C | 268.7 | 0.0 | 0.0% | 0.0%–0.4% |
| `nbody-main` | C++ | 269.7 | 1.0 | 0.4% | — |
| `nbody-main` | Rust | 182.1 | 1.0 | 0.5% | 0.0%–0.5% |
| `nbody-main` | Zig | 178.4 | 0.0 | 0.0% | — |
| `nbody-main` | Go | 290.9 | 0.0 | 0.0% | 0.3%–0.7% |
| `spectralnorm-main` | Kova | 488.8 | 0.0 | 0.0% | 0.0%–0.2% |
| `spectralnorm-main` | C | 479.6 | 0.0 | 0.0% | 0.0%–0.2% |
| `spectralnorm-main` | C++ | 512.5 | 1.0 | 0.2% | — |
| `spectralnorm-main` | Rust | 512.1 | 0.0 | 0.0% | 0.0%–0.4% |
| `spectralnorm-main` | Zig | 483.9 | 1.0 | 0.2% | — |
| `spectralnorm-main` | Go | 514.3 | 1.0 | 0.2% | 0.2%–0.4% |
| `mandelbrot-main` | Kova | 516.7 | 1.0 | 0.2% | 0.4%–0.8% |
| `mandelbrot-main` | C | 501.8 | 1.0 | 0.2% | 0.0%–0.2% |
| `mandelbrot-main` | C++ | 505.2 | 2.0 | 0.4% | — |
| `mandelbrot-main` | Rust | 539.8 | 3.0 | 0.6% | 0.0%–0.7% |
| `mandelbrot-main` | Zig | 501.2 | 2.0 | 0.4% | — |
| `mandelbrot-main` | Go | 543.3 | 4.0 | 0.7% | 0.4%–0.7% |
