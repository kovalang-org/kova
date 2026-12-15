# Kova runtime headline

**Date:** 2026-12-15 · **Benchmark checkout:** `f2ba756f260a0008cfb280f59eec304422ea35c1` · **Compiler:** `f2ba756f2` (ReleaseFast) · **Host:** AMD Ryzen 5 8600G w/ Radeon 760M Graphics (Linux 7.2.13-100.fc43.x86_64), shared host.

CPU time (user plus system, not wall time) and peak memory of the same programs in Kova and in hand-written C, C++, Rust, Zig and Go, on all 9 single-input workloads with a hand-written C port: `sort-main`, `map-main`, `lru-main`, `trees-main`, `sieve-main`, `raytrace-main`, `nbody-main`, `spectralnorm-main`, `mandelbrot-main`. Every table uses this set, chosen by which ports exist, not by any result. The full results (`bench/RESULTS.md`) also compare Kova with Rust and Go on workloads that have no C port.

Every program was built and timed in this session, on one CPU. Each workload ran one untimed output check per program, then 3 rounds back to back; a round runs the six programs once, in an order that rotates from round to round, and checks each output.

**Warning:** System time above the full run's highest round on `map-main` C.

## Ratios

The figures to compare between machines are these: each language's CPU time relative to Kova's, all six measured on the same CPU in the same session. Absolute times, in the tables below, depend on the CPU. Each figure is the geometric mean of the workloads' ratios, the last row of [CPU time](#cpu-time), so a workload at 2× Kova's time and one at 0.5× cancel out. Its range is the same mean of their lowest and of their highest round, from [Between rounds](#between-rounds). The counts say on how many workloads Kova is faster or slower in every round.

- C: 1.07× Kova's CPU time, the geometric mean of 9 workloads (rounds 1.05–1.09×); Kova is faster on 5 of 9, slower on 3 and too close to call on 1.
- C++: 1.14× Kova's CPU time, the geometric mean of 9 workloads (rounds 1.12–1.16×); Kova is faster on 5 of 9, slower on 3 and too close to call on 1.
- Rust: 1.02× Kova's CPU time, the geometric mean of 9 workloads (rounds 1.00–1.04×); Kova is faster on 6 of 9, slower on 2 and too close to call on 1.
- Zig: 1.00× Kova's CPU time, the geometric mean of 9 workloads (rounds 0.98–1.02×), too close to call; Kova is faster on 6 of 9, slower on 3 and too close to call on 0.
- Go: 1.53× Kova's CPU time, the geometric mean of 9 workloads (rounds 1.51–1.56×); Kova is faster on 8 of 9, slower on 1 and too close to call on 0.

## CPU time

Each program's CPU time, the median of the 3 rounds; in brackets, that time relative to Kova's. Lower is better; the lowest in each row is bold. The last row is the geometric mean of each language's ratios over the workloads.

| Workload | Kova | C | C++ | Rust | Zig | Go |
| --- | --- | --- | --- | --- | --- | --- |
| `sort` | 583 ms<br>(1×) | 1,359 ms<br>(2.33×) | 844 ms<br>(1.45×) | **338 ms**<br>(0.58×) | 867 ms<br>(1.49×) | 2,172 ms<br>(3.72×) |
| `map` | **320 ms**<br>(1×) | 378 ms<br>(1.18×) | 896 ms<br>(2.80×) | 619 ms<br>(1.94×) | 385 ms<br>(1.20×) | 588 ms<br>(1.84×) |
| `lru` | 429 ms<br>(1×) | **261 ms**<br>(0.61×) | 426 ms<br>(0.99×) | 436 ms<br>(1.02×) | 824 ms<br>(1.92×) | 460 ms<br>(1.07×) |
| `trees` | **717 ms**<br>(1×) | 841 ms<br>(1.17×) | 1,255 ms<br>(1.75×) | 963 ms<br>(1.34×) | 808 ms<br>(1.13×) | 2,000 ms<br>(2.79×) |
| `sieve` | 917 ms<br>(1×) | 1,002 ms<br>(1.09×) | 448 ms<br>(0.49×) | 1,024 ms<br>(1.12×) | **396 ms**<br>(0.43×) | 986 ms<br>(1.08×) |
| `raytrace` | **218 ms**<br>(1×) | 229 ms<br>(1.05×) | 228 ms<br>(1.05×) | 229 ms<br>(1.05×) | 224 ms<br>(1.03×) | 438 ms<br>(2.01×) |
| `nbody` | 307 ms<br>(1×) | 267 ms<br>(0.87×) | 270 ms<br>(0.88×) | 186 ms<br>(0.61×) | **178 ms**<br>(0.58×) | 290 ms<br>(0.95×) |
| `spectralnorm` | **477 ms**<br>(1×) | 484 ms<br>(1.01×) | 512 ms<br>(1.07×) | 510 ms<br>(1.07×) | 489 ms<br>(1.02×) | 509 ms<br>(1.07×) |
| `mandelbrot` | 523 ms<br>(1×) | **499 ms**<br>(0.95×) | 507 ms<br>(0.97×) | 545 ms<br>(1.04×) | 512 ms<br>(0.98×) | 549 ms<br>(1.05×) |
| Geometric mean | **1×** | 1.07× | 1.14× | 1.02× | **1.00×** | 1.53× |

Differences under 2% are within the spread between rounds: see [Between rounds](#between-rounds).

## Peak memory

Each program's peak resident memory (max RSS), the median of the 3 rounds; in brackets, relative to Kova's. Lower is better; the lowest in each row is bold. Where every program of a workload stays under 4 MiB, it holds almost no data and its peak is the process's own baseline (loader, C library, stack): those workloads share one row, with each language's lowest and highest value and ratio. Kova, Zig and Go programs are linked statically; C, C++ and Rust programs load the C library (and C++ its standard library) at startup, which adds to their baseline. The geometric mean counts every workload.

| Workload | Kova | C | C++ | Rust | Zig | Go |
| --- | --- | --- | --- | --- | --- | --- |
| `sort` | 126 MiB<br>(1×) | 154 MiB<br>(1.22×) | 79.9 MiB<br>(0.63×) | 78.4 MiB<br>(0.62×) | **76.9 MiB**<br>(0.61×) | 232 MiB<br>(1.84×) |
| `map` | **86.0 MiB**<br>(1×) | 106 MiB<br>(1.23×) | 102 MiB<br>(1.19×) | 118 MiB<br>(1.37×) | 118 MiB<br>(1.37×) | 109 MiB<br>(1.27×) |
| `lru` | 11.5 MiB<br>(1×) | **8.24 MiB**<br>(0.72×) | 10.6 MiB<br>(0.92×) | 12.9 MiB<br>(1.13×) | 9.50 MiB<br>(0.83×) | 10.4 MiB<br>(0.91×) |
| `trees` | 34.2 MiB<br>(1×) | 33.9 MiB<br>(0.99×) | 35.7 MiB<br>(1.04×) | 34.1 MiB<br>(1.00×) | **16.7 MiB**<br>(0.49×) | 45.8 MiB<br>(1.34×) |
| `sieve` | 48.2 MiB<br>(1×) | 49.4 MiB<br>(1.03×) | 9.71 MiB<br>(0.20×) | 49.7 MiB<br>(1.03×) | **6.55 MiB**<br>(0.14×) | 97.9 MiB<br>(2.03×) |
| `nbody` | 2.19 MiB<br>(1×) | 2.05 MiB<br>(0.94×) | 4.12 MiB<br>(1.89×) | 2.06 MiB<br>(0.94×) | **0.723 MiB**<br>(0.33×) | 1.83 MiB<br>(0.84×) |
| `spectralnorm` | 2.25 MiB<br>(1×) | 2.12 MiB<br>(0.94×) | 4.11 MiB<br>(1.83×) | 2.14 MiB<br>(0.95×) | **0.766 MiB**<br>(0.34×) | 2.02 MiB<br>(0.90×) |
| `raytrace`, `mandelbrot` | 2.18–2.19 MiB<br>(1×) | 2.05–2.11 MiB<br>(0.94–0.97×) | 3.83–3.86 MiB<br>(1.75–1.77×) | 2.14–2.18 MiB<br>(0.97–1.01×) | 0.723–0.770 MiB<br>(0.33–0.36×) | 2.04–3.11 MiB<br>(0.93–1.43×) |
| Geometric mean | 1× | 0.99× | 1.05× | 0.98× | **0.44×** | 1.21× |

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
- Load at the start of timing: load average: 2.60, 1.58, 1.42; at the end: load average: 1.26, 1.39, 1.37; highest 1-minute load during timing 2.60 on 12 CPUs.
- Free 2 MiB blocks (order 9 and up in `/proc/buddyinfo`) at the start of timing, after bench mode compacted memory: 1,131; at the end: 1,136. Fewer than 512 reads as fragmented.

## Between rounds

Each language's time relative to Kova's, computed from each round alone: the lowest and highest of the 3 rounds, rounded outwards, and what they say. Where they span 1.0×, the difference is too close to call.

| Workload | C / Kova | C++ / Kova | Rust / Kova | Zig / Kova | Go / Kova |
| --- | --- | --- | --- | --- | --- |
| `sort` | 2.31–2.38×<br>Kova faster | 1.43–1.46×<br>Kova faster | 0.57–0.59×<br>Kova slower | 1.46–1.51×<br>Kova faster | 3.69–3.82×<br>Kova faster |
| `map` | 1.17–1.22×<br>Kova faster | 2.76–2.81×<br>Kova faster | 1.92–1.94×<br>Kova faster | 1.19–1.21×<br>Kova faster | 1.79–1.86×<br>Kova faster |
| `lru` | 0.60–0.62×<br>Kova slower | 0.97–1.01×<br>too close to call | 0.99–1.03×<br>too close to call | 1.87–1.93×<br>Kova faster | 1.05–1.10×<br>Kova faster |
| `trees` | 1.16–1.19×<br>Kova faster | 1.68–1.78×<br>Kova faster | 1.33–1.36×<br>Kova faster | 1.09–1.15×<br>Kova faster | 2.78–2.83×<br>Kova faster |
| `sieve` | 1.08–1.10×<br>Kova faster | 0.48–0.50×<br>Kova slower | 1.09–1.13×<br>Kova faster | 0.43–0.44×<br>Kova slower | 1.07–1.08×<br>Kova faster |
| `raytrace` | 1.02–1.06×<br>Kova faster | 1.02–1.07×<br>Kova faster | 1.03–1.06×<br>Kova faster | 1.00–1.06×<br>Kova faster | 1.99–2.01×<br>Kova faster |
| `nbody` | 0.84–0.88×<br>Kova slower | 0.87–0.89×<br>Kova slower | 0.59–0.63×<br>Kova slower | 0.56–0.60×<br>Kova slower | 0.92–0.98×<br>Kova slower |
| `spectralnorm` | 0.97–1.02×<br>too close to call | 1.04–1.09×<br>Kova faster | 1.03–1.08×<br>Kova faster | 1.00–1.03×<br>Kova faster | 1.03–1.09×<br>Kova faster |
| `mandelbrot` | 0.94–1.00×<br>Kova slower | 0.96–0.98×<br>Kova slower | 1.03–1.06×<br>Kova faster | 0.97–0.99×<br>Kova slower | 1.03–1.08×<br>Kova faster |

## User and system time

Medians of the 3 rounds. Kova's heap asks for transparent huge pages; on a host short of free 2 MiB blocks, Kova rows pay direct compaction as system time. "Full run" is the lowest and highest system share of one round in the project's full benchmark run of 2026-12-11 (commit `8ad490cad`); a share more than 2 percentage points above its highest is bold: read that row as inflated.

| Workload | Lane | User (ms) | System (ms) | System share | Full run |
| --- | --- | --- | --- | --- | --- |
| `sort-main` | Kova | 561.0 | 21.9 | 3.8% | 4.4%–5.1% |
| `sort-main` | C | 1,291.6 | 68.7 | 5.1% | 8.5%–10.2% |
| `sort-main` | C++ | 811.3 | 32.9 | 3.9% | — |
| `sort-main` | Rust | 307.7 | 31.8 | 9.4% | 10.0%–11.9% |
| `sort-main` | Zig | 831.7 | 30.9 | 3.6% | — |
| `sort-main` | Go | 2,058.4 | 123.4 | 5.7% | 5.7%–8.0% |
| `map-main` | Kova | 312.8 | 8.0 | 2.5% | 2.4%–3.3% |
| `map-main` | C | 296.7 | 83.7 | **22.1%** | 10.3%–13.5% |
| `map-main` | C++ | 846.7 | 50.8 | 5.7% | — |
| `map-main` | Rust | 552.3 | 66.9 | 10.8% | 9.4%–11.4% |
| `map-main` | Zig | 318.6 | 66.7 | 17.3% | — |
| `map-main` | Go | 538.4 | 53.8 | 9.2% | 6.2%–9.8% |
| `lru-main` | Kova | 426.5 | 2.0 | 0.5% | 0.0%–0.4% |
| `lru-main` | C | 256.8 | 3.0 | 1.1% | 0.5%–1.3% |
| `lru-main` | C++ | 423.6 | 2.0 | 0.5% | — |
| `lru-main` | Rust | 431.9 | 4.0 | 0.9% | 1.3%–1.3% |
| `lru-main` | Zig | 820.7 | 4.0 | 0.5% | — |
| `lru-main` | Go | 454.8 | 4.9 | 1.1% | 1.0%–1.2% |
| `trees-main` | Kova | 713.3 | 3.0 | 0.4% | 0.2%–0.7% |
| `trees-main` | C | 824.9 | 15.9 | 1.9% | 1.6%–2.2% |
| `trees-main` | C++ | 1,237.8 | 16.9 | 1.3% | — |
| `trees-main` | Rust | 946.4 | 16.9 | 1.8% | 1.3%–2.0% |
| `trees-main` | Zig | 798.5 | 9.9 | 1.2% | — |
| `trees-main` | Go | 1,967.8 | 33.9 | 1.7% | 1.5%–2.2% |
| `sieve-main` | Kova | 914.8 | 2.0 | 0.2% | 0.1%–0.3% |
| `sieve-main` | C | 922.5 | 80.7 | 8.1% | 8.1%–8.9% |
| `sieve-main` | C++ | 444.2 | 5.0 | 1.1% | — |
| `sieve-main` | Rust | 940.3 | 83.7 | 8.2% | 8.3%–9.0% |
| `sieve-main` | Zig | 387.4 | 8.0 | 2.0% | — |
| `sieve-main` | Go | 945.8 | 44.8 | 4.5% | 4.1%–4.5% |
| `raytrace-main` | Kova | 218.0 | 0.0 | 0.0% | 0.0%–0.4% |
| `raytrace-main` | C | 227.1 | 1.0 | 0.4% | 0.0%–0.4% |
| `raytrace-main` | C++ | 228.1 | 0.0 | 0.0% | — |
| `raytrace-main` | Rust | 228.1 | 1.0 | 0.4% | 0.0%–0.4% |
| `raytrace-main` | Zig | 223.1 | 1.0 | 0.4% | — |
| `raytrace-main` | Go | 436.8 | 1.0 | 0.2% | 0.2%–0.4% |
| `nbody-main` | Kova | 307.0 | 1.0 | 0.3% | 0.0%–0.3% |
| `nbody-main` | C | 267.1 | 0.0 | 0.0% | 0.0%–0.4% |
| `nbody-main` | C++ | 269.0 | 0.0 | 0.0% | — |
| `nbody-main` | Rust | 186.1 | 0.0 | 0.0% | 0.0%–0.5% |
| `nbody-main` | Zig | 176.8 | 1.0 | 0.6% | — |
| `nbody-main` | Go | 290.1 | 1.0 | 0.3% | 0.3%–0.7% |
| `spectralnorm-main` | Kova | 477.4 | 0.0 | 0.0% | 0.0%–0.2% |
| `spectralnorm-main` | C | 483.9 | 0.0 | 0.0% | 0.0%–0.2% |
| `spectralnorm-main` | C++ | 512.4 | 1.0 | 0.2% | — |
| `spectralnorm-main` | Rust | 508.9 | 1.0 | 0.2% | 0.0%–0.4% |
| `spectralnorm-main` | Zig | 488.0 | 1.0 | 0.2% | — |
| `spectralnorm-main` | Go | 509.3 | 1.0 | 0.2% | 0.2%–0.4% |
| `mandelbrot-main` | Kova | 519.9 | 2.0 | 0.4% | 0.4%–0.8% |
| `mandelbrot-main` | C | 497.0 | 2.0 | 0.4% | 0.0%–0.2% |
| `mandelbrot-main` | C++ | 505.2 | 2.0 | 0.4% | — |
| `mandelbrot-main` | Rust | 544.1 | 4.0 | 0.7% | 0.0%–0.7% |
| `mandelbrot-main` | Zig | 509.0 | 3.0 | 0.6% | — |
| `mandelbrot-main` | Go | 546.7 | 2.0 | 0.4% | 0.4%–0.7% |
