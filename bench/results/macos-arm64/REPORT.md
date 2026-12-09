# macos-arm64: runtime and build smoke test

**Date:** 2026-12-10T02:27:41+08:00 · **Commit:** `f7728ecea937469eeae1ea5f1a80a9f3f788e106` · **Host:** Apple M4 Pro, 14 CPUs, 48 GiB, macOS 27.2 (Darwin 27.2.0), 16 KiB pages.

Tools: Apple clang version 21.0.0; go version go1.27.3 darwin/arm64; rustc 1.99.1; zig 0.17.1.

Load average (1, 5, 15 min): [3.24, 5.58, 4.01] at start, [5.5, 4.76, 3.95] at end.

A smoke test, not a scoreboard run: median of 3 readings per runtime lane, lanes rotated per round, one cold and one edit reading per build, under whatever else the host was running. CPU is user plus system time and RSS the peak resident set, both from `wait4`. Not measured here: bench mode (CPU isolation, frequency cap, cache and bandwidth partitioning); CPU pinning; perf counters; pinned hash seeds; Kova via C and matched C lanes (x86-64 capture); Lox full inputs and the larger LOC trees (left out of the default x86-64 run too).

Kova is built ReleaseFast from the commit. Hand-written C is the host's clang -O2 with the x86-64 flags less `-march=x86-64`; Go and Rust use their default target (the target's baseline). Ratios are Kova divided by the reference; lower is better.

x86-64 ratios: `bench/results/latest.json.gz` (2026-12-10, `876fc5bb8945`, AMD Ryzen 5 8600G w/ Radeon 760M Graphics, bench mode, 5 rounds) for Kova release, C, Go and Rust; Kova dev runtime from the interleaved baseline pair of the same revision (2026-12-10 02:02 +0800, 5 pairs, bench mode), the new lane's median.

Bar: Kova / reference here ≤ 1.15 × the same ratio on x86-64, per row, tier and reference.

## Runtime CPU

| Tier | Reference | Within the bar | Outside | No verdict |
| --- | --- | --- | --- | --- |
| dev | C | 4 | 5 | 0 |
| dev | Go | 4 | 15 | 3 |
| dev | Rust | 4 | 15 | 3 |
| release | C | 7 | 2 | 0 |
| release | Go | 7 | 15 | 0 |
| release | Rust | 11 | 11 | 0 |

| Row | Tier | Reference | Kova CPU | Reference CPU | Kova / reference | x86-64 | Bar |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `sort-main` | dev | C | 2,429.4 ms | 336.1 ms | 7.227× | 5.212× | outside |
| `sort-main` | dev | Go | 2,429.4 ms | 1,534.1 ms | 1.584× | 1.330× | outside |
| `sort-main` | dev | Rust | 2,429.4 ms | 275.1 ms | 8.831× | 6.240× | outside |
| `sort-main` | release | C | 422.3 ms | 336.1 ms | 1.256× | 1.131× | within |
| `sort-main` | release | Go | 422.3 ms | 1,534.1 ms | 0.275× | 0.289× | within |
| `sort-main` | release | Rust | 422.3 ms | 275.1 ms | 1.535× | 1.354× | within |
| `map-main` | dev | C | 588.9 ms | 88.6 ms | 6.644× | 3.898× | outside |
| `map-main` | dev | Go | 588.9 ms | 332.1 ms | 1.773× | 2.168× | within |
| `map-main` | dev | Rust | 588.9 ms | 226.5 ms | 2.600× | 2.081× | outside |
| `map-main` | release | C | 145.6 ms | 88.6 ms | 1.642× | 1.152× | outside |
| `map-main` | release | Go | 145.6 ms | 332.1 ms | 0.438× | 0.641× | within |
| `map-main` | release | Rust | 145.6 ms | 226.5 ms | 0.643× | 0.615× | within |
| `lru-main` | dev | C | 1,393.0 ms | 185.3 ms | 7.516× | 4.943× | outside |
| `lru-main` | dev | Go | 1,393.0 ms | 516.7 ms | 2.696× | 1.737× | outside |
| `lru-main` | dev | Rust | 1,393.0 ms | 233.1 ms | 5.975× | 4.390× | outside |
| `lru-main` | release | C | 302.1 ms | 185.3 ms | 1.630× | 1.502× | within |
| `lru-main` | release | Go | 302.1 ms | 516.7 ms | 0.585× | 0.528× | within |
| `lru-main` | release | Rust | 302.1 ms | 233.1 ms | 1.296× | 1.334× | within |
| `trees-main` | dev | C | 927.0 ms | 739.9 ms | 1.253× | 1.625× | within |
| `trees-main` | dev | Go | 927.0 ms | 1,046.0 ms | 0.886× | 0.672× | outside |
| `trees-main` | dev | Rust | 927.0 ms | 833.3 ms | 1.113× | 1.428× | within |
| `trees-main` | release | C | 480.7 ms | 739.9 ms | 0.650× | 0.909× | within |
| `trees-main` | release | Go | 480.7 ms | 1,046.0 ms | 0.460× | 0.376× | outside |
| `trees-main` | release | Rust | 480.7 ms | 833.3 ms | 0.577× | 0.799× | within |
| `json-main` | dev | Go | 784.9 ms | 579.4 ms | 1.355× | — | no x86-64 ratio |
| `json-main` | dev | Rust | 784.9 ms | 277.2 ms | 2.832× | — | no x86-64 ratio |
| `json-main` | release | Go | 207.5 ms | 579.4 ms | 0.358× | 0.255× | outside |
| `json-main` | release | Rust | 207.5 ms | 277.2 ms | 0.749× | 0.401× | outside |
| `sieve-main` | dev | C | 1,152.9 ms | 506.8 ms | 2.275× | 1.768× | outside |
| `sieve-main` | dev | Go | 1,152.9 ms | 601.3 ms | 1.917× | 1.542× | outside |
| `sieve-main` | dev | Rust | 1,152.9 ms | 530.6 ms | 2.173× | 1.731× | outside |
| `sieve-main` | release | C | 664.0 ms | 506.8 ms | 1.310× | 0.919× | outside |
| `sieve-main` | release | Go | 664.0 ms | 601.3 ms | 1.104× | 0.801× | outside |
| `sieve-main` | release | Rust | 664.0 ms | 530.6 ms | 1.252× | 0.900× | outside |
| `raytrace-main` | dev | C | 3,144.5 ms | 147.2 ms | 21.364× | 19.468× | within |
| `raytrace-main` | dev | Go | 3,144.5 ms | 230.9 ms | 13.621× | 10.259× | outside |
| `raytrace-main` | dev | Rust | 3,144.5 ms | 145.8 ms | 21.569× | 19.782× | within |
| `raytrace-main` | release | C | 151.9 ms | 147.2 ms | 1.032× | 0.985× | within |
| `raytrace-main` | release | Go | 151.9 ms | 230.9 ms | 0.658× | 0.519× | outside |
| `raytrace-main` | release | Rust | 151.9 ms | 145.8 ms | 1.042× | 1.001× | within |
| `nbody-main` | dev | C | 3,721.3 ms | 163.7 ms | 22.739× | 17.426× | outside |
| `nbody-main` | dev | Go | 3,721.3 ms | 170.7 ms | 21.797× | 16.190× | outside |
| `nbody-main` | dev | Rust | 3,721.3 ms | 112.7 ms | 33.017× | 25.737× | outside |
| `nbody-main` | release | C | 183.9 ms | 163.7 ms | 1.124× | 1.129× | within |
| `nbody-main` | release | Go | 183.9 ms | 170.7 ms | 1.077× | 1.049× | within |
| `nbody-main` | release | Rust | 183.9 ms | 112.7 ms | 1.631× | 1.667× | within |
| `spectralnorm-main` | dev | C | 1,066.1 ms | 258.9 ms | 4.118× | 4.547× | within |
| `spectralnorm-main` | dev | Go | 1,066.1 ms | 357.8 ms | 2.980× | 4.258× | within |
| `spectralnorm-main` | dev | Rust | 1,066.1 ms | 252.8 ms | 4.218× | 4.288× | within |
| `spectralnorm-main` | release | C | 274.4 ms | 258.9 ms | 1.060× | 0.995× | within |
| `spectralnorm-main` | release | Go | 274.4 ms | 357.8 ms | 0.767× | 0.932× | within |
| `spectralnorm-main` | release | Rust | 274.4 ms | 252.8 ms | 1.086× | 0.938× | outside |
| `mandelbrot-main` | dev | C | 544.1 ms | 291.6 ms | 1.866× | 1.753× | within |
| `mandelbrot-main` | dev | Go | 544.1 ms | 370.1 ms | 1.470× | 1.595× | within |
| `mandelbrot-main` | dev | Rust | 544.1 ms | 282.3 ms | 1.927× | 1.612× | outside |
| `mandelbrot-main` | release | C | 291.7 ms | 291.6 ms | 1.000× | 1.033× | within |
| `mandelbrot-main` | release | Go | 291.7 ms | 370.1 ms | 0.788× | 0.940× | within |
| `mandelbrot-main` | release | Rust | 291.7 ms | 282.3 ms | 1.033× | 0.950× | within |
| `lox/binary_trees/smoke` | dev | Go | 39.5 ms | 11.4 ms | 3.478× | 3.149× | within |
| `lox/binary_trees/smoke` | dev | Rust | 39.5 ms | 11.4 ms | 3.465× | 3.274× | within |
| `lox/binary_trees/smoke` | release | Go | 16.3 ms | 11.4 ms | 1.433× | 0.688× | outside |
| `lox/binary_trees/smoke` | release | Rust | 16.3 ms | 11.4 ms | 1.428× | 0.715× | outside |
| `lox/equality/smoke` | dev | Go | 34.1 ms | 5.8 ms | 5.861× | 3.873× | outside |
| `lox/equality/smoke` | dev | Rust | 34.1 ms | 7.8 ms | 4.346× | 3.431× | outside |
| `lox/equality/smoke` | release | Go | 7.5 ms | 5.8 ms | 1.296× | 0.982× | outside |
| `lox/equality/smoke` | release | Rust | 7.5 ms | 7.8 ms | 0.961× | 0.870× | within |
| `lox/fib/smoke` | dev | Go | 39.6 ms | 7.9 ms | 4.988× | 3.301× | outside |
| `lox/fib/smoke` | dev | Rust | 39.6 ms | 8.3 ms | 4.794× | 3.741× | outside |
| `lox/fib/smoke` | release | Go | 7.3 ms | 7.9 ms | 0.923× | 0.630× | outside |
| `lox/fib/smoke` | release | Rust | 7.3 ms | 8.3 ms | 0.887× | 0.714× | outside |
| `lox/instantiation/smoke` | dev | Go | 67.1 ms | 10.5 ms | 6.408× | 3.763× | outside |
| `lox/instantiation/smoke` | dev | Rust | 67.1 ms | 8.2 ms | 8.149× | 5.371× | outside |
| `lox/instantiation/smoke` | release | Go | 7.9 ms | 10.5 ms | 0.752× | 0.544× | outside |
| `lox/instantiation/smoke` | release | Rust | 7.9 ms | 8.2 ms | 0.957× | 0.777× | outside |
| `lox/invocation/smoke` | dev | Go | 59.7 ms | 10.1 ms | 5.903× | 3.512× | outside |
| `lox/invocation/smoke` | dev | Rust | 59.7 ms | 7.7 ms | 7.706× | 4.832× | outside |
| `lox/invocation/smoke` | release | Go | 8.1 ms | 10.1 ms | 0.805× | 0.569× | outside |
| `lox/invocation/smoke` | release | Rust | 8.1 ms | 7.7 ms | 1.051× | 0.783× | outside |
| `lox/method_call/smoke` | dev | Go | 103.6 ms | 14.2 ms | 7.287× | 4.594× | outside |
| `lox/method_call/smoke` | dev | Rust | 103.6 ms | 17.8 ms | 5.805× | 4.050× | outside |
| `lox/method_call/smoke` | release | Go | 14.9 ms | 14.2 ms | 1.051× | 0.749× | outside |
| `lox/method_call/smoke` | release | Rust | 14.9 ms | 17.8 ms | 0.838× | 0.660× | outside |
| `lox/properties/smoke` | dev | Go | 70.6 ms | 10.6 ms | 6.640× | 3.578× | outside |
| `lox/properties/smoke` | dev | Rust | 70.6 ms | 12.0 ms | 5.873× | 3.827× | outside |
| `lox/properties/smoke` | release | Go | 9.6 ms | 10.6 ms | 0.904× | 0.603× | outside |
| `lox/properties/smoke` | release | Rust | 9.6 ms | 12.0 ms | 0.800× | 0.645× | outside |
| `lox/string_equality/smoke` | dev | Go | 702.1 ms | 71.2 ms | 9.857× | 7.427× | outside |
| `lox/string_equality/smoke` | dev | Rust | 702.1 ms | 126.0 ms | 5.574× | 4.265× | outside |
| `lox/string_equality/smoke` | release | Go | 98.0 ms | 71.2 ms | 1.376× | 1.320× | within |
| `lox/string_equality/smoke` | release | Rust | 98.0 ms | 126.0 ms | 0.778× | 0.758× | within |
| `lox/trees/smoke` | dev | Go | 55.7 ms | 9.7 ms | 5.733× | 3.716× | outside |
| `lox/trees/smoke` | dev | Rust | 55.7 ms | 11.1 ms | 4.996× | 3.963× | outside |
| `lox/trees/smoke` | release | Go | 10.2 ms | 9.7 ms | 1.051× | 0.757× | outside |
| `lox/trees/smoke` | release | Rust | 10.2 ms | 11.1 ms | 0.916× | 0.807× | within |
| `lox/zoo/smoke` | dev | Go | 30.8 ms | 5.6 ms | 5.526× | 3.335× | outside |
| `lox/zoo/smoke` | dev | Rust | 30.8 ms | 5.7 ms | 5.407× | 3.904× | outside |
| `lox/zoo/smoke` | release | Go | 5.2 ms | 5.6 ms | 0.931× | 0.576× | outside |
| `lox/zoo/smoke` | release | Rust | 5.2 ms | 5.7 ms | 0.911× | 0.674× | outside |
| `lox/zoo_batch/smoke` | dev | Go | 1.0674 µs/op | 0.1482 µs/op | 7.204× | — | no x86-64 ratio |
| `lox/zoo_batch/smoke` | dev | Rust | 1.0674 µs/op | 0.1624 µs/op | 6.571× | — | no x86-64 ratio |
| `lox/zoo_batch/smoke` | release | Go | 0.1356 µs/op | 0.1482 µs/op | 0.915× | 0.763× | outside |
| `lox/zoo_batch/smoke` | release | Rust | 0.1356 µs/op | 0.1624 µs/op | 0.835× | 0.675× | outside |
| `loc/5000` | dev | Go | 952.3 ms | 316.7 ms | 3.007× | — | no x86-64 ratio |
| `loc/5000` | dev | Rust | 952.3 ms | 960.1 ms | 0.992× | — | no x86-64 ratio |
| `loc/5000` | release | Go | 348.5 ms | 316.7 ms | 1.101× | 0.954× | outside |
| `loc/5000` | release | Rust | 348.5 ms | 960.1 ms | 0.363× | 1.292× | within |

CPU is per run, except Lox zoo batch: per operation, as its work varies with speed.

## Runtime peak RSS

| Row | Tier | Kova MiB | RSS / C | x86-64 | RSS / Go | x86-64 | RSS / Rust | x86-64 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `sort-main` | dev | 120.9 | 1.022× | 1.088× | 0.507× | 0.544× | 1.020× | 1.082× |
| `sort-main` | release | 120.8 | 1.021× | 1.088× | 0.507× | 0.544× | 1.020× | 1.082× |
| `map-main` | dev | 79.3 | 0.946× | 1.099× | 0.695× | 0.674× | 0.517× | 0.626× |
| `map-main` | release | 79.3 | 0.945× | 1.276× | 0.695× | 0.783× | 0.517× | 0.727× |
| `lru-main` | dev | 11.5 | 1.369× | 1.394× | 0.367× | 0.441× | 0.883× | 0.886× |
| `lru-main` | release | 11.4 | 1.366× | 1.393× | 0.366× | 0.441× | 0.881× | 0.885× |
| `trees-main` | dev | 34.1 | 1.909× | 1.017× | 0.660× | 0.738× | 1.889× | 1.005× |
| `trees-main` | release | 34.1 | 1.908× | 1.017× | 0.660× | 0.737× | 1.888× | 1.004× |
| `json-main` | dev | 174.9 | — | — | 0.525× | — | 0.357× | — |
| `json-main` | release | 174.8 | — | — | 0.524× | 0.537× | 0.357× | 0.340× |
| `sieve-main` | dev | 49.6 | 1.004× | 0.981× | 0.497× | 0.492× | 1.000× | 0.970× |
| `sieve-main` | release | 49.6 | 1.003× | 0.981× | 0.496× | 0.491× | 0.999× | 0.970× |
| `raytrace-main` | dev | 2.2 | 1.248× | 1.050× | 0.560× | 1.090× | 1.110× | 1.011× |
| `raytrace-main` | release | 2.1 | 1.177× | 1.037× | 0.528× | 1.077× | 1.047× | 0.998× |
| `nbody-main` | dev | 2.0 | 1.135× | 1.070× | 0.514× | 1.089× | 1.008× | 1.052× |
| `nbody-main` | release | 2.0 | 1.126× | 1.069× | 0.510× | 1.087× | 1.000× | 1.051× |
| `spectralnorm-main` | dev | 2.0 | 1.132× | 1.047× | 0.494× | 1.122× | 0.992× | 1.038× |
| `spectralnorm-main` | release | 2.0 | 1.132× | 1.043× | 0.494× | 1.118× | 0.992× | 1.034× |
| `mandelbrot-main` | dev | 2.0 | 1.153× | 1.103× | 0.396× | 0.701× | 1.024× | 1.020× |
| `mandelbrot-main` | release | 2.0 | 1.135× | 1.103× | 0.390× | 0.701× | 1.008× | 1.020× |
| `lox/binary_trees/smoke` | dev | 3.6 | — | — | 0.405× | 0.942× | 1.347× | 2.415× |
| `lox/binary_trees/smoke` | release | 3.4 | — | — | 0.379× | 0.908× | 1.260× | 2.327× |
| `lox/equality/smoke` | dev | 3.2 | — | — | 0.542× | 1.663× | 1.331× | 2.575× |
| `lox/equality/smoke` | release | 3.1 | — | — | 0.519× | 1.625× | 1.273× | 2.516× |
| `lox/fib/smoke` | dev | 3.5 | — | — | 0.398× | 0.658× | 1.428× | 1.813× |
| `lox/fib/smoke` | release | 3.3 | — | — | 0.366× | 0.624× | 1.314× | 1.719× |
| `lox/instantiation/smoke` | dev | 3.2 | — | — | 0.365× | 0.923× | 1.338× | 2.603× |
| `lox/instantiation/smoke` | release | 3.1 | — | — | 0.349× | 0.902× | 1.279× | 2.543× |
| `lox/invocation/smoke` | dev | 3.4 | — | — | 0.369× | 0.923× | 1.327× | 2.464× |
| `lox/invocation/smoke` | release | 3.2 | — | — | 0.354× | 0.902× | 1.272× | 2.407× |
| `lox/method_call/smoke` | dev | 3.4 | — | — | 0.385× | 0.910× | 1.358× | 2.467× |
| `lox/method_call/smoke` | release | 3.2 | — | — | 0.364× | 0.886× | 1.284× | 2.401× |
| `lox/properties/smoke` | dev | 3.5 | — | — | 0.382× | 0.923× | 1.298× | 2.495× |
| `lox/properties/smoke` | release | 3.4 | — | — | 0.370× | 0.902× | 1.257× | 2.436× |
| `lox/string_equality/smoke` | dev | 4.4 | — | — | 0.682× | 1.517× | 1.316× | 1.869× |
| `lox/string_equality/smoke` | release | 4.2 | — | — | 0.663× | 1.481× | 1.278× | 1.825× |
| `lox/trees/smoke` | dev | 7.0 | — | — | 0.706× | 1.073× | 1.847× | 2.262× |
| `lox/trees/smoke` | release | 6.8 | — | — | 0.686× | 1.044× | 1.793× | 2.200× |
| `lox/zoo/smoke` | dev | 3.3 | — | — | 0.390× | 0.943× | 1.350× | 2.498× |
| `lox/zoo/smoke` | release | 3.1 | — | — | 0.369× | 0.918× | 1.280× | 2.432× |
| `lox/zoo_batch/smoke` | dev | 3.4 | — | — | 0.388× | — | 1.350× | — |
| `lox/zoo_batch/smoke` | release | 3.2 | — | — | 0.370× | 0.902× | 1.288× | 2.430× |
| `loc/5000` | dev | 3.0 | — | — | 0.305× | — | 0.877× | — |
| `loc/5000` | release | 2.9 | — | — | 0.291× | 0.578× | 0.836× | 1.702× |

## Build cost

One cold build (empty caches: Go builds its standard library) and one edit build (a one-line change) per tier and lane. Kova dev compares with `go build -gcflags=-N -l` and a Cargo debug build, release with `go build` and `cargo build --release`. Here, C is the hand-written C port's Clang `-O2` compile and link; on x86-64 the reference is Kova via C, a replay of the captured Clang build of the C that Kova's earlier back end emitted: a different program. RSS is the largest process's peak.

| Workload | Tier | Cache | Kova CPU ms | Kova RSS MiB | CPU / C | CPU / Go | CPU / Rust | x86-64 Kova CPU ms | x86-64 Kova RSS MiB | x86-64 / Kova via C | x86-64 / Go | x86-64 / Rust |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `sort` | dev | cold | 12.7 | 30.3 | — | 0.002× | 0.043× | 25.4 | 41.8 | — | 0.003× | 0.132× |
| `sort` | dev | edit | 9.9 | 26.6 | — | 0.057× | 0.038× | 18.9 | 30.6 | — | 0.124× | 0.156× |
| `sort` | release | cold | 14.4 | 31.1 | 0.130× | 0.003× | 0.042× | 31.2 | 42.7 | 0.116× | 0.004× | 0.140× |
| `sort` | release | edit | 12.3 | 28.0 | 0.105× | 0.067× | 0.037× | 24.1 | 31.2 | 0.090× | 0.149× | 0.108× |
| `map` | dev | cold | 12.5 | 31.9 | — | 0.002× | 0.034× | 26.3 | 42.5 | — | 0.003× | 0.115× |
| `map` | dev | edit | 10.0 | 26.5 | — | 0.063× | 0.037× | 19.6 | 31.0 | — | 0.138× | 0.154× |
| `map` | release | cold | 14.3 | 32.4 | 0.154× | 0.003× | 0.041× | 30.1 | 43.3 | 0.100× | 0.004× | 0.131× |
| `map` | release | edit | 12.4 | 28.0 | 0.133× | 0.078× | 0.034× | 23.7 | 31.8 | 0.079× | 0.163× | 0.102× |
| `lru` | dev | cold | 13.1 | 31.3 | — | 0.002× | 0.036× | 28.0 | 43.3 | — | 0.004× | 0.123× |
| `lru` | dev | edit | 11.0 | 27.8 | — | 0.065× | 0.040× | 21.2 | 31.8 | — | 0.148× | 0.167× |
| `lru` | release | cold | 15.8 | 32.3 | 0.152× | 0.003× | 0.042× | 32.7 | 43.5 | 0.098× | 0.004× | 0.136× |
| `lru` | release | edit | 13.9 | 29.4 | 0.133× | 0.079× | 0.038× | 26.5 | 32.8 | 0.079× | 0.175× | 0.110× |
| `trees` | dev | cold | 10.9 | 30.2 | — | 0.002× | 0.045× | 22.2 | 40.6 | — | 0.003× | 0.166× |
| `trees` | dev | edit | 9.5 | 25.6 | — | 0.058× | 0.043× | 15.6 | 29.3 | — | 0.111× | 0.155× |
| `trees` | release | cold | 11.6 | 29.2 | 0.177× | 0.002× | 0.047× | 22.3 | 40.5 | 0.116× | 0.003× | 0.203× |
| `trees` | release | edit | 9.7 | 25.5 | 0.132× | 0.055× | 0.043× | 16.1 | 29.3 | 0.084× | 0.112× | 0.147× |
| `json` | dev | cold | 14.4 | 30.9 | — | 0.002× | 0.006× | 29.6 | 43.7 | — | 0.003× | 0.010× |
| `json` | dev | edit | 12.4 | 27.7 | — | 0.058× | 0.042× | 22.2 | 32.3 | — | 0.129× | 0.150× |
| `json` | release | cold | 18.0 | 33.6 | — | 0.003× | 0.005× | 37.6 | 44.9 | 0.075× | 0.004× | 0.008× |
| `json` | release | edit | 15.9 | 29.4 | — | 0.072× | 0.023× | 29.8 | 33.4 | 0.060× | 0.158× | 0.043× |
| `sieve` | dev | cold | 11.0 | 28.8 | — | 0.002× | 0.049× | 22.6 | 40.8 | — | 0.003× | 0.153× |
| `sieve` | dev | edit | 8.8 | 24.8 | — | 0.055× | 0.046× | 15.9 | 29.5 | — | 0.112× | 0.154× |
| `sieve` | release | cold | 11.5 | 29.5 | 0.139× | 0.002× | 0.044× | 23.4 | 40.5 | 0.122× | 0.003× | 0.174× |
| `sieve` | release | edit | 9.3 | 25.8 | 0.107× | 0.057× | 0.037× | 16.7 | 29.4 | 0.089× | 0.115× | 0.125× |
| `set` | dev | cold | 11.8 | 29.9 | — | — | — | 25.7 | 42.2 | — | — | — |
| `set` | dev | edit | 10.1 | 26.9 | — | — | — | 19.0 | 30.8 | — | — | — |
| `set` | release | cold | 13.5 | 32.1 | — | — | — | 28.6 | 42.5 | 0.103× | — | — |
| `set` | release | edit | 11.6 | 27.6 | — | — | — | 22.2 | 31.4 | 0.080× | — | — |
| `raytrace` | dev | cold | 13.3 | 32.2 | — | 0.002× | 0.049× | 28.8 | 43.7 | — | 0.004× | 0.156× |
| `raytrace` | dev | edit | 11.2 | 26.5 | — | 0.062× | 0.048× | 21.3 | 32.0 | — | 0.127× | 0.184× |
| `raytrace` | release | cold | 15.5 | 32.6 | 0.142× | 0.003× | 0.053× | 32.4 | 44.0 | — | 0.004× | 0.161× |
| `raytrace` | release | edit | 13.3 | 28.0 | 0.097× | 0.069× | 0.045× | 24.5 | 31.8 | — | 0.128× | 0.122× |
| `nbody` | dev | cold | 11.8 | 30.1 | — | 0.002× | 0.051× | 23.7 | 41.7 | — | 0.003× | 0.172× |
| `nbody` | dev | edit | 8.9 | 24.3 | — | 0.054× | 0.045× | 16.6 | 29.8 | — | 0.113× | 0.159× |
| `nbody` | release | cold | 12.2 | 29.8 | 0.147× | 0.002× | 0.053× | 24.7 | 41.1 | — | 0.003× | 0.188× |
| `nbody` | release | edit | 9.7 | 24.8 | 0.117× | 0.058× | 0.040× | 17.8 | 29.9 | — | 0.118× | 0.135× |
| `spectralnorm` | dev | cold | 10.6 | 29.8 | — | 0.002× | 0.046× | 23.1 | 41.6 | — | 0.003× | 0.166× |
| `spectralnorm` | dev | edit | 8.5 | 24.1 | — | 0.052× | 0.039× | 16.0 | 29.7 | — | 0.111× | 0.158× |
| `spectralnorm` | release | cold | 11.7 | 29.7 | 0.135× | 0.002× | 0.050× | 24.0 | 40.8 | — | 0.003× | 0.205× |
| `spectralnorm` | release | edit | 9.6 | 24.6 | 0.115× | 0.058× | 0.043× | 17.3 | 29.1 | — | 0.117× | 0.148× |
| `mandelbrot` | dev | cold | 11.6 | 29.6 | — | 0.002× | 0.042× | 25.0 | 42.5 | — | 0.003× | 0.149× |
| `mandelbrot` | dev | edit | 9.7 | 25.9 | — | 0.053× | 0.045× | 17.8 | 30.7 | — | 0.116× | 0.165× |
| `mandelbrot` | release | cold | 12.3 | 30.6 | 0.182× | 0.002× | 0.050× | 25.9 | 42.5 | — | 0.003× | 0.178× |
| `mandelbrot` | release | edit | 10.9 | 26.8 | 0.130× | 0.062× | 0.044× | 19.2 | 30.6 | — | 0.121× | 0.134× |
| `lox` | dev | cold | 23.8 | 41.8 | — | 0.004× | 0.036× | 51.2 | 52.9 | — | 0.006× | 0.081× |
| `lox` | dev | edit | 21.4 | 35.8 | — | 0.098× | 0.059× | 42.4 | 40.7 | — | 0.190× | 0.248× |
| `lox` | release | cold | 35.8 | 44.6 | — | 0.006× | 0.033× | 73.9 | 55.1 | 0.055× | 0.009× | 0.060× |
| `lox` | release | edit | 33.7 | 41.8 | — | 0.139× | 0.032× | 65.9 | 44.3 | 0.049× | 0.249× | 0.054× |
| `loc` | dev | cold | 19.4 | 39.3 | — | 0.003× | 0.029× | 42.2 | 49.9 | — | 0.005× | 0.066× |
| `loc` | dev | edit | 17.2 | 34.2 | — | 0.073× | 0.050× | 34.0 | 37.7 | — | 0.163× | 0.209× |
| `loc` | release | cold | 28.5 | 41.1 | — | 0.004× | 0.025× | 59.4 | 52.1 | 0.046× | 0.007× | 0.045× |
| `loc` | release | edit | 26.5 | 37.0 | — | 0.103× | 0.023× | 51.9 | 40.3 | 0.040× | 0.229× | 0.039× |
| `text_walks` | dev | cold | 11.4 | 30.5 | — | — | — | 24.3 | 42.3 | — | — | — |
| `text_walks` | dev | edit | 9.2 | 25.0 | — | — | — | 17.2 | 30.5 | — | — | — |
| `text_walks` | release | cold | 12.3 | 30.4 | — | — | — | 26.2 | 42.4 | 0.053× | — | — |
| `text_walks` | release | edit | 10.3 | 25.8 | — | — | — | 19.1 | 30.2 | 0.039× | — | — |
| `10k` | dev | cold | 50.3 | 67.3 | — | — | — | 114.4 | 78.8 | — | — | — |
| `10k` | dev | edit | 46.5 | 62.8 | — | — | — | 100.9 | 66.6 | — | — | — |
| `10k` | release | cold | 106.2 | 68.1 | — | — | — | 224.0 | 78.0 | — | — | — |
| `10k` | release | edit | 102.8 | 64.0 | — | — | — | 211.4 | 67.5 | — | — | — |
| `30k` | dev | cold | 129.3 | 139.1 | — | — | — | 288.6 | 148.8 | — | — | — |
| `30k` | dev | edit | 122.4 | 135.0 | — | — | — | 266.9 | 136.2 | — | — | — |
| `30k` | release | cold | 294.4 | 140.0 | — | — | — | 610.3 | 148.4 | — | — | — |
| `30k` | release | edit | 286.8 | 136.1 | — | — | — | 592.6 | 136.2 | — | — | — |
| `100k` | dev | cold | 405.8 | 394.8 | — | — | — | 905.8 | 392.8 | — | — | — |
| `100k` | dev | edit | 381.2 | 389.4 | — | — | — | 847.4 | 382.9 | — | — | — |
| `100k` | release | cold | 953.5 | 390.4 | — | — | — | 2,141.2 | 386.3 | — | — | — |
| `100k` | release | edit | 925.6 | 387.3 | — | — | — | 1,940.8 | 373.5 | — | — | — |
| `llm_server` | dev | cold | 76.1 | 83.4 | — | 0.005× | — | 159.2 | 94.6 | — | 0.008× | — |
| `llm_server` | dev | edit | 68.2 | 76.3 | — | 0.139× | — | 144.4 | 78.5 | — | 0.340× | — |
| `llm_server` | release | cold | 143.2 | 97.0 | — | 0.009× | — | 288.0 | 94.6 | 0.026× | 0.014× | — |
| `llm_server` | release | edit | 136.6 | 88.8 | — | 0.273× | — | 272.8 | 88.0 | 0.046× | 0.627× | — |
| `http_tls` | dev | cold | 51.2 | 65.4 | — | — | — | 108.1 | 76.4 | — | — | — |
| `http_tls` | dev | edit | 45.1 | 58.4 | — | — | — | 94.4 | 60.6 | — | — | — |
| `http_tls` | release | cold | 92.7 | 76.0 | — | — | — | 185.7 | 76.7 | — | — | — |
| `http_tls` | release | edit | 86.9 | 70.3 | — | — | — | 172.3 | 69.9 | — | — | — |
