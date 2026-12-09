# Kova runtime headline

**Date:** 2026-12-10 · **Benchmark checkout:** `876fc5bb8945cffc2a87d33c9561055e41379747` · **Compiler:** `876fc5bb8` (ReleaseFast) · **Host:** AMD Ryzen 5 8600G w/ Radeon 760M Graphics (Linux 7.2.13-100.fc43.x86_64).

CPU time (user plus system, not wall time) of the same programs in Kova and in hand-written C, Rust and Go, on the 9 workloads written in all four languages: `sort-main`, `map-main`, `lru-main`, `trees-main`, `sieve-main`, `raytrace-main`, `nbody-main`, `spectralnorm-main`, `mandelbrot-main`. These are all the workloads with a hand-written C port; the set follows from which ports exist, not from any result, and all three figures use it. The full results (`bench/RESULTS.md`) also compare Kova with Rust and Go on workloads that have no C port.

Every program was built and timed in this session, on one CPU. Each workload ran one untimed output check per program, then 3 rounds back to back; a round runs the four programs once, in an order that rotates from round to round, and checks each output. A ratio is Kova's median CPU time divided by the other language's; lower is faster. "Rounds" is the range of the ratio computed from each round alone; where it spans 1.0×, the result is too close to call. Ranges are rounded outwards.

## Against hand-written C

Kova against hand-written C compiled by Clang `-O2`. **The median workload takes 1.02× C's time** (rounds 1.01–1.05×) across 9 workloads; the range is 0.91–1.52×.

| Workload | Kova CPU (ms) | C CPU (ms) | Kova / C | Rounds | Verdict |
| --- | --- | --- | --- | --- | --- |
| `sort-main` | 628.8 | 621.2 | 1.01× | 1.01–1.14× | slower |
| `map-main` | 372.4 | 331.6 | 1.12× | 1.10–1.16× | slower |
| `lru-main` | 570.9 | 375.8 | 1.52× | 1.50–1.60× | slower |
| `trees-main` | 757.1 | 830.4 | 0.91× | 0.90–0.93× | faster |
| `sieve-main` | 903.4 | 984.1 | 0.92× | 0.91–0.94× | faster |
| `raytrace-main` | 228.0 | 229.0 | 1.00× | 0.99–1.01× | too close to call |
| `nbody-main` | 302.2 | 267.8 | 1.13× | 1.11–1.14× | slower |
| `spectralnorm-main` | 485.4 | 478.2 | 1.02× | 1.01–1.05× | slower |
| `mandelbrot-main` | 512.8 | 495.8 | 1.03× | 1.03–1.05× | slower |

## Against Rust

Kova against Rust, `cargo build --release`. **The median workload takes 0.96× Rust's time** (rounds 0.95–0.99×) across 9 workloads.

| Workload | Kova CPU (ms) | Rust CPU (ms) | Kova / Rust | Rounds | Verdict |
| --- | --- | --- | --- | --- | --- |
| `sort-main` | 628.8 | 476.9 | 1.32× | 1.29–1.43× | slower |
| `map-main` | 372.4 | 611.7 | 0.61× | 0.60–0.61× | faster |
| `lru-main` | 570.9 | 430.1 | 1.33× | 1.32–1.38× | slower |
| `trees-main` | 757.1 | 935.1 | 0.81× | 0.79–0.82× | faster |
| `sieve-main` | 903.4 | 1,003.1 | 0.90× | 0.89–0.91× | faster |
| `raytrace-main` | 228.0 | 229.2 | 0.99× | 0.94–1.00× | faster |
| `nbody-main` | 302.2 | 183.4 | 1.65× | 1.64–1.67× | slower |
| `spectralnorm-main` | 485.4 | 506.7 | 0.96× | 0.95–0.99× | faster |
| `mandelbrot-main` | 512.8 | 538.8 | 0.95× | 0.95–0.96× | faster |

## Against Go

Kova against Go, `go build`. **Faster than Go on 8 of 9 workloads**; slower on 1, too close to call on 0. **The median workload takes 0.64× Go's time** (rounds 0.63–0.65×) across 9 workloads.

| Workload | Kova CPU (ms) | Go CPU (ms) | Kova / Go | Rounds | Verdict |
| --- | --- | --- | --- | --- | --- |
| `sort-main` | 628.8 | 2,306.6 | 0.27× | 0.26–0.30× | faster |
| `map-main` | 372.4 | 580.8 | 0.64× | 0.63–0.65× | faster |
| `lru-main` | 570.9 | 1,084.7 | 0.53× | 0.52–0.55× | faster |
| `trees-main` | 757.1 | 2,002.8 | 0.38× | 0.37–0.38× | faster |
| `sieve-main` | 903.4 | 1,123.2 | 0.80× | 0.79–0.82× | faster |
| `raytrace-main` | 228.0 | 435.7 | 0.52× | 0.50–0.53× | faster |
| `nbody-main` | 302.2 | 291.3 | 1.04× | 1.00–1.05× | slower |
| `spectralnorm-main` | 485.4 | 509.5 | 0.95× | 0.94–0.98× | faster |
| `mandelbrot-main` | 512.8 | 543.1 | 0.94× | 0.94–0.95× | faster |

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
- Toolchains: clang version 21.1.8 (Fedora 21.1.8-6.fc43), rustc 1.98.0 (88d9e12ae 2026-08-18), go version go1.26.10-X:nodwarf5 linux/amd64, zig 0.17.1, ldd (GNU libc) 2.42.
- Host: AMD Ryzen 5 8600G w/ Radeon 760M Graphics; Linux 7.2.13-100.fc43.x86_64; timing CPU 5, governor powersave; bench mode (isolated CPU, cache and memory bandwidth); test jobs held.
- Load at the start of timing: load average: 1.23, 1.43, 1.43; at the end: load average: 1.21, 1.38, 1.42.
- Free 2 MiB blocks (order 9 and up in `/proc/buddyinfo`) at the start of timing, after bench mode compacted memory: 4,093; at the end: 3,977. Fewer than 512 reads as fragmented.

## User and system time

Medians of the 3 rounds. Kova's heap asks for transparent huge pages; on a host short of free 2 MiB blocks, Kova rows pay direct compaction as system time. "Full run" is the lowest and highest system share of one round in the project's full benchmark run of 2026-12-08 (commit `bb3ab0887`); a share more than 2 percentage points above its highest is bold: read that row as inflated.

| Workload | Lane | User (ms) | System (ms) | System share | Full run |
| --- | --- | --- | --- | --- | --- |
| `sort-main` | Kova | 607.9 | 20.9 | 3.3% | 11.8%–17.4% |
| `sort-main` | C | 568.4 | 51.8 | 8.3% | 8.8%–9.8% |
| `sort-main` | Rust | 429.1 | 47.8 | 10.0% | 9.3%–13.3% |
| `sort-main` | Go | 2,178.2 | 107.6 | 4.7% | 5.2%–6.7% |
| `map-main` | Kova | 363.1 | 8.0 | 2.1% | 4.4%–23.4% |
| `map-main` | C | 292.5 | 33.9 | 10.2% | 11.8%–13.9% |
| `map-main` | Rust | 545.0 | 66.7 | 10.9% | 10.9%–14.5% |
| `map-main` | Go | 527.1 | 53.8 | 9.3% | 8.5%–10.1% |
| `lru-main` | Kova | 569.9 | 2.0 | 0.3% | 0.0%–0.3% |
| `lru-main` | C | 372.5 | 6.0 | 1.6% | 0.8%–1.8% |
| `lru-main` | Rust | 425.1 | 4.0 | 0.9% | 1.1%–1.6% |
| `lru-main` | Go | 1,066.8 | 12.9 | 1.2% | 1.1%–1.7% |
| `trees-main` | Kova | 754.9 | 2.0 | 0.3% | 0.1%–0.3% |
| `trees-main` | C | 817.5 | 12.0 | 1.4% | 1.4%–2.0% |
| `trees-main` | Rust | 922.2 | 13.9 | 1.5% | 1.3%–2.1% |
| `trees-main` | Go | 1,975.9 | 31.8 | 1.6% | 1.5%–2.1% |
| `sieve-main` | Kova | 901.4 | 2.0 | 0.2% | 0.2%–0.4% |
| `sieve-main` | C | 901.6 | 81.6 | 8.3% | 7.9%–8.6% |
| `sieve-main` | Rust | 926.3 | 76.8 | 7.7% | 7.6%–8.8% |
| `sieve-main` | Go | 1,077.7 | 44.8 | 4.0% | 4.2%–4.8% |
| `raytrace-main` | Kova | 228.0 | 0.0 | 0.0% | 0.0%–0.4% |
| `raytrace-main` | C | 229.0 | 0.0 | 0.0% | 0.0%–0.0% |
| `raytrace-main` | Rust | 229.2 | 0.0 | 0.0% | 0.0%–0.4% |
| `raytrace-main` | Go | 434.7 | 1.0 | 0.2% | 0.0%–0.5% |
| `nbody-main` | Kova | 302.2 | 1.0 | 0.3% | 0.0%–0.3% |
| `nbody-main` | C | 267.5 | 1.0 | 0.4% | 0.0%–0.4% |
| `nbody-main` | Rust | 182.6 | 1.0 | 0.5% | 0.0%–1.1% |
| `nbody-main` | Go | 291.3 | 1.0 | 0.3% | 0.0%–0.7% |
| `spectralnorm-main` | Kova | 485.4 | 0.0 | 0.0% | 0.0%–0.0% |
| `spectralnorm-main` | C | 478.2 | 0.0 | 0.0% | 0.2%–0.2% |
| `spectralnorm-main` | Rust | 505.7 | 0.0 | 0.0% | 0.0%–0.2% |
| `spectralnorm-main` | Go | 509.5 | 0.0 | 0.0% | 0.2%–0.2% |
| `mandelbrot-main` | Kova | 510.9 | 3.0 | 0.6% | 0.0%–0.8% |
| `mandelbrot-main` | C | 492.9 | 2.0 | 0.4% | 0.2%–1.2% |
| `mandelbrot-main` | Rust | 536.0 | 2.0 | 0.4% | 0.2%–0.6% |
| `mandelbrot-main` | Go | 541.5 | 3.0 | 0.5% | 0.4%–0.9% |
