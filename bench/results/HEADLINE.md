# Kova runtime headline

**Date:** 2026-12-24 · **Benchmark checkout:** `f82522efa3666c89974b23a789d77c0d0e5f2cc9` · **Compiler:** `1b049660b` (release) · **Host:** AMD Ryzen 5 8600G w/ Radeon 760M Graphics (Linux 7.2.13-100.fc43.x86_64), shared host.

CPU time (user plus system, not wall time) and peak memory of the same programs in Kova and in hand-written C, C++, Rust, Zig and Go, on all 9 single-input workloads with a hand-written C port: `sort-main`, `map-main`, `lru-main`, `trees-main`, `sieve-main`, `raytrace-main`, `nbody-main`, `spectralnorm-main`, `mandelbrot-main`. Every table uses this set, chosen by which ports exist, not by any result. The full results (`bench/RESULTS.md`) also compare Kova with Rust and Go on workloads that have no C port.

Every program was built and timed in this session, on one CPU. Each workload ran one untimed output check per program, then 3 rounds back to back; a round runs the six programs once, in an order that rotates from round to round, and checks each output.

**Warning:** System time above the full run's highest round on `map-main` C.

## Ratios

The figures to compare between machines are these: each language's CPU time relative to Kova's, all six measured on the same CPU in the same session. Absolute times, in the tables below, depend on the CPU. Each figure is the geometric mean of the workloads' ratios, the last row of [CPU time](#cpu-time), so a workload at 2× Kova's time and one at 0.5× cancel out. Its range is the same mean of their lowest and of their highest round, from [Between rounds](#between-rounds). The counts say on how many workloads Kova is faster or slower in every round.

- C: 1.06× Kova's CPU time, the geometric mean of 9 workloads (rounds 1.04–1.07×); Kova is faster on 5 of 9, slower on 3 and too close to call on 1.
- C++: 1.13× Kova's CPU time, the geometric mean of 9 workloads (rounds 1.10–1.14×); Kova is faster on 5 of 9, slower on 4 and too close to call on 0.
- Rust: 1.00× Kova's CPU time, the geometric mean of 9 workloads (rounds 0.98–1.01×), too close to call; Kova is faster on 5 of 9, slower on 3 and too close to call on 1.
- Zig: 0.98× Kova's CPU time, the geometric mean of 9 workloads (rounds 0.96–1.00×); Kova is faster on 5 of 9, slower on 3 and too close to call on 1.
- Go: 1.51× Kova's CPU time, the geometric mean of 9 workloads (rounds 1.48–1.53×); Kova is faster on 7 of 9, slower on 1 and too close to call on 1.

## CPU time

Each program's CPU time, the median of the 3 rounds; in brackets, that time relative to Kova's. Lower is better; the lowest in each row is bold. The last row is the geometric mean of each language's ratios over the workloads.

| Workload | Kova | C | C++ | Rust | Zig | Go |
| --- | --- | --- | --- | --- | --- | --- |
| `sort` | 564 ms<br>(1×) | 1,356 ms<br>(2.40×) | 841 ms<br>(1.49×) | **337 ms**<br>(0.60×) | 851 ms<br>(1.51×) | 2,167 ms<br>(3.84×) |
| `map` | **328 ms**<br>(1×) | 381 ms<br>(1.16×) | 892 ms<br>(2.72×) | 614 ms<br>(1.87×) | 385 ms<br>(1.17×) | 584 ms<br>(1.78×) |
| `lru` | 473 ms<br>(1×) | **257 ms**<br>(0.54×) | 418 ms<br>(0.89×) | 422 ms<br>(0.89×) | 821 ms<br>(1.74×) | 472 ms<br>(1.00×) |
| `trees` | **740 ms**<br>(1×) | 842 ms<br>(1.14×) | 1,287 ms<br>(1.74×) | 956 ms<br>(1.29×) | 801 ms<br>(1.08×) | 1,993 ms<br>(2.70×) |
| `sieve` | 906 ms<br>(1×) | 990 ms<br>(1.09×) | 452 ms<br>(0.50×) | 1,006 ms<br>(1.11×) | **394 ms**<br>(0.44×) | 967 ms<br>(1.07×) |
| `raytrace` | 222 ms<br>(1×) | 230 ms<br>(1.04×) | 238 ms<br>(1.07×) | 229 ms<br>(1.03×) | **220 ms**<br>(0.99×) | 435 ms<br>(1.96×) |
| `nbody` | 301 ms<br>(1×) | 269 ms<br>(0.89×) | 269 ms<br>(0.90×) | 186 ms<br>(0.62×) | **177 ms**<br>(0.59×) | 291 ms<br>(0.97×) |
| `spectralnorm` | **478 ms**<br>(1×) | 480 ms<br>(1.00×) | 510 ms<br>(1.07×) | 509 ms<br>(1.06×) | 484 ms<br>(1.01×) | 510 ms<br>(1.07×) |
| `mandelbrot` | 540 ms<br>(1×) | **501 ms**<br>(0.93×) | 504 ms<br>(0.93×) | 541 ms<br>(1.00×) | 502 ms<br>(0.93×) | 548 ms<br>(1.01×) |
| Geometric mean | 1× | 1.06× | 1.13× | 1.00× | **0.98×** | 1.51× |

Differences under 2% are within the spread between rounds: see [Between rounds](#between-rounds).

## Peak memory

Each program's peak resident memory (max RSS), the median of the 3 rounds; in brackets, relative to Kova's. Lower is better; the lowest in each row is bold. Where every program of a workload stays under 4 MiB, it holds almost no data and its peak is the process's own baseline (loader, C library, stack): those workloads share one row, with each language's lowest and highest value and ratio. Kova, Zig and Go programs are linked statically; C, C++ and Rust programs load the C library (and C++ its standard library) at startup, which adds to their baseline. The geometric mean counts every workload.

| Workload | Kova | C | C++ | Rust | Zig | Go |
| --- | --- | --- | --- | --- | --- | --- |
| `sort` | 124 MiB<br>(1×) | 154 MiB<br>(1.24×) | 79.9 MiB<br>(0.64×) | 78.4 MiB<br>(0.63×) | **76.9 MiB**<br>(0.62×) | 232 MiB<br>(1.87×) |
| `map` | **84.0 MiB**<br>(1×) | 106 MiB<br>(1.26×) | 102 MiB<br>(1.22×) | 118 MiB<br>(1.41×) | 118 MiB<br>(1.40×) | 110 MiB<br>(1.31×) |
| `lru` | 11.4 MiB<br>(1×) | **8.30 MiB**<br>(0.73×) | 10.5 MiB<br>(0.92×) | 12.9 MiB<br>(1.13×) | 9.50 MiB<br>(0.83×) | 10.3 MiB<br>(0.90×) |
| `trees` | 32.3 MiB<br>(1×) | 34.0 MiB<br>(1.05×) | 35.7 MiB<br>(1.10×) | 34.1 MiB<br>(1.05×) | **16.7 MiB**<br>(0.52×) | 41.6 MiB<br>(1.29×) |
| `sieve` | 48.2 MiB<br>(1×) | 49.4 MiB<br>(1.03×) | 9.71 MiB<br>(0.20×) | 49.7 MiB<br>(1.03×) | **6.55 MiB**<br>(0.14×) | 97.9 MiB<br>(2.03×) |
| `nbody` | **0.766 MiB**<br>(1×) | 2.14 MiB<br>(2.80×) | 4.08 MiB<br>(5.33×) | 2.08 MiB<br>(2.72×) | **0.766 MiB**<br>(1.00×) | 1.83 MiB<br>(2.39×) |
| `spectralnorm` | 0.883 MiB<br>(1×) | 2.12 MiB<br>(2.40×) | 4.20 MiB<br>(4.76×) | 2.09 MiB<br>(2.36×) | **0.871 MiB**<br>(0.99×) | 2.02 MiB<br>(2.28×) |
| `raytrace`, `mandelbrot` | 0.723–0.723 MiB<br>(1×) | 2.03–2.07 MiB<br>(2.80–2.86×) | 3.64–3.84 MiB<br>(5.04–5.32×) | 2.17–2.18 MiB<br>(3.00–3.03×) | 0.766–0.812 MiB<br>(1.05–1.13×) | 2.04–3.11 MiB<br>(2.81–4.31×) |
| Geometric mean | 1× | 1.59× | 1.68× | 1.59× | **0.73×** | 1.93× |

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
- Load at the start of timing: load average: 1.09, 1.02, 0.56; at the end: load average: 1.09, 1.04, 0.63; highest 1-minute load during timing 1.11 on 12 CPUs.
- Free 2 MiB blocks (order 9 and up in `/proc/buddyinfo`) at the start of timing, after bench mode compacted memory: 7,515; at the end: 7,449. Fewer than 512 reads as fragmented.

## Between rounds

Each language's time relative to Kova's, computed from each round alone: the lowest and highest of the 3 rounds, rounded outwards, and what they say. Where they span 1.0×, the difference is too close to call.

| Workload | C / Kova | C++ / Kova | Rust / Kova | Zig / Kova | Go / Kova |
| --- | --- | --- | --- | --- | --- |
| `sort` | 2.31–2.41×<br>Kova faster | 1.43–1.50×<br>Kova faster | 0.57–0.62×<br>Kova slower | 1.44–1.53×<br>Kova faster | 3.68–3.86×<br>Kova faster |
| `map` | 1.15–1.17×<br>Kova faster | 2.69–2.73×<br>Kova faster | 1.86–1.89×<br>Kova faster | 1.17–1.20×<br>Kova faster | 1.75–1.79×<br>Kova faster |
| `lru` | 0.54–0.55×<br>Kova slower | 0.88–0.89×<br>Kova slower | 0.89–0.91×<br>Kova slower | 1.73–1.75×<br>Kova faster | 0.96–1.01×<br>too close to call |
| `trees` | 1.12–1.15×<br>Kova faster | 1.66–1.76×<br>Kova faster | 1.27–1.32×<br>Kova faster | 1.06–1.11×<br>Kova faster | 2.67–2.73×<br>Kova faster |
| `sieve` | 1.07–1.10×<br>Kova faster | 0.49–0.51×<br>Kova slower | 1.10–1.12×<br>Kova faster | 0.43–0.45×<br>Kova slower | 1.05–1.09×<br>Kova faster |
| `raytrace` | 1.02–1.10×<br>Kova faster | 1.02–1.10×<br>Kova faster | 1.02–1.06×<br>Kova faster | 0.98–1.04×<br>too close to call | 1.95–2.02×<br>Kova faster |
| `nbody` | 0.86–0.91×<br>Kova slower | 0.87–0.91×<br>Kova slower | 0.58–0.64×<br>Kova slower | 0.57–0.60×<br>Kova slower | 0.96–0.99×<br>Kova slower |
| `spectralnorm` | 0.99–1.02×<br>too close to call | 1.06–1.09×<br>Kova faster | 1.06–1.07×<br>Kova faster | 1.00–1.02×<br>Kova faster | 1.05–1.08×<br>Kova faster |
| `mandelbrot` | 0.91–0.94×<br>Kova slower | 0.92–0.94×<br>Kova slower | 0.99–1.01×<br>too close to call | 0.92–0.94×<br>Kova slower | 1.00–1.02×<br>Kova faster |

## User and system time

Medians of the 3 rounds. Kova's heap asks for transparent huge pages; on a host short of free 2 MiB blocks, Kova rows pay direct compaction as system time. "Full run" is the lowest and highest system share of one round in the project's full benchmark run of 2026-12-11 (commit `8ad490cad`); a share more than 2 percentage points above its highest is bold: read that row as inflated.

| Workload | Lane | User (ms) | System (ms) | System share | Full run |
| --- | --- | --- | --- | --- | --- |
| `sort-main` | Kova | 542.8 | 24.8 | 4.4% | 4.4%–5.1% |
| `sort-main` | C | 1,293.5 | 58.8 | 4.3% | 8.5%–10.2% |
| `sort-main` | C++ | 810.2 | 30.9 | 3.7% | — |
| `sort-main` | Rust | 308.2 | 28.9 | 8.6% | 10.0%–11.9% |
| `sort-main` | Zig | 820.7 | 28.9 | 3.4% | — |
| `sort-main` | Go | 2,067.8 | 103.5 | 4.8% | 5.7%–8.0% |
| `map-main` | Kova | 318.1 | 10.0 | 3.0% | 2.4%–3.3% |
| `map-main` | C | 293.4 | 86.8 | **22.8%** | 10.3%–13.5% |
| `map-main` | C++ | 837.7 | 52.8 | 5.9% | — |
| `map-main` | Rust | 549.4 | 64.8 | 10.6% | 9.4%–11.4% |
| `map-main` | Zig | 323.6 | 61.7 | 16.0% | — |
| `map-main` | Go | 535.1 | 41.8 | 7.2% | 6.2%–9.8% |
| `lru-main` | Kova | 470.8 | 2.0 | 0.4% | 0.0%–0.4% |
| `lru-main` | C | 253.7 | 3.0 | 1.2% | 0.5%–1.3% |
| `lru-main` | C++ | 414.5 | 2.0 | 0.5% | — |
| `lru-main` | Rust | 417.3 | 6.0 | 1.4% | 1.3%–1.3% |
| `lru-main` | Zig | 816.4 | 4.9 | 0.6% | — |
| `lru-main` | Go | 465.6 | 6.9 | 1.5% | 1.0%–1.2% |
| `trees-main` | Kova | 736.5 | 3.0 | 0.4% | 0.2%–0.7% |
| `trees-main` | C | 826.0 | 15.9 | 1.9% | 1.6%–2.2% |
| `trees-main` | C++ | 1,270.7 | 15.9 | 1.2% | — |
| `trees-main` | Rust | 940.7 | 14.9 | 1.6% | 1.3%–2.0% |
| `trees-main` | Zig | 791.9 | 7.0 | 0.9% | — |
| `trees-main` | Go | 1,956.7 | 32.8 | 1.6% | 1.5%–2.2% |
| `sieve-main` | Kova | 906.3 | 0.0 | 0.0% | 0.1%–0.3% |
| `sieve-main` | C | 906.2 | 77.7 | 7.8% | 8.1%–8.9% |
| `sieve-main` | C++ | 446.8 | 4.0 | 0.9% | — |
| `sieve-main` | Rust | 932.2 | 73.7 | 7.3% | 8.3%–9.0% |
| `sieve-main` | Zig | 385.0 | 9.0 | 2.3% | — |
| `sieve-main` | Go | 926.9 | 38.8 | 4.0% | 4.1%–4.5% |
| `raytrace-main` | Kova | 221.6 | 0.0 | 0.0% | 0.0%–0.4% |
| `raytrace-main` | C | 229.6 | 0.0 | 0.0% | 0.0%–0.4% |
| `raytrace-main` | C++ | 235.6 | 1.0 | 0.4% | — |
| `raytrace-main` | Rust | 229.1 | 0.0 | 0.0% | 0.0%–0.4% |
| `raytrace-main` | Zig | 219.8 | 0.0 | 0.0% | — |
| `raytrace-main` | Go | 435.2 | 1.0 | 0.2% | 0.2%–0.4% |
| `nbody-main` | Kova | 299.7 | 1.0 | 0.3% | 0.0%–0.3% |
| `nbody-main` | C | 268.8 | 0.0 | 0.0% | 0.0%–0.4% |
| `nbody-main` | C++ | 268.8 | 1.0 | 0.4% | — |
| `nbody-main` | Rust | 185.8 | 0.0 | 0.0% | 0.0%–0.5% |
| `nbody-main` | Zig | 177.4 | 0.0 | 0.0% | — |
| `nbody-main` | Go | 290.3 | 1.0 | 0.3% | 0.3%–0.7% |
| `spectralnorm-main` | Kova | 477.0 | 1.0 | 0.2% | 0.0%–0.2% |
| `spectralnorm-main` | C | 480.0 | 0.0 | 0.0% | 0.0%–0.2% |
| `spectralnorm-main` | C++ | 509.8 | 0.0 | 0.0% | — |
| `spectralnorm-main` | Rust | 508.6 | 0.0 | 0.0% | 0.0%–0.4% |
| `spectralnorm-main` | Zig | 484.3 | 0.0 | 0.0% | — |
| `spectralnorm-main` | Go | 509.4 | 1.0 | 0.2% | 0.2%–0.4% |
| `mandelbrot-main` | Kova | 539.8 | 1.0 | 0.2% | 0.4%–0.8% |
| `mandelbrot-main` | C | 496.2 | 1.0 | 0.2% | 0.0%–0.2% |
| `mandelbrot-main` | C++ | 502.4 | 1.0 | 0.2% | — |
| `mandelbrot-main` | Rust | 540.4 | 1.0 | 0.2% | 0.0%–0.7% |
| `mandelbrot-main` | Zig | 500.2 | 2.0 | 0.4% | — |
| `mandelbrot-main` | Go | 544.8 | 3.0 | 0.5% | 0.4%–0.7% |
