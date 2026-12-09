# linux-arm64: runtime and build smoke test

**Date:** 2026-12-08T18:28:11+08:00 · **Commit:** `50809c0fe3acfb1d6d4042b0a330f59eb5dc1664` · **Host:** a virtual machine (Lima, Apple Virtualization) on Apple M4 Pro, arm64, 10 CPUs, 27 GiB, Fedora Linux 45 (Cloud Edition) (Linux 7.3.8-300.fc45.aarch64), 4 KiB pages.

Tools: clang version 23.1.6; go version go1.27.4-X:nodwarf5 linux/arm64; rustc 1.100.0; zig 0.17.1.

Load average (1, 5, 15 min): [1.73, 3.78, 2.25] at start, [1.28, 2.49, 2.02] at end. The Mac hosting it: `18:28  up 27 days,  6:13, 3 users, load averages: 22.10 16.11 14.68` at start, `18:31  up 27 days,  6:16, 3 users, load averages: 21.92 17.98 15.78` at end.

A smoke test, not a scoreboard run: median of 3 readings per runtime lane, lanes rotated per round, one cold and one edit reading per build, under whatever else the host was running. CPU is user plus system time and RSS the peak resident set, both from `wait4`. Not measured here: bench mode (CPU isolation, frequency cap, cache and bandwidth partitioning); CPU pinning; perf counters; pinned hash seeds; frozen Clang -O2 and matched C lanes (x86-64 capture); Lox full inputs and the larger LOC trees (left out of the default x86-64 run too).

Kova is built ReleaseFast from the commit. Hand-written C is the host's clang -O2 with the x86-64 flags less `-march=x86-64`; Go and Rust use their default target (the target's baseline). Ratios are Kova divided by the reference; lower is better.

x86-64 ratios: `bench/results/latest.json.gz` (2026-12-08, `bb3ab088745d`, AMD Ryzen 5 8600G w/ Radeon 760M Graphics, bench mode, 5 rounds) for Kova release, C, Go and Rust; Kova dev runtime from the interleaved baseline pair of the same revision (2026-12-08 12:34 +0800, 5 pairs, bench mode), the new lane's median.

Bar: Kova / reference here ≤ 1.15 × the same ratio on x86-64, per row, tier and reference.

## Runtime CPU

| Tier | Reference | Within the bar | Outside | No verdict |
| --- | --- | --- | --- | --- |
| dev | C | 4 | 5 | 0 |
| dev | Go | 6 | 15 | 1 |
| dev | Rust | 5 | 16 | 1 |
| release | C | 5 | 4 | 0 |
| release | Go | 12 | 10 | 0 |
| release | Rust | 9 | 13 | 0 |

| Row | Tier | Reference | Kova CPU | Reference CPU | Kova / reference | x86-64 | Bar |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `sort-main` | dev | C | 2,515.3 ms | 353.8 ms | 7.109× | 5.314× | outside |
| `sort-main` | dev | Go | 2,515.3 ms | 1,567.0 ms | 1.605× | 1.370× | outside |
| `sort-main` | dev | Rust | 2,515.3 ms | 279.0 ms | 9.015× | 6.415× | outside |
| `sort-main` | release | C | 472.3 ms | 353.8 ms | 1.335× | 1.362× | within |
| `sort-main` | release | Go | 472.3 ms | 1,567.0 ms | 0.301× | 0.351× | within |
| `sort-main` | release | Rust | 472.3 ms | 279.0 ms | 1.693× | 1.644× | within |
| `map-main` | dev | C | 796.5 ms | 97.0 ms | 8.211× | 3.978× | outside |
| `map-main` | dev | Go | 796.5 ms | 415.2 ms | 1.919× | 2.195× | within |
| `map-main` | dev | Rust | 796.5 ms | 262.5 ms | 3.034× | 2.087× | outside |
| `map-main` | release | C | 220.7 ms | 97.0 ms | 2.275× | 1.499× | outside |
| `map-main` | release | Go | 220.7 ms | 415.2 ms | 0.532× | 0.827× | within |
| `map-main` | release | Rust | 220.7 ms | 262.5 ms | 0.841× | 0.787× | within |
| `lru-main` | dev | C | 1,464.6 ms | 194.1 ms | 7.546× | 4.995× | outside |
| `lru-main` | dev | Go | 1,464.6 ms | 696.6 ms | 2.102× | 1.778× | outside |
| `lru-main` | dev | Rust | 1,464.6 ms | 246.4 ms | 5.944× | 4.431× | outside |
| `lru-main` | release | C | 371.2 ms | 194.1 ms | 1.912× | 1.573× | outside |
| `lru-main` | release | Go | 371.2 ms | 696.6 ms | 0.533× | 0.560× | within |
| `lru-main` | release | Rust | 371.2 ms | 246.4 ms | 1.506× | 1.395× | within |
| `trees-main` | dev | C | 1,264.5 ms | 1,101.6 ms | 1.148× | 1.930× | within |
| `trees-main` | dev | Go | 1,264.5 ms | 1,036.2 ms | 1.220× | 0.803× | outside |
| `trees-main` | dev | Rust | 1,264.5 ms | 1,164.5 ms | 1.086× | 1.710× | within |
| `trees-main` | release | C | 837.6 ms | 1,101.6 ms | 0.760× | 1.040× | within |
| `trees-main` | release | Go | 837.6 ms | 1,036.2 ms | 0.808× | 0.433× | outside |
| `trees-main` | release | Rust | 837.6 ms | 1,164.5 ms | 0.719× | 0.922× | within |
| `json-main` | dev | Go | 807.8 ms | 620.9 ms | 1.301× | 0.955× | outside |
| `json-main` | dev | Rust | 807.8 ms | 232.4 ms | 3.476× | 1.456× | outside |
| `json-main` | release | Go | 292.9 ms | 620.9 ms | 0.472× | 0.315× | outside |
| `json-main` | release | Rust | 292.9 ms | 232.4 ms | 1.260× | 0.480× | outside |
| `sieve-main` | dev | C | 2,467.5 ms | 488.5 ms | 5.051× | 1.750× | outside |
| `sieve-main` | dev | Go | 2,467.5 ms | 2,956.7 ms | 0.835× | 1.527× | within |
| `sieve-main` | dev | Rust | 2,467.5 ms | 493.7 ms | 4.998× | 1.727× | outside |
| `sieve-main` | release | C | 613.4 ms | 488.5 ms | 1.256× | 1.016× | outside |
| `sieve-main` | release | Go | 613.4 ms | 2,956.7 ms | 0.207× | 0.886× | within |
| `sieve-main` | release | Rust | 613.4 ms | 493.7 ms | 1.242× | 1.003× | outside |
| `raytrace-main` | dev | C | 3,346.6 ms | 147.1 ms | 22.755× | 20.152× | within |
| `raytrace-main` | dev | Go | 3,346.6 ms | 231.7 ms | 14.446× | 10.543× | outside |
| `raytrace-main` | dev | Rust | 3,346.6 ms | 146.5 ms | 22.846× | 20.209× | within |
| `raytrace-main` | release | C | 155.0 ms | 147.1 ms | 1.054× | 1.036× | within |
| `raytrace-main` | release | Go | 155.0 ms | 231.7 ms | 0.669× | 0.542× | outside |
| `raytrace-main` | release | Rust | 155.0 ms | 146.5 ms | 1.058× | 1.039× | within |
| `nbody-main` | dev | C | 3,799.4 ms | 173.2 ms | 21.933× | 17.428× | outside |
| `nbody-main` | dev | Go | 3,799.4 ms | 174.4 ms | 21.782× | 16.043× | outside |
| `nbody-main` | dev | Rust | 3,799.4 ms | 115.7 ms | 32.832× | 25.706× | outside |
| `nbody-main` | release | C | 183.7 ms | 173.2 ms | 1.061× | 1.127× | within |
| `nbody-main` | release | Go | 183.7 ms | 174.4 ms | 1.053× | 1.037× | within |
| `nbody-main` | release | Rust | 183.7 ms | 115.7 ms | 1.588× | 1.662× | within |
| `spectralnorm-main` | dev | C | 1,052.0 ms | 253.1 ms | 4.157× | 4.582× | within |
| `spectralnorm-main` | dev | Go | 1,052.0 ms | 363.8 ms | 2.891× | 4.283× | within |
| `spectralnorm-main` | dev | Rust | 1,052.0 ms | 263.1 ms | 3.998× | 4.319× | within |
| `spectralnorm-main` | release | C | 309.2 ms | 253.1 ms | 1.222× | 1.022× | outside |
| `spectralnorm-main` | release | Go | 309.2 ms | 363.8 ms | 0.850× | 0.956× | within |
| `spectralnorm-main` | release | Rust | 309.2 ms | 263.1 ms | 1.175× | 0.964× | outside |
| `mandelbrot-main` | dev | C | 558.0 ms | 307.4 ms | 1.815× | 2.026× | within |
| `mandelbrot-main` | dev | Go | 558.0 ms | 402.3 ms | 1.387× | 1.843× | within |
| `mandelbrot-main` | dev | Rust | 558.0 ms | 305.7 ms | 1.825× | 1.862× | within |
| `mandelbrot-main` | release | C | 312.4 ms | 307.4 ms | 1.016× | 1.043× | within |
| `mandelbrot-main` | release | Go | 312.4 ms | 402.3 ms | 0.777× | 0.949× | within |
| `mandelbrot-main` | release | Rust | 312.4 ms | 305.7 ms | 1.022× | 0.958× | within |
| `lox/binary_trees/smoke` | dev | Go | 42.7 ms | 8.1 ms | 5.298× | 4.260× | outside |
| `lox/binary_trees/smoke` | dev | Rust | 42.7 ms | 7.4 ms | 5.794× | 4.687× | outside |
| `lox/binary_trees/smoke` | release | Go | 8.5 ms | 8.1 ms | 1.054× | 0.857× | outside |
| `lox/binary_trees/smoke` | release | Rust | 8.5 ms | 7.4 ms | 1.153× | 0.943× | outside |
| `lox/equality/smoke` | dev | Go | 36.7 ms | 6.0 ms | 6.121× | 4.028× | outside |
| `lox/equality/smoke` | dev | Rust | 36.7 ms | 7.0 ms | 5.277× | 3.457× | outside |
| `lox/equality/smoke` | release | Go | 8.1 ms | 6.0 ms | 1.352× | 1.081× | outside |
| `lox/equality/smoke` | release | Rust | 8.1 ms | 7.0 ms | 1.166× | 0.928× | outside |
| `lox/fib/smoke` | dev | Go | 52.1 ms | 9.5 ms | 5.465× | 4.180× | outside |
| `lox/fib/smoke` | dev | Rust | 52.1 ms | 7.9 ms | 6.581× | 4.768× | outside |
| `lox/fib/smoke` | release | Go | 10.6 ms | 9.5 ms | 1.115× | 0.818× | outside |
| `lox/fib/smoke` | release | Rust | 10.6 ms | 7.9 ms | 1.343× | 0.933× | outside |
| `lox/instantiation/smoke` | dev | Go | 88.4 ms | 12.3 ms | 7.165× | 4.811× | outside |
| `lox/instantiation/smoke` | dev | Rust | 88.4 ms | 7.3 ms | 12.119× | 7.135× | outside |
| `lox/instantiation/smoke` | release | Go | 13.5 ms | 12.3 ms | 1.096× | 0.817× | outside |
| `lox/instantiation/smoke` | release | Rust | 13.5 ms | 7.3 ms | 1.854× | 1.212× | outside |
| `lox/invocation/smoke` | dev | Go | 76.1 ms | 10.9 ms | 6.972× | 4.572× | outside |
| `lox/invocation/smoke` | dev | Rust | 76.1 ms | 7.7 ms | 9.931× | 6.349× | outside |
| `lox/invocation/smoke` | release | Go | 12.5 ms | 10.9 ms | 1.144× | 0.816× | outside |
| `lox/invocation/smoke` | release | Rust | 12.5 ms | 7.7 ms | 1.629× | 1.133× | outside |
| `lox/method_call/smoke` | dev | Go | 126.5 ms | 19.7 ms | 6.413× | 5.301× | outside |
| `lox/method_call/smoke` | dev | Rust | 126.5 ms | 19.0 ms | 6.676× | 4.758× | outside |
| `lox/method_call/smoke` | release | Go | 21.2 ms | 19.7 ms | 1.075× | 0.939× | within |
| `lox/method_call/smoke` | release | Rust | 21.2 ms | 19.0 ms | 1.119× | 0.843× | outside |
| `lox/properties/smoke` | dev | Go | 88.3 ms | 15.1 ms | 5.844× | 4.392× | outside |
| `lox/properties/smoke` | dev | Rust | 88.3 ms | 12.1 ms | 7.292× | 4.729× | outside |
| `lox/properties/smoke` | release | Go | 15.2 ms | 15.1 ms | 1.007× | 0.812× | outside |
| `lox/properties/smoke` | release | Rust | 15.2 ms | 12.1 ms | 1.257× | 0.874× | outside |
| `lox/string_equality/smoke` | dev | Go | 769.3 ms | 71.5 ms | 10.758× | 7.042× | outside |
| `lox/string_equality/smoke` | dev | Rust | 769.3 ms | 128.5 ms | 5.988× | 4.228× | outside |
| `lox/string_equality/smoke` | release | Go | 112.6 ms | 71.5 ms | 1.575× | 1.373× | within |
| `lox/string_equality/smoke` | release | Rust | 112.6 ms | 128.5 ms | 0.877× | 0.824× | within |
| `lox/trees/smoke` | dev | Go | 69.2 ms | 13.3 ms | 5.184× | 4.610× | within |
| `lox/trees/smoke` | dev | Rust | 69.2 ms | 11.3 ms | 6.125× | 4.853× | outside |
| `lox/trees/smoke` | release | Go | 14.0 ms | 13.3 ms | 1.048× | 0.958× | within |
| `lox/trees/smoke` | release | Rust | 14.0 ms | 11.3 ms | 1.238× | 1.009× | outside |
| `lox/zoo/smoke` | dev | Go | 37.9 ms | 6.5 ms | 5.820× | 4.040× | outside |
| `lox/zoo/smoke` | dev | Rust | 37.9 ms | 5.0 ms | 7.575× | 4.785× | outside |
| `lox/zoo/smoke` | release | Go | 6.7 ms | 6.5 ms | 1.032× | 0.744× | outside |
| `lox/zoo/smoke` | release | Rust | 6.7 ms | 5.0 ms | 1.343× | 0.881× | outside |
| `lox/zoo_batch/smoke` | dev | Go | 1.3206 µs/op | 0.2108 µs/op | 6.266× | — | no x86-64 ratio |
| `lox/zoo_batch/smoke` | dev | Rust | 1.3206 µs/op | 0.1657 µs/op | 7.971× | — | no x86-64 ratio |
| `lox/zoo_batch/smoke` | release | Go | 0.2249 µs/op | 0.2108 µs/op | 1.067× | 1.052× | within |
| `lox/zoo_batch/smoke` | release | Rust | 0.2249 µs/op | 0.1657 µs/op | 1.357× | 0.924× | outside |
| `loc/5000` | dev | Go | 939.5 ms | 297.9 ms | 3.154× | 3.236× | within |
| `loc/5000` | dev | Rust | 939.5 ms | 237.0 ms | 3.964× | 4.389× | within |
| `loc/5000` | release | Go | 312.3 ms | 297.9 ms | 1.048× | 1.047× | within |
| `loc/5000` | release | Rust | 312.3 ms | 237.0 ms | 1.317× | 1.420× | within |

CPU is per run, except Lox zoo batch: per operation, as its work varies with speed.

## Runtime peak RSS

| Row | Tier | Kova MiB | RSS / C | x86-64 | RSS / Go | x86-64 | RSS / Rust | x86-64 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `sort-main` | dev | 126.1 | 1.084× | 1.088× | 0.678× | 0.544× | 1.078× | 1.082× |
| `sort-main` | release | 126.1 | 1.084× | 1.058× | 0.678× | 0.529× | 1.078× | 1.053× |
| `map-main` | dev | 84.2 | 1.230× | 1.242× | 0.752× | 0.766× | 0.709× | 0.710× |
| `map-main` | release | 84.2 | 1.230× | 1.198× | 0.752× | 0.739× | 0.709× | 0.684× |
| `lru-main` | dev | 12.2 | 1.436× | 1.481× | 0.432× | 0.471× | 0.974× | 0.942× |
| `lru-main` | release | 12.2 | 1.435× | 1.479× | 0.432× | 0.471× | 0.974× | 0.941× |
| `trees-main` | dev | 34.2 | 1.011× | 1.019× | 0.544× | 0.747× | 0.995× | 1.004× |
| `trees-main` | release | 34.2 | 1.010× | 1.019× | 0.544× | 0.747× | 0.995× | 1.003× |
| `json-main` | dev | 180.1 | — | — | 0.594× | 0.519× | 0.346× | 0.330× |
| `json-main` | release | 176.1 | — | — | 0.581× | 0.535× | 0.339× | 0.340× |
| `sieve-main` | dev | 48.2 | 0.995× | 0.981× | 0.493× | 0.492× | 0.979× | 0.971× |
| `sieve-main` | release | 48.2 | 0.995× | 0.981× | 0.493× | 0.491× | 0.979× | 0.970× |
| `raytrace-main` | dev | 2.2 | 1.528× | 1.054× | 1.173× | 1.092× | 1.256× | 1.012× |
| `raytrace-main` | release | 2.2 | 1.520× | 1.039× | 1.166× | 1.077× | 1.249× | 0.998× |
| `nbody-main` | dev | 2.2 | 1.659× | 1.068× | 1.256× | 1.089× | 1.341× | 1.054× |
| `nbody-main` | release | 2.2 | 1.662× | 1.065× | 1.258× | 1.085× | 1.343× | 1.051× |
| `spectralnorm-main` | dev | 2.3 | 1.564× | 1.068× | 1.210× | 1.122× | 1.285× | 1.027× |
| `spectralnorm-main` | release | 2.3 | 1.564× | 1.063× | 1.210× | 1.116× | 1.285× | 1.021× |
| `mandelbrot-main` | dev | 2.2 | 1.674× | 1.129× | 0.765× | 0.703× | 1.341× | 0.995× |
| `mandelbrot-main` | release | 2.2 | 1.674× | 1.129× | 0.765× | 0.703× | 1.341× | 0.995× |
| `lox/binary_trees/smoke` | dev | 4.6 | — | — | 0.691× | 0.654× | 1.993× | 1.648× |
| `lox/binary_trees/smoke` | release | 4.3 | — | — | 0.649× | 0.618× | 1.871× | 1.558× |
| `lox/equality/smoke` | dev | 4.5 | — | — | 1.182× | 1.145× | 2.156× | 1.765× |
| `lox/equality/smoke` | release | 4.3 | — | — | 1.139× | 1.112× | 2.079× | 1.714× |
| `lox/fib/smoke` | dev | 4.6 | — | — | 0.668× | 0.658× | 2.099× | 1.762× |
| `lox/fib/smoke` | release | 4.4 | — | — | 0.631× | 0.625× | 1.982× | 1.674× |
| `lox/instantiation/smoke` | dev | 4.5 | — | — | 0.671× | 0.635× | 2.154× | 1.774× |
| `lox/instantiation/smoke` | release | 4.3 | — | — | 0.648× | 0.617× | 2.079× | 1.725× |
| `lox/invocation/smoke` | dev | 4.5 | — | — | 0.659× | 0.635× | 2.043× | 1.700× |
| `lox/invocation/smoke` | release | 4.3 | — | — | 0.636× | 0.617× | 1.971× | 1.653× |
| `lox/method_call/smoke` | dev | 4.5 | — | — | 0.672× | 0.624× | 2.034× | 1.717× |
| `lox/method_call/smoke` | release | 4.3 | — | — | 0.648× | 0.607× | 1.963× | 1.671× |
| `lox/properties/smoke` | dev | 6.5 | — | — | 0.972× | 0.920× | 2.943× | 2.525× |
| `lox/properties/smoke` | release | 6.3 | — | — | 0.948× | 0.903× | 2.870× | 2.476× |
| `lox/string_equality/smoke` | dev | 6.5 | — | — | 1.555× | 1.512× | 1.648× | 1.915× |
| `lox/string_equality/smoke` | release | 6.3 | — | — | 1.517× | 1.483× | 1.608× | 1.878× |
| `lox/trees/smoke` | dev | 8.6 | — | — | 1.104× | 1.071× | 1.750× | 2.260× |
| `lox/trees/smoke` | release | 8.4 | — | — | 1.073× | 1.044× | 1.700× | 2.203× |
| `lox/zoo/smoke` | dev | 4.5 | — | — | 0.674× | 0.650× | 2.166× | 1.754× |
| `lox/zoo/smoke` | release | 4.3 | — | — | 0.648× | 0.629× | 2.079× | 1.697× |
| `lox/zoo_batch/smoke` | dev | 4.5 | — | — | 0.652× | — | 2.184× | — |
| `lox/zoo_batch/smoke` | release | 4.3 | — | — | 0.625× | 0.619× | 2.095× | 1.645× |
| `loc/5000` | dev | 4.3 | — | — | 0.567× | 0.599× | 0.216× | 1.737× |
| `loc/5000` | release | 4.3 | — | — | 0.566× | 0.594× | 0.215× | 1.722× |

## Build cost

One cold build (empty caches: Go builds its standard library) and one edit build (a one-line change) per tier and lane. Kova dev compares with `go build -gcflags=-N -l` and a Cargo debug build, release with `go build` and `cargo build --release`. Here, Clang is the hand-written C port's compile and link; on x86-64 it is the frozen Clang -O2 replay of the captured C build, a different program. RSS is the largest process's peak.

| Workload | Tier | Cache | Kova CPU ms | Kova RSS MiB | CPU / Clang | CPU / Go | CPU / Rust | x86-64 Kova CPU ms | x86-64 Kova RSS MiB | x86-64 / Clang | x86-64 / Go | x86-64 / Rust |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `sort` | dev | cold | 14.1 | 48.7 | — | 0.003× | 0.073× | 28.4 | 41.9 | — | 0.004× | 0.137× |
| `sort` | dev | edit | 13.9 | 48.0 | — | 0.121× | 0.103× | 26.2 | 40.8 | — | 0.165× | 0.201× |
| `sort` | release | cold | 19.1 | 50.3 | 0.307× | 0.004× | 0.105× | 33.5 | 44.5 | 0.121× | 0.004× | 0.144× |
| `sort` | release | edit | 16.5 | 48.1 | 0.272× | 0.131× | 0.091× | 32.5 | 43.3 | 0.117× | 0.193× | 0.141× |
| `map` | dev | cold | 13.6 | 48.9 | — | 0.003× | 0.057× | 28.7 | 42.9 | — | 0.004× | 0.119× |
| `map` | dev | edit | 13.6 | 48.6 | — | 0.120× | 0.092× | 29.8 | 41.8 | — | 0.204× | 0.219× |
| `map` | release | cold | 17.8 | 50.5 | 0.386× | 0.004× | 0.095× | 34.2 | 45.0 | 0.110× | 0.004× | 0.140× |
| `map` | release | edit | 15.9 | 49.6 | 0.342× | 0.143× | 0.085× | 33.4 | 43.8 | 0.108× | 0.224× | 0.141× |
| `lru` | dev | cold | 15.1 | 53.0 | — | 0.003× | 0.063× | 30.9 | 43.8 | — | 0.004× | 0.129× |
| `lru` | dev | edit | 14.5 | 50.4 | — | 0.127× | 0.098× | 29.2 | 42.6 | — | 0.199× | 0.216× |
| `lru` | release | cold | 20.2 | 53.3 | 0.370× | 0.004× | 0.105× | 37.0 | 45.6 | 0.107× | 0.005× | 0.146× |
| `lru` | release | edit | 19.2 | 51.6 | 0.353× | 0.160× | 0.096× | 36.2 | 44.4 | 0.106× | 0.231× | 0.146× |
| `trees` | dev | cold | 13.3 | 45.9 | — | 0.003× | 0.094× | 24.8 | 40.8 | — | 0.003× | 0.174× |
| `trees` | dev | edit | 11.6 | 44.4 | — | 0.107× | 0.097× | 23.3 | 39.7 | — | 0.158× | 0.215× |
| `trees` | release | cold | 12.8 | 46.2 | 0.412× | 0.003× | 0.124× | 24.9 | 41.2 | 0.124× | 0.003× | 0.211× |
| `trees` | release | edit | 12.1 | 43.6 | 0.395× | 0.109× | 0.125× | 23.8 | 40.3 | 0.117× | 0.163× | 0.205× |
| `json` | dev | cold | 16.6 | 50.2 | — | 0.003× | 0.008× | 32.3 | 43.6 | — | 0.003× | 0.010× |
| `json` | dev | edit | 15.0 | 49.7 | — | 0.093× | 0.091× | 34.0 | 42.6 | — | 0.172× | 0.195× |
| `json` | release | cold | 20.5 | 54.5 | — | 0.003× | 0.008× | 39.7 | 45.4 | 0.077× | 0.004× | 0.008× |
| `json` | release | edit | 20.4 | 50.9 | — | 0.128× | 0.044× | 38.1 | 44.5 | 0.074× | 0.196× | 0.054× |
| `sieve` | dev | cold | 12.1 | 47.3 | — | 0.002× | 0.080× | 25.0 | 40.8 | — | 0.003× | 0.157× |
| `sieve` | dev | edit | 12.2 | 46.7 | — | 0.112× | 0.099× | 23.4 | 39.8 | — | 0.160× | 0.212× |
| `sieve` | release | cold | 13.2 | 46.4 | 0.295× | 0.003× | 0.109× | 25.6 | 41.4 | 0.126× | 0.003× | 0.179× |
| `sieve` | release | edit | 12.3 | 47.7 | 0.279× | 0.110× | 0.101× | 24.6 | 40.4 | 0.124× | 0.167× | 0.173× |
| `set` | dev | cold | 13.9 | 49.4 | — | — | — | 28.0 | 42.7 | — | — | — |
| `set` | dev | edit | 13.7 | 49.2 | — | — | — | 27.0 | 41.6 | — | — | — |
| `set` | release | cold | 16.6 | 51.9 | — | — | — | 33.2 | 43.5 | 0.115× | — | — |
| `set` | release | edit | 15.2 | 46.8 | — | — | — | 32.0 | 42.4 | 0.111× | — | — |
| `raytrace` | dev | cold | 16.0 | 51.1 | — | 0.003× | 0.094× | 30.1 | 43.1 | — | 0.004× | 0.155× |
| `raytrace` | dev | edit | 14.0 | 50.1 | — | 0.108× | 0.106× | 28.5 | 41.9 | — | 0.158× | 0.236× |
| `raytrace` | release | cold | 17.0 | 49.0 | 0.256× | 0.003× | 0.109× | 34.4 | 43.2 | — | 0.004× | 0.162× |
| `raytrace` | release | edit | 16.6 | 48.2 | 0.257× | 0.120× | 0.106× | 34.1 | 41.8 | — | 0.172× | 0.160× |
| `nbody` | dev | cold | 12.6 | 45.3 | — | 0.002× | 0.090× | 25.3 | 40.9 | — | 0.003× | 0.173× |
| `nbody` | dev | edit | 12.0 | 45.9 | — | 0.103× | 0.103× | 23.7 | 39.8 | — | 0.151× | 0.209× |
| `nbody` | release | cold | 13.8 | 50.5 | 0.315× | 0.003× | 0.118× | 26.9 | 42.3 | — | 0.003× | 0.193× |
| `nbody` | release | edit | 12.7 | 51.0 | 0.309× | 0.102× | 0.106× | 25.9 | 41.2 | — | 0.168× | 0.187× |
| `spectralnorm` | dev | cold | 12.9 | 47.6 | — | 0.002× | 0.090× | 24.6 | 40.6 | — | 0.003× | 0.163× |
| `spectralnorm` | dev | edit | 12.6 | 48.2 | — | 0.108× | 0.110× | 23.7 | 39.4 | — | 0.162× | 0.216× |
| `spectralnorm` | release | cold | 12.3 | 50.4 | 0.322× | 0.002× | 0.117× | 26.3 | 42.3 | — | 0.003× | 0.211× |
| `spectralnorm` | release | edit | 11.5 | 47.7 | 0.317× | 0.100× | 0.107× | 25.3 | 41.1 | — | 0.169× | 0.205× |
| `mandelbrot` | dev | cold | 13.3 | 46.7 | — | 0.003× | 0.082× | 27.6 | 41.8 | — | 0.003× | 0.155× |
| `mandelbrot` | dev | edit | 12.6 | 49.7 | — | 0.103× | 0.104× | 25.3 | 40.7 | — | 0.158× | 0.222× |
| `mandelbrot` | release | cold | 14.5 | 49.5 | 0.458× | 0.003× | 0.121× | 29.7 | 42.3 | — | 0.004× | 0.192× |
| `mandelbrot` | release | edit | 13.7 | 48.5 | 0.410× | 0.114× | 0.119× | 27.5 | 41.2 | — | 0.172× | 0.184× |
| `lox` | dev | cold | 28.2 | 56.0 | — | 0.005× | 0.020× | 54.0 | 52.1 | — | 0.006× | 0.083× |
| `lox` | dev | edit | 26.9 | 56.6 | — | 0.163× | 0.141× | 50.6 | 50.8 | — | 0.224× | 0.281× |
| `lox` | release | cold | 43.5 | 62.0 | — | 0.007× | 0.048× | 90.3 | 57.4 | 0.059× | 0.010× | 0.065× |
| `lox` | release | edit | 42.3 | 62.5 | — | 0.221× | 0.049× | 88.2 | 56.3 | 0.059× | 0.306× | 0.064× |
| `loc` | dev | cold | 23.0 | 54.5 | — | 0.003× | 0.042× | 44.2 | 48.1 | — | 0.005× | 0.067× |
| `loc` | dev | edit | 23.1 | 54.1 | — | 0.131× | 0.134× | 41.4 | 47.0 | — | 0.191× | 0.238× |
| `loc` | release | cold | 33.0 | 61.4 | — | 0.005× | 0.038× | 63.1 | 53.7 | 0.048× | 0.007× | 0.047× |
| `loc` | release | edit | 31.9 | 58.1 | — | 0.167× | 0.037× | 61.9 | 50.7 | 0.047× | 0.266× | 0.046× |
| `text_walks` | dev | cold | 12.8 | 46.9 | — | — | — | 25.1 | 41.1 | — | — | — |
| `text_walks` | dev | edit | 11.8 | 48.0 | — | — | — | 24.1 | 40.0 | — | — | — |
| `text_walks` | release | cold | 14.0 | 48.8 | — | — | — | 29.4 | 42.6 | 0.058× | — | — |
| `text_walks` | release | edit | 13.6 | 47.9 | — | — | — | 26.9 | 40.9 | 0.053× | — | — |
| `10k` | dev | cold | 53.6 | 87.2 | — | — | — | 123.8 | 78.7 | — | — | — |
| `10k` | dev | edit | 50.6 | 87.0 | — | — | — | 112.5 | 77.6 | — | — | — |
| `10k` | release | cold | 109.8 | 93.6 | — | — | — | 228.8 | 83.0 | — | — | — |
| `10k` | release | edit | 112.0 | 91.7 | — | — | — | 215.9 | 81.9 | — | — | — |
| `30k` | dev | cold | 134.4 | 160.1 | — | — | — | 305.1 | 151.0 | — | — | — |
| `30k` | dev | edit | 122.2 | 160.4 | — | — | — | 288.6 | 149.9 | — | — | — |
| `30k` | release | cold | 297.1 | 160.8 | — | — | — | 599.9 | 154.6 | — | — | — |
| `30k` | release | edit | 286.9 | 158.3 | — | — | — | 584.2 | 153.6 | — | — | — |
| `100k` | dev | cold | 419.5 | 420.8 | — | — | — | 957.1 | 410.8 | — | — | — |
| `100k` | dev | edit | 384.5 | 420.8 | — | — | — | 903.0 | 409.7 | — | — | — |
| `100k` | release | cold | 962.9 | 421.5 | — | — | — | 1,930.2 | 413.0 | — | — | — |
| `100k` | release | edit | 937.6 | 422.2 | — | — | — | 1,879.2 | 411.9 | — | — | — |
| `llm_server` | dev | cold | 78.6 | 103.0 | — | 0.005× | — | 159.7 | 94.1 | — | 0.007× | — |
| `llm_server` | dev | edit | 73.2 | 99.8 | — | 0.209× | — | 152.5 | 92.9 | — | 0.351× | — |
| `llm_server` | release | cold | 151.6 | 109.2 | — | 0.010× | — | 287.5 | 102.5 | 0.025× | 0.013× | — |
| `llm_server` | release | edit | 146.9 | 107.2 | — | 0.412× | — | 281.9 | 104.1 | 0.047× | 0.622× | — |
| `http_tls` | dev | cold | 52.7 | 85.2 | — | — | — | 111.2 | 76.1 | — | — | — |
| `http_tls` | dev | edit | 50.6 | 82.8 | — | — | — | 104.9 | 74.9 | — | — | — |
| `http_tls` | release | cold | 104.6 | 91.9 | — | — | — | 193.0 | 85.9 | — | — | — |
| `http_tls` | release | edit | 99.3 | 93.1 | — | — | — | 187.6 | 84.6 | — | — | — |
