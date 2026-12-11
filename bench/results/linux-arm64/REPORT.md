# linux-arm64: runtime and build timed run

**Date:** 2026-12-11T17:15:13+08:00 · **Commit:** `8ad490cad977de07873290ed5ede966fb5d48757` · **Host:** a virtual machine (Lima, Apple Virtualization) on Apple M4 Pro: arm64, 10 CPUs, 27 GiB, Fedora Linux 45 (Cloud Edition) (Linux 7.3.8-300.fc45.aarch64), 4 KiB pages. Wall time of the run, building included: 16 min.

Tools: clang version 23.1.6; go version go1.27.4-X:nodwarf5 linux/arm64; rustc 1.100.0; zig 0.17.1.

Load average (1, 5, 15 min): [1.15, 0.77, 0.37] at the start of timing, [2.66, 1.54, 0.88] at the end; the Mac hosting it: [1.93, 2.15, 2.12] at the start of the run, [1.89, 1.42, 1.56] at the end, highest 1-minute 2.27 during it.

A timed run: medians of 3 rounds per runtime lane (2 for Lox's full inputs, 1 for `loc/200000`), each row timed again when its rounds spread more than 3% in a lane (the reports read the last series). Timing started once the 1-minute load was at most 2, here and on the Mac hosting the virtual machine; ‡ marks a row with a reading taken above 3, the limit plus the run itself. Each lane gets one untimed run first, which checks its output (on macOS a freshly built program's first run is cold); the lanes run in an order that rotates each round; builds take one cold and one edit reading each. CPU is user plus system time and RSS the peak resident set, both from `wait4`. Not measured here: bench mode (CPU isolation, frequency cap, cache and bandwidth partitioning); CPU pinning; perf counters; pinned hash seeds; Kova via C and matched C lanes (x86-64 capture).

Kova is built ReleaseFast from the commit. Hand-written C is the host's clang -O2 with the x86-64 flags less `-march=x86-64`; Go and Rust use their default target (the target's baseline). Ratios are Kova divided by the reference; lower is better, with the range over the rounds in brackets.

x86-64 ratios: the `bench.py --full` receipt of 2026-12-11 (`8ad490cad977`, AMD Ryzen 5 8600G w/ Radeon 760M Graphics, bench mode, 3 rounds (2 for Lox's full inputs, 1 for `loc/200000`)) for Kova release, C, Go and Rust; no x86-64 Kova dev runtime.

Bar: Kova / reference here ≤ 1.15 × the same ratio on x86-64, per row, tier and reference.

## Runtime CPU

| Tier | Reference | Within the bar | Outside | No verdict |
| --- | --- | --- | --- | --- |
| release | C | 8 | 1 | 0 |
| release | Go | 26 | 11 | 0 |
| release | Rust | 21 | 16 | 0 |

| Row | Tier | Reference | Kova CPU | Reference CPU | Kova / reference | x86-64 | Bar |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `sort-main` | release | C | 423.9 ms | 343.1 ms | 1.235× (1.23–1.24) | 1.081× | within |
| `sort-main` | release | Go | 423.9 ms | 1,528.0 ms | 0.277× (0.27–0.28) | 0.281× | within |
| `sort-main` | release | Rust | 423.9 ms | 271.6 ms | 1.561× (1.55–1.58) | 1.306× | outside |
| `map-main` | release | C | 105.7 ms | 79.5 ms | 1.329× (1.32–1.35) | 1.076× | outside |
| `map-main` | release | Go | 105.7 ms | 369.9 ms | 0.286× (0.28–0.29) | 0.603× | within |
| `map-main` | release | Rust | 105.7 ms | 234.9 ms | 0.450× (0.42–0.47) | 0.546× | within |
| `lru-main` | release | C | 304.0 ms | 191.2 ms | 1.590× (1.58–1.61) | 1.390× | within |
| `lru-main` | release | Go | 304.0 ms | 594.2 ms | 0.512× (0.51–0.53) | 0.439× | outside |
| `lru-main` | release | Rust | 304.0 ms | 241.6 ms | 1.258× (1.25–1.27) | 1.199× | within |
| `trees-main` | release | C | 659.0 ms | 1,102.3 ms | 0.598× (0.59–0.61) | 0.977× | within |
| `trees-main` | release | Go | 659.0 ms | 1,554.0 ms | 0.424× (0.41–0.43) | 0.386× | within |
| `trees-main` | release | Rust | 659.0 ms | 1,160.7 ms | 0.568× (0.56–0.58) | 0.877× | within |
| `json-main` | release | Go | 221.2 ms | 635.1 ms | 0.348× (0.33–0.38) | 0.238× | outside |
| `json-main` | release | Rust | 221.2 ms | 225.7 ms | 0.980× (0.95–0.99) | 0.388× | outside |
| `sieve-main` | release | C | 501.1 ms | 506.6 ms | 0.989× (0.77–1.20) | 0.906× | within |
| `sieve-main` | release | Go | 501.1 ms | 3,028.2 ms | 0.165× (0.15–0.17) | 0.791× | within |
| `sieve-main` | release | Rust | 501.1 ms | 487.1 ms | 1.029× (0.85–1.15) | 0.886× | outside |
| `raytrace-main` | release | C | 148.6 ms | 142.3 ms | 1.044× (1.03–1.05) | 1.002× | within |
| `raytrace-main` | release | Go | 148.6 ms | 228.6 ms | 0.650× (0.64–0.66) | 0.521× | outside |
| `raytrace-main` | release | Rust | 148.6 ms | 143.1 ms | 1.039× (1.03–1.05) | 1.000× | within |
| `nbody-main` | release | C | 180.0 ms | 167.1 ms | 1.077× (1.07–1.08) | 1.140× | within |
| `nbody-main` | release | Go | 180.0 ms | 168.4 ms | 1.069× (1.06–1.08) | 1.050× | within |
| `nbody-main` | release | Rust | 180.0 ms | 110.7 ms | 1.626× (1.61–1.64) | 1.675× | within |
| `spectralnorm-main` | release | C | 276.6 ms | 242.2 ms | 1.142× (1.13–1.15) | 1.000× | within |
| `spectralnorm-main` | release | Go | 276.6 ms | 339.4 ms | 0.815× (0.81–0.83) | 0.945× | within |
| `spectralnorm-main` | release | Rust | 276.6 ms | 245.7 ms | 1.126× (1.11–1.14) | 0.944× | outside |
| `mandelbrot-main` | release | C | 280.4 ms | 276.5 ms | 1.014× (1.01–1.02) | 1.036× | within |
| `mandelbrot-main` | release | Go | 280.4 ms | 361.3 ms | 0.776× (0.77–0.78) | 0.943× | within |
| `mandelbrot-main` | release | Rust | 280.4 ms | 272.8 ms | 1.028× (1.02–1.04) | 0.953× | within |
| `regex_logs-main` | release | Go | 293.5 ms | 2,476.4 ms | 0.119× (0.11–0.15) | 0.092× | outside |
| `regex_logs-main` | release | Rust | 293.5 ms | 317.4 ms | 0.925× (0.90–1.10) | 0.748× | outside |
| `lox/binary_trees/smoke` | release | Go | 5.2 ms | 6.9 ms | 0.750× (0.73–0.80) | 0.563× | outside |
| `lox/binary_trees/smoke` | release | Rust | 5.2 ms | 6.9 ms | 0.751× (0.73–0.76) | 0.737× | within |
| `lox/binary_trees/full` | release | Go | 1,000.6 ms | 1,042.9 ms | 0.959× (0.95–0.97) | 0.775× | outside |
| `lox/binary_trees/full` | release | Rust | 1,000.6 ms | 1,174.6 ms | 0.852× (0.84–0.86) | 0.789× | within |
| `lox/equality/smoke` | release | Go | 6.4 ms | 5.6 ms | 1.157× (1.15–1.21) | 0.964× | outside |
| `lox/equality/smoke` | release | Rust | 6.4 ms | 6.7 ms | 0.963× (0.95–1.01) | 0.851× | within |
| `lox/equality/full` | release | Go | 1,559.6 ms | 1,054.8 ms | 1.479× (1.47–1.49) | 1.223× | outside |
| `lox/equality/full` | release | Rust | 1,559.6 ms | 1,559.8 ms | 1.000× (0.99–1.00) | 0.838× | outside |
| `lox/fib/smoke` | release | Go | 6.3 ms | 8.8 ms | 0.715× (0.66–0.80) | 0.547× | outside |
| `lox/fib/smoke` | release | Rust | 6.3 ms | 7.3 ms | 0.865× (0.83–0.89) | 0.710× | outside |
| `lox/fib/full` | release | Go | 1,156.4 ms | 1,666.5 ms | 0.694× (0.68–0.71) | 0.767× | within |
| `lox/fib/full` | release | Rust | 1,156.4 ms | 1,413.1 ms | 0.818× (0.81–0.83) | 0.721× | within |
| `lox/instantiation/smoke` | release | Go | 7.2 ms | 12.5 ms | 0.572× (0.54–0.72) | 0.529× | within |
| `lox/instantiation/smoke` | release | Rust | 7.2 ms | 6.8 ms | 1.048× (1.00–1.18) | 0.807× | outside |
| `lox/instantiation/full` | release | Go | 1,236.1 ms | 2,526.9 ms | 0.489× (0.48–0.50) | 0.629× | within |
| `lox/instantiation/full` | release | Rust | 1,236.1 ms | 1,445.9 ms | 0.855× (0.78–0.95) | 0.783× | within |
| `lox/invocation/smoke` | release | Go | 7.0 ms | 11.9 ms | 0.585× (0.58–0.70) | 0.528× | within |
| `lox/invocation/smoke` | release | Rust | 7.0 ms | 7.4 ms | 0.946× (0.93–0.99) | 0.792× | outside |
| `lox/invocation/full` | release | Go | 1,214.2 ms | 2,305.6 ms | 0.527× (0.52–0.54) | 0.680× | within |
| `lox/invocation/full` | release | Rust | 1,214.2 ms | 1,412.2 ms | 0.860× (0.85–0.87) | 0.773× | within |
| `lox/method_call/smoke` | release | Go | 13.4 ms | 16.1 ms | 0.836× (0.82–0.92) | 0.683× | outside |
| `lox/method_call/smoke` | release | Rust | 13.4 ms | 17.3 ms | 0.777× (0.76–0.80) | 0.656× | outside |
| `lox/method_call/full` | release | Go | 644.9 ms | 720.2 ms | 0.895× (0.80–1.02) | 0.812× | within |
| `lox/method_call/full` | release | Rust | 644.9 ms | 833.9 ms | 0.773× (0.74–0.80) | 0.646× | outside |
| `lox/properties/smoke` | release | Go | 9.3 ms | 13.1 ms | 0.713× (0.66–0.87) | 0.555× | outside |
| `lox/properties/smoke` | release | Rust | 9.3 ms | 11.3 ms | 0.821× (0.78–0.85) | 0.638× | outside |
| `lox/properties/full` | release | Go | 1,608.6 ms | 2,136.8 ms | 0.753× (0.63–0.92) | 0.708× | within |
| `lox/properties/full` | release | Rust | 1,608.6 ms | 2,315.2 ms | 0.695× (0.67–0.72) | 0.635× | within |
| `lox/string_equality/smoke` | release | Go | 90.9 ms | 70.1 ms | 1.298× (1.28–1.31) | 1.257× | within |
| `lox/string_equality/smoke` | release | Rust | 90.9 ms | 127.2 ms | 0.715× (0.71–0.72) | 0.739× | within |
| `lox/string_equality/full` | release | Go | 1,129.7 ms | 848.2 ms | 1.332× (1.33–1.34) | 1.291× | within |
| `lox/string_equality/full` | release | Rust | 1,129.7 ms | 1,575.5 ms | 0.717× (0.71–0.72) | 0.737× | within |
| `lox/trees/smoke` | release | Go | 9.5 ms | 12.5 ms | 0.761× (0.73–0.77) | 0.695× | within |
| `lox/trees/smoke` | release | Rust | 9.5 ms | 11.0 ms | 0.859× (0.84–0.88) | 0.814× | within |
| `lox/trees/full` | release | Go | 873.0 ms | 744.0 ms | 1.173× (1.16–1.19) | 1.248× | within |
| `lox/trees/full` | release | Rust | 873.0 ms | 765.1 ms | 1.141× (1.13–1.15) | 0.925× | outside |
| `lox/zoo/smoke` | release | Go | 4.0 ms | 6.1 ms | 0.649× (0.64–0.68) | 0.576× | within |
| `lox/zoo/smoke` | release | Rust | 4.0 ms | 4.9 ms | 0.809× (0.77–0.92) | 0.687× | outside |
| `lox/zoo/full` | release | Go | 1,283.2 ms | 1,880.3 ms | 0.682× (0.66–0.71) | 0.789× | within |
| `lox/zoo/full` | release | Rust | 1,283.2 ms | 1,755.5 ms | 0.731× (0.68–0.79) | 0.662× | within |
| `lox/zoo_batch/smoke` | release | Go | 0.1347 µs/op | 0.1999 µs/op | 0.674× (0.65–0.90) | 0.747× | within |
| `lox/zoo_batch/smoke` | release | Rust | 0.1347 µs/op | 0.1663 µs/op | 0.810× (0.76–0.85) | 0.687× | outside |
| `lox/zoo_batch/full` | release | Go | 0.1306 µs/op | 0.1989 µs/op | 0.657× (0.65–0.66) | 0.784× | within |
| `lox/zoo_batch/full` | release | Rust | 0.1306 µs/op | 0.1560 µs/op | 0.837× (0.83–0.84) | 0.685× | outside |
| `loc/5000` | release | Go | 237.9 ms | 283.8 ms | 0.838× (0.82–0.85) | 0.911× | within |
| `loc/5000` | release | Rust | 237.9 ms | 223.8 ms | 1.063× (1.04–1.08) | 1.248× | within |
| `loc/200000` | release | Go | 9,056.3 ms | 10,897.7 ms | 0.831× | 0.934× | within |
| `loc/200000` | release | Rust | 9,056.3 ms | 8,618.4 ms | 1.051× | 1.236× | within |
| `loc/zig-std` | release | Go | 94.7 ms | 126.7 ms | 0.747× (0.73–0.77) | 0.797× | within |
| `loc/zig-std` | release | Rust | 94.7 ms | 79.2 ms | 1.196× (1.18–1.23) | 1.683× | within |
| `loc/zig-lib` | release | Go | 1,212.1 ms | 1,611.5 ms | 0.752× (0.73–0.76) | 0.837× | within |
| `loc/zig-lib` | release | Rust | 1,212.1 ms | 1,245.0 ms | 0.974× (0.95–0.99) | 1.344× | within |

CPU is per run, except Lox zoo batch: per operation, as its work varies with speed.

## Runtime peak RSS

| Row | Tier | Kova MiB | RSS / C | x86-64 | RSS / Go | x86-64 | RSS / Rust | x86-64 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `sort-main` | release | 126.1 | 1.072× | 1.088× | 0.544× | 0.450× | 1.071× | 1.083× |
| `map-main` | release | 74.1 | 1.087× | 1.274× | 0.678× | 0.778× | 0.621× | 0.727× |
| `lru-main` | release | 11.5 | 1.481× | 1.381× | 0.405× | 0.434× | 0.916× | 0.887× |
| `trees-main` | release | 34.2 | 1.003× | 1.019× | 0.706× | 0.823× | 0.968× | 1.004× |
| `json-main` | release | 176.1 | — | — | 0.605× | 0.542× | 0.339× | 0.340× |
| `sieve-main` | release | 48.2 | 0.994× | 0.983× | 0.493× | 0.491× | 0.978× | 0.970× |
| `raytrace-main` | release | 2.2 | 1.520× | 1.069× | 1.166× | 1.077× | 1.249× | 0.996× |
| `nbody-main` | release | 2.2 | 1.659× | 1.131× | 1.256× | 1.085× | 1.344× | 1.057× |
| `spectralnorm-main` | release | 2.3 | 1.514× | 1.021× | 1.210× | 1.118× | 1.285× | 1.051× |
| `mandelbrot-main` | release | 2.2 | 1.663× | 1.123× | 0.762× | 0.699× | 1.342× | 0.989× |
| `regex_logs-main` | release | 111.7 | — | — | 0.543× | 0.543× | 1.021× | 1.016× |
| `lox/binary_trees/smoke` | release | 6.4 | — | — | 0.942× | 0.907× | 2.750× | 2.278× |
| `lox/binary_trees/full` | release | 16.4 | — | — | 1.046× | 0.942× | 1.481× | 1.465× |
| `lox/equality/smoke` | release | 4.3 | — | — | 1.148× | 1.622× | 2.094× | 2.546× |
| `lox/equality/full` | release | 4.3 | — | — | 0.640× | 0.885× | 2.100× | 2.612× |
| `lox/fib/smoke` | release | 4.4 | — | — | 0.659× | 0.622× | 1.996× | 1.639× |
| `lox/fib/full` | release | 4.4 | — | — | 0.598× | 0.618× | 1.898× | 1.719× |
| `lox/instantiation/smoke` | release | 4.3 | — | — | 0.640× | 0.900× | 2.094× | 2.555× |
| `lox/instantiation/full` | release | 4.3 | — | — | 0.658× | 0.900× | 1.439× | 2.588× |
| `lox/invocation/smoke` | release | 6.3 | — | — | 0.935× | 0.900× | 2.885× | 2.369× |
| `lox/invocation/full` | release | 6.3 | — | — | 0.936× | 0.886× | 2.887× | 2.466× |
| `lox/method_call/smoke` | release | 6.3 | — | — | 0.936× | 0.885× | 2.902× | 2.427× |
| `lox/method_call/full` | release | 6.3 | — | — | 0.945× | 0.883× | 2.886× | 2.359× |
| `lox/properties/smoke` | release | 6.3 | — | — | 0.952× | 0.900× | 2.885× | 2.422× |
| `lox/properties/full` | release | 6.3 | — | — | 0.884× | 0.887× | 2.064× | 2.458× |
| `lox/string_equality/smoke` | release | 6.3 | — | — | 1.525× | 1.479× | 1.376× | 1.846× |
| `lox/string_equality/full` | release | 6.3 | — | — | 0.952× | 0.917× | 2.110× | 1.846× |
| `lox/trees/smoke` | release | 8.4 | — | — | 1.094× | 1.026× | 2.125× | 2.231× |
| `lox/trees/full` | release | 57.8 | — | — | 0.736× | 0.751× | 1.494× | 1.587× |
| `lox/zoo/smoke` | release | 6.3 | — | — | 0.971× | 0.917× | 3.060× | 2.424× |
| `lox/zoo/full` | release | 6.3 | — | — | 0.928× | 0.875× | 3.075× | 2.487× |
| `lox/zoo_batch/smoke` | release | 6.3 | — | — | 0.971× | 0.901× | 3.060× | 2.420× |
| `lox/zoo_batch/full` | release | 6.4 | — | — | 0.933× | 0.888× | 3.065× | 2.483× |
| `loc/5000` | release | 4.3 | — | — | 0.546× | 0.586× | 0.216× | 1.716× |
| `loc/200000` | release | 4.3 | — | — | 0.529× | 0.564× | 0.216× | 1.745× |
| `loc/zig-std` | release | 6.3 | — | — | 0.799× | 0.842× | 0.307× | 1.886× |
| `loc/zig-lib` | release | 14.3 | — | — | 0.804× | 0.807× | 0.479× | 1.264× |

## Build cost

One cold build (empty caches: Go builds its standard library) and one edit build (a one-line change) per tier and lane. Kova dev compares with `go build -gcflags=-N -l` and a Cargo debug build, release with `go build` and `cargo build --release`. Here, C is the hand-written C port's Clang `-O2` compile and link; on x86-64 the reference is Kova via C, a replay of the captured Clang build of the C that Kova's earlier back end emitted: a different program. RSS is the largest process's peak.

| Workload | Tier | Cache | Kova CPU ms | Kova RSS MiB | CPU / C | CPU / Go | CPU / Rust | x86-64 Kova CPU ms | x86-64 Kova RSS MiB | x86-64 / Kova via C | x86-64 / Go | x86-64 / Rust |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `sort` | dev | cold | 12.4 | 48.6 | — | 0.003× | 0.070× | 28.6 | 43.2 | — | 0.003× | 0.126× |
| `sort` | dev | edit | 8.3 | 32.0 | — | 0.070× | 0.068× | 19.3 | 31.7 | — | 0.112× | 0.136× |
| `sort` | release | cold | 14.6 | 47.0 | 0.260× | 0.003× | 0.089× | 31.8 | 43.9 | 0.109× | 0.004× | 0.130× |
| `sort` | release | edit | 11.1 | 33.7 | 0.201× | 0.093× | 0.069× | 24.9 | 32.3 | 0.086× | 0.139× | 0.100× |
| `map` | dev | cold | 12.1 | 48.0 | — | 0.003× | 0.058× | 27.1 | 44.2 | — | 0.003× | 0.097× |
| `map` | dev | edit | 8.8 | 33.8 | — | 0.085× | 0.069× | 23.2 | 32.3 | — | 0.137× | 0.154× |
| `map` | release | cold | 14.6 | 49.0 | 0.340× | 0.003× | 0.087× | 32.9 | 44.8 | 0.101× | 0.004× | 0.126× |
| `map` | release | edit | 10.5 | 33.0 | 0.246× | 0.099× | 0.063× | 27.1 | 33.1 | 0.085× | 0.161× | 0.103× |
| `lru` | dev | cold | 13.1 | 48.2 | — | 0.003× | 0.062× | 33.3 | 45.1 | — | 0.004× | 0.127× |
| `lru` | dev | edit | 9.9 | 32.3 | — | 0.095× | 0.077× | 23.5 | 33.3 | — | 0.145× | 0.160× |
| `lru` | release | cold | 16.2 | 51.0 | 0.323× | 0.003× | 0.091× | 36.0 | 45.2 | 0.102× | 0.004× | 0.138× |
| `lru` | release | edit | 12.4 | 33.5 | 0.251× | 0.117× | 0.070× | 29.0 | 35.1 | 0.080× | 0.169× | 0.107× |
| `trees` | dev | cold | 10.7 | 48.3 | — | 0.002× | 0.083× | 23.4 | 41.8 | — | 0.003× | 0.149× |
| `trees` | dev | edit | 6.6 | 30.0 | — | 0.065× | 0.062× | 18.6 | 30.0 | — | 0.120× | 0.149× |
| `trees` | release | cold | 10.3 | 45.7 | 0.356× | 0.002× | 0.118× | 24.4 | 42.0 | 0.116× | 0.003× | 0.194× |
| `trees` | release | edit | 6.9 | 30.3 | 0.251× | 0.067× | 0.080× | 17.7 | 30.1 | 0.086× | 0.106× | 0.145× |
| `json` | dev | cold | 14.1 | 49.9 | — | 0.002× | 0.008× | 29.8 | 45.1 | — | 0.003× | 0.009× |
| `json` | dev | edit | 10.4 | 33.1 | — | 0.075× | 0.070× | 24.4 | 33.2 | — | 0.125× | 0.143× |
| `json` | release | cold | 18.4 | 49.4 | — | 0.003× | 0.007× | 45.8 | 46.3 | 0.085× | 0.005× | 0.009× |
| `json` | release | edit | 15.4 | 35.6 | — | 0.101× | 0.035× | 35.3 | 34.9 | 0.066× | 0.167× | 0.047× |
| `sieve` | dev | cold | 10.9 | 46.3 | — | 0.002× | 0.079× | 25.8 | 42.1 | — | 0.003× | 0.154× |
| `sieve` | dev | edit | 7.1 | 31.2 | — | 0.069× | 0.066× | 17.3 | 30.3 | — | 0.101× | 0.148× |
| `sieve` | release | cold | 11.1 | 47.1 | 0.279× | 0.002× | 0.102× | 27.0 | 41.8 | 0.129× | 0.003× | 0.186× |
| `sieve` | release | edit | 7.4 | 29.2 | 0.188× | 0.069× | 0.069× | 19.2 | 30.4 | 0.089× | 0.119× | 0.128× |
| `set` | dev | cold | 12.3 | 49.9 | — | — | — | 28.4 | 43.8 | — | — | — |
| `set` | dev | edit | 8.7 | 34.6 | — | — | — | 20.5 | 32.1 | — | — | — |
| `set` | release | cold | 13.3 | 48.0 | — | — | — | 33.2 | 44.7 | 0.111× | — | — |
| `set` | release | edit | 10.1 | 34.4 | — | — | — | 23.4 | 32.8 | 0.077× | — | — |
| `raytrace` | dev | cold | 13.4 | 49.7 | — | 0.003× | 0.084× | 31.0 | 45.2 | — | 0.004× | 0.146× |
| `raytrace` | dev | edit | 9.6 | 33.4 | — | 0.081× | 0.086× | 22.4 | 32.8 | — | 0.120× | 0.175× |
| `raytrace` | release | cold | 14.9 | 49.7 | 0.239× | 0.003× | 0.103× | 33.7 | 45.2 | — | 0.004× | 0.145× |
| `raytrace` | release | edit | 11.6 | 33.7 | 0.189× | 0.087× | 0.080× | 27.3 | 33.1 | — | 0.130× | 0.116× |
| `nbody` | dev | cold | 11.3 | 49.2 | — | 0.002× | 0.086× | 24.6 | 43.0 | — | 0.003× | 0.152× |
| `nbody` | dev | edit | 7.5 | 31.2 | — | 0.066× | 0.069× | 18.7 | 30.9 | — | 0.110× | 0.145× |
| `nbody` | release | cold | 11.9 | 45.7 | 0.329× | 0.002× | 0.112× | 26.6 | 42.4 | — | 0.003× | 0.176× |
| `nbody` | release | edit | 8.3 | 30.0 | 0.232× | 0.076× | 0.079× | 20.8 | 30.8 | — | 0.124× | 0.139× |
| `spectralnorm` | dev | cold | 11.2 | 48.3 | — | 0.002× | 0.082× | 24.3 | 42.9 | — | 0.003× | 0.158× |
| `spectralnorm` | dev | edit | 7.2 | 31.5 | — | 0.070× | 0.066× | 18.4 | 30.9 | — | 0.114× | 0.152× |
| `spectralnorm` | release | cold | 11.2 | 47.1 | 0.317× | 0.002× | 0.119× | 27.0 | 42.6 | — | 0.003× | 0.199× |
| `spectralnorm` | release | edit | 7.7 | 31.1 | 0.228× | 0.070× | 0.083× | 18.8 | 30.8 | — | 0.113× | 0.136× |
| `mandelbrot` | dev | cold | 11.8 | 48.0 | — | 0.002× | 0.077× | 28.5 | 43.7 | — | 0.003× | 0.147× |
| `mandelbrot` | dev | edit | 8.2 | 33.6 | — | 0.072× | 0.075× | 20.7 | 31.6 | — | 0.112× | 0.177× |
| `mandelbrot` | release | cold | 12.7 | 48.7 | 0.442× | 0.003× | 0.118× | 29.4 | 43.8 | — | 0.003× | 0.197× |
| `mandelbrot` | release | edit | 9.3 | 31.7 | 0.336× | 0.081× | 0.088× | 22.3 | 31.6 | — | 0.135× | 0.149× |
| `regex_logs` | dev | cold | 62.6 | 95.4 | — | 0.012× | 0.017× | 158.2 | 90.1 | — | 0.016× | 0.022× |
| `regex_logs` | dev | edit | 59.4 | 78.9 | — | 0.455× | 0.200× | 149.5 | 77.6 | — | 0.737× | 0.525× |
| `regex_logs` | release | cold | 120.3 | 101.2 | — | 0.023× | 0.012× | 264.6 | 91.1 | — | 0.027× | 0.014× |
| `regex_logs` | release | edit | 117.0 | 89.7 | — | 0.879× | 0.197× | 252.5 | 88.8 | — | 1.257× | 0.263× |
| `lox` | dev | cold | 24.2 | 57.7 | — | 0.005× | 0.050× | 59.3 | 54.6 | — | 0.006× | 0.080× |
| `lox` | dev | edit | 20.8 | 42.5 | — | 0.137× | 0.129× | 46.6 | 42.2 | — | 0.188× | 0.229× |
| `lox` | release | cold | 37.9 | 60.8 | — | 0.008× | 0.049× | 79.7 | 55.9 | 0.054× | 0.009× | 0.060× |
| `lox` | release | edit | 34.0 | 47.3 | — | 0.191× | 0.044× | 74.4 | 46.7 | 0.051× | 0.257× | 0.055× |
| `loc` | dev | cold | 20.7 | 56.4 | — | 0.003× | 0.041× | 47.7 | 51.6 | — | 0.005× | 0.063× |
| `loc` | dev | edit | 17.0 | 40.0 | — | 0.104× | 0.108× | 35.9 | 39.1 | — | 0.144× | 0.184× |
| `loc` | release | cold | 30.9 | 59.1 | — | 0.005× | 0.037× | 64.2 | 54.2 | 0.046× | 0.006× | 0.045× |
| `loc` | release | edit | 25.8 | 42.4 | — | 0.146× | 0.031× | 59.3 | 41.8 | 0.042× | 0.235× | 0.042× |
| `text_walks` | dev | cold | 11.5 | 48.5 | — | — | — | 26.0 | 44.1 | — | — | — |
| `text_walks` | dev | edit | 7.8 | 31.4 | — | — | — | 18.9 | 31.8 | — | — | — |
| `text_walks` | release | cold | 12.2 | 50.3 | — | — | — | 29.7 | 44.3 | 0.057× | — | — |
| `text_walks` | release | edit | 8.8 | 34.3 | — | — | — | 20.6 | 31.6 | 0.039× | — | — |
| `10k` | dev | cold | 51.3 | 85.9 | — | — | — | 136.0 | 80.3 | — | — | — |
| `10k` | dev | edit | 44.4 | 68.2 | — | — | — | 113.5 | 68.0 | — | — | — |
| `10k` | release | cold | 107.5 | 84.3 | — | — | — | 246.7 | 79.3 | — | — | — |
| `10k` | release | edit | 101.4 | 68.2 | — | — | — | 231.8 | 68.8 | — | — | — |
| `30k` | dev | cold | 131.3 | 159.3 | — | — | — | 341.8 | 151.0 | — | — | — |
| `30k` | dev | edit | 116.7 | 141.1 | — | — | — | 319.5 | 138.1 | — | — | — |
| `30k` | release | cold | 302.7 | 156.9 | — | — | — | 682.9 | 149.9 | — | — | — |
| `30k` | release | edit | 284.7 | 138.1 | — | — | — | 644.5 | 137.7 | — | — | — |
| `100k` | dev | cold | 403.4 | 409.2 | — | — | — | 1,064.1 | 397.0 | — | — | — |
| `100k` | dev | edit | 364.0 | 389.9 | — | — | — | 1,013.8 | 387.0 | — | — | — |
| `100k` | release | cold | 957.1 | 394.1 | — | — | — | 2,166.1 | 388.5 | — | — | — |
| `100k` | release | edit | 926.4 | 377.9 | — | — | — | 2,132.7 | 375.4 | — | — | — |
| `llm_server` | dev | cold | 72.8 | 103.4 | — | 0.005× | — | 180.9 | 97.1 | — | 0.008× | — |
| `llm_server` | dev | edit | 66.0 | 85.2 | — | 0.195× | — | 155.3 | 80.8 | — | 0.302× | — |
| `llm_server` | release | cold | 151.4 | 105.9 | — | 0.011× | — | 326.8 | 98.7 | 0.027× | 0.014× | — |
| `llm_server` | release | edit | 145.4 | 90.8 | — | 0.449× | — | 305.9 | 90.0 | 0.048× | 0.598× | — |
| `http_tls` | dev | cold | 51.0 | 83.5 | — | — | — | 127.3 | 78.3 | — | — | — |
| `http_tls` | dev | edit | 43.5 | 63.3 | — | — | — | 101.2 | 62.6 | — | — | — |
| `http_tls` | release | cold | 97.0 | 85.1 | — | — | — | 212.3 | 76.9 | — | — | — |
| `http_tls` | release | edit | 89.2 | 72.5 | — | — | — | 193.3 | 71.6 | — | — | — |
