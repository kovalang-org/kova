# linux-arm64: runtime and build smoke test

**Date:** 2026-12-10T02:19:47+08:00 · **Commit:** `f7728ecea937469eeae1ea5f1a80a9f3f788e106` · **Host:** a virtual machine (Lima, Apple Virtualization) on Apple M4 Pro, arm64, 10 CPUs, 27 GiB, Fedora Linux 45 (Cloud Edition) (Linux 7.3.8-300.fc45.aarch64), 4 KiB pages.

Tools: clang version 23.1.6; go version go1.27.4-X:nodwarf5 linux/arm64; rustc 1.100.0; zig 0.17.1.

Load average (1, 5, 15 min): [1.0, 0.79, 0.37] at start, [2.42, 1.34, 0.66] at end. The Mac hosting it: `2:14  up 28 days, 13:59, 3 users, load averages: 1.27 1.67 1.70` at start, `2:23  up 28 days, 14:08, 3 users, load averages: 4.40 2.98 2.32` at end.

A smoke test, not a scoreboard run: median of 3 readings per runtime lane, lanes rotated per round, one cold and one edit reading per build, under whatever else the host was running. CPU is user plus system time and RSS the peak resident set, both from `wait4`. Not measured here: bench mode (CPU isolation, frequency cap, cache and bandwidth partitioning); CPU pinning; perf counters; pinned hash seeds; Kova via C and matched C lanes (x86-64 capture); Lox full inputs and the larger LOC trees (left out of the default x86-64 run too).

Kova is built ReleaseFast from the commit. Hand-written C is the host's clang -O2 with the x86-64 flags less `-march=x86-64`; Go and Rust use their default target (the target's baseline). Ratios are Kova divided by the reference; lower is better.

x86-64 ratios: `bench/results/latest.json.gz` (2026-12-10, `876fc5bb8945`, AMD Ryzen 5 8600G w/ Radeon 760M Graphics, bench mode, 5 rounds) for Kova release, C, Go and Rust; Kova dev runtime from the interleaved baseline pair of the same revision (2026-12-10 02:02 +0800, 5 pairs, bench mode), the new lane's median.

Bar: Kova / reference here ≤ 1.15 × the same ratio on x86-64, per row, tier and reference.

## Runtime CPU

| Tier | Reference | Within the bar | Outside | No verdict |
| --- | --- | --- | --- | --- |
| dev | C | 4 | 5 | 0 |
| dev | Go | 5 | 14 | 3 |
| dev | Rust | 3 | 16 | 3 |
| release | C | 8 | 1 | 0 |
| release | Go | 13 | 9 | 0 |
| release | Rust | 10 | 12 | 0 |

| Row | Tier | Reference | Kova CPU | Reference CPU | Kova / reference | x86-64 | Bar |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `sort-main` | dev | C | 2,565.0 ms | 348.9 ms | 7.352× | 5.212× | outside |
| `sort-main` | dev | Go | 2,565.0 ms | 1,597.9 ms | 1.605× | 1.330× | outside |
| `sort-main` | dev | Rust | 2,565.0 ms | 275.1 ms | 9.325× | 6.240× | outside |
| `sort-main` | release | C | 428.3 ms | 348.9 ms | 1.228× | 1.131× | within |
| `sort-main` | release | Go | 428.3 ms | 1,597.9 ms | 0.268× | 0.289× | within |
| `sort-main` | release | Rust | 428.3 ms | 275.1 ms | 1.557× | 1.354× | outside |
| `map-main` | dev | C | 715.8 ms | 96.1 ms | 7.452× | 3.898× | outside |
| `map-main` | dev | Go | 715.8 ms | 405.7 ms | 1.765× | 2.168× | within |
| `map-main` | dev | Rust | 715.8 ms | 255.3 ms | 2.804× | 2.081× | outside |
| `map-main` | release | C | 133.9 ms | 96.1 ms | 1.394× | 1.152× | outside |
| `map-main` | release | Go | 133.9 ms | 405.7 ms | 0.330× | 0.641× | within |
| `map-main` | release | Rust | 133.9 ms | 255.3 ms | 0.525× | 0.615× | within |
| `lru-main` | dev | C | 1,460.8 ms | 195.6 ms | 7.469× | 4.943× | outside |
| `lru-main` | dev | Go | 1,460.8 ms | 724.0 ms | 2.018× | 1.737× | outside |
| `lru-main` | dev | Rust | 1,460.8 ms | 244.5 ms | 5.975× | 4.390× | outside |
| `lru-main` | release | C | 323.9 ms | 195.6 ms | 1.656× | 1.502× | within |
| `lru-main` | release | Go | 323.9 ms | 724.0 ms | 0.447× | 0.528× | within |
| `lru-main` | release | Rust | 323.9 ms | 244.5 ms | 1.325× | 1.334× | within |
| `trees-main` | dev | C | 1,118.0 ms | 1,100.4 ms | 1.016× | 1.625× | within |
| `trees-main` | dev | Go | 1,118.0 ms | 1,577.1 ms | 0.709× | 0.672× | within |
| `trees-main` | dev | Rust | 1,118.0 ms | 1,171.8 ms | 0.954× | 1.428× | within |
| `trees-main` | release | C | 655.6 ms | 1,100.4 ms | 0.596× | 0.909× | within |
| `trees-main` | release | Go | 655.6 ms | 1,577.1 ms | 0.416× | 0.376× | within |
| `trees-main` | release | Rust | 655.6 ms | 1,171.8 ms | 0.559× | 0.799× | within |
| `json-main` | dev | Go | 810.7 ms | 710.9 ms | 1.140× | — | no x86-64 ratio |
| `json-main` | dev | Rust | 810.7 ms | 232.1 ms | 3.492× | — | no x86-64 ratio |
| `json-main` | release | Go | 238.4 ms | 710.9 ms | 0.335× | 0.255× | outside |
| `json-main` | release | Rust | 238.4 ms | 232.1 ms | 1.027× | 0.401× | outside |
| `sieve-main` | dev | C | 2,457.0 ms | 540.5 ms | 4.546× | 1.768× | outside |
| `sieve-main` | dev | Go | 2,457.0 ms | 3,091.2 ms | 0.795× | 1.542× | within |
| `sieve-main` | dev | Rust | 2,457.0 ms | 493.1 ms | 4.983× | 1.731× | outside |
| `sieve-main` | release | C | 510.4 ms | 540.5 ms | 0.944× | 0.919× | within |
| `sieve-main` | release | Go | 510.4 ms | 3,091.2 ms | 0.165× | 0.801× | within |
| `sieve-main` | release | Rust | 510.4 ms | 493.1 ms | 1.035× | 0.900× | outside |
| `raytrace-main` | dev | C | 3,180.3 ms | 145.6 ms | 21.848× | 19.468× | within |
| `raytrace-main` | dev | Go | 3,180.3 ms | 229.3 ms | 13.869× | 10.259× | outside |
| `raytrace-main` | dev | Rust | 3,180.3 ms | 145.9 ms | 21.803× | 19.782× | within |
| `raytrace-main` | release | C | 151.0 ms | 145.6 ms | 1.037× | 0.985× | within |
| `raytrace-main` | release | Go | 151.0 ms | 229.3 ms | 0.659× | 0.519× | outside |
| `raytrace-main` | release | Rust | 151.0 ms | 145.9 ms | 1.035× | 1.001× | within |
| `nbody-main` | dev | C | 3,722.1 ms | 170.2 ms | 21.863× | 17.426× | outside |
| `nbody-main` | dev | Go | 3,722.1 ms | 170.6 ms | 21.812× | 16.190× | outside |
| `nbody-main` | dev | Rust | 3,722.1 ms | 112.8 ms | 33.000× | 25.737× | outside |
| `nbody-main` | release | C | 180.5 ms | 170.2 ms | 1.061× | 1.129× | within |
| `nbody-main` | release | Go | 180.5 ms | 170.6 ms | 1.058× | 1.049× | within |
| `nbody-main` | release | Rust | 180.5 ms | 112.8 ms | 1.601× | 1.667× | within |
| `spectralnorm-main` | dev | C | 1,042.7 ms | 249.4 ms | 4.180× | 4.547× | within |
| `spectralnorm-main` | dev | Go | 1,042.7 ms | 351.6 ms | 2.966× | 4.258× | within |
| `spectralnorm-main` | dev | Rust | 1,042.7 ms | 253.4 ms | 4.115× | 4.288× | within |
| `spectralnorm-main` | release | C | 270.9 ms | 249.4 ms | 1.086× | 0.995× | within |
| `spectralnorm-main` | release | Go | 270.9 ms | 351.6 ms | 0.771× | 0.932× | within |
| `spectralnorm-main` | release | Rust | 270.9 ms | 253.4 ms | 1.069× | 0.938× | within |
| `mandelbrot-main` | dev | C | 545.6 ms | 284.0 ms | 1.921× | 1.753× | within |
| `mandelbrot-main` | dev | Go | 545.6 ms | 372.5 ms | 1.465× | 1.595× | within |
| `mandelbrot-main` | dev | Rust | 545.6 ms | 281.0 ms | 1.941× | 1.612× | outside |
| `mandelbrot-main` | release | C | 290.3 ms | 284.0 ms | 1.022× | 1.033× | within |
| `mandelbrot-main` | release | Go | 290.3 ms | 372.5 ms | 0.779× | 0.940× | within |
| `mandelbrot-main` | release | Rust | 290.3 ms | 281.0 ms | 1.033× | 0.950× | within |
| `lox/binary_trees/smoke` | dev | Go | 34.5 ms | 7.1 ms | 4.881× | 3.149× | outside |
| `lox/binary_trees/smoke` | dev | Rust | 34.5 ms | 6.9 ms | 4.993× | 3.274× | outside |
| `lox/binary_trees/smoke` | release | Go | 5.4 ms | 7.1 ms | 0.764× | 0.688× | within |
| `lox/binary_trees/smoke` | release | Rust | 5.4 ms | 6.9 ms | 0.781× | 0.715× | within |
| `lox/equality/smoke` | dev | Go | 34.6 ms | 5.7 ms | 6.087× | 3.873× | outside |
| `lox/equality/smoke` | dev | Rust | 34.6 ms | 6.8 ms | 5.093× | 3.431× | outside |
| `lox/equality/smoke` | release | Go | 6.8 ms | 5.7 ms | 1.200× | 0.982× | outside |
| `lox/equality/smoke` | release | Rust | 6.8 ms | 6.8 ms | 1.004× | 0.870× | outside |
| `lox/fib/smoke` | dev | Go | 40.0 ms | 8.9 ms | 4.514× | 3.301× | outside |
| `lox/fib/smoke` | dev | Rust | 40.0 ms | 7.3 ms | 5.458× | 3.741× | outside |
| `lox/fib/smoke` | release | Go | 6.5 ms | 8.9 ms | 0.735× | 0.630× | outside |
| `lox/fib/smoke` | release | Rust | 6.5 ms | 7.3 ms | 0.889× | 0.714× | outside |
| `lox/instantiation/smoke` | dev | Go | 69.1 ms | 10.7 ms | 6.466× | 3.763× | outside |
| `lox/instantiation/smoke` | dev | Rust | 69.1 ms | 7.3 ms | 9.500× | 5.371× | outside |
| `lox/instantiation/smoke` | release | Go | 7.3 ms | 10.7 ms | 0.682× | 0.544× | outside |
| `lox/instantiation/smoke` | release | Rust | 7.3 ms | 7.3 ms | 1.002× | 0.777× | outside |
| `lox/invocation/smoke` | dev | Go | 59.4 ms | 12.2 ms | 4.858× | 3.512× | outside |
| `lox/invocation/smoke` | dev | Rust | 59.4 ms | 7.4 ms | 8.003× | 4.832× | outside |
| `lox/invocation/smoke` | release | Go | 7.8 ms | 12.2 ms | 0.637× | 0.569× | within |
| `lox/invocation/smoke` | release | Rust | 7.8 ms | 7.4 ms | 1.049× | 0.783× | outside |
| `lox/method_call/smoke` | dev | Go | 104.1 ms | 14.6 ms | 7.117× | 4.594× | outside |
| `lox/method_call/smoke` | dev | Rust | 104.1 ms | 17.6 ms | 5.926× | 4.050× | outside |
| `lox/method_call/smoke` | release | Go | 14.5 ms | 14.6 ms | 0.989× | 0.749× | outside |
| `lox/method_call/smoke` | release | Rust | 14.5 ms | 17.6 ms | 0.824× | 0.660× | outside |
| `lox/properties/smoke` | dev | Go | 71.5 ms | 11.0 ms | 6.498× | 3.578× | outside |
| `lox/properties/smoke` | dev | Rust | 71.5 ms | 11.4 ms | 6.262× | 3.827× | outside |
| `lox/properties/smoke` | release | Go | 9.3 ms | 11.0 ms | 0.846× | 0.603× | outside |
| `lox/properties/smoke` | release | Rust | 9.3 ms | 11.4 ms | 0.815× | 0.645× | outside |
| `lox/string_equality/smoke` | dev | Go | 698.0 ms | 70.9 ms | 9.846× | 7.427× | outside |
| `lox/string_equality/smoke` | dev | Rust | 698.0 ms | 127.8 ms | 5.463× | 4.265× | outside |
| `lox/string_equality/smoke` | release | Go | 111.8 ms | 70.9 ms | 1.577× | 1.320× | outside |
| `lox/string_equality/smoke` | release | Rust | 111.8 ms | 127.8 ms | 0.875× | 0.758× | outside |
| `lox/trees/smoke` | dev | Go | 57.7 ms | 13.0 ms | 4.441× | 3.716× | outside |
| `lox/trees/smoke` | dev | Rust | 57.7 ms | 11.4 ms | 5.064× | 3.963× | outside |
| `lox/trees/smoke` | release | Go | 10.1 ms | 13.0 ms | 0.780× | 0.757× | within |
| `lox/trees/smoke` | release | Rust | 10.1 ms | 11.4 ms | 0.890× | 0.807× | within |
| `lox/zoo/smoke` | dev | Go | 30.9 ms | 6.0 ms | 5.115× | 3.335× | outside |
| `lox/zoo/smoke` | dev | Rust | 30.9 ms | 5.1 ms | 6.111× | 3.904× | outside |
| `lox/zoo/smoke` | release | Go | 4.5 ms | 6.0 ms | 0.744× | 0.576× | outside |
| `lox/zoo/smoke` | release | Rust | 4.5 ms | 5.1 ms | 0.888× | 0.674× | outside |
| `lox/zoo_batch/smoke` | dev | Go | 1.0727 µs/op | 0.1980 µs/op | 5.417× | — | no x86-64 ratio |
| `lox/zoo_batch/smoke` | dev | Rust | 1.0727 µs/op | 0.1641 µs/op | 6.536× | — | no x86-64 ratio |
| `lox/zoo_batch/smoke` | release | Go | 0.1451 µs/op | 0.1980 µs/op | 0.733× | 0.763× | within |
| `lox/zoo_batch/smoke` | release | Rust | 0.1451 µs/op | 0.1641 µs/op | 0.884× | 0.675× | outside |
| `loc/5000` | dev | Go | 901.9 ms | 276.4 ms | 3.263× | — | no x86-64 ratio |
| `loc/5000` | dev | Rust | 901.9 ms | 220.4 ms | 4.092× | — | no x86-64 ratio |
| `loc/5000` | release | Go | 245.9 ms | 276.4 ms | 0.889× | 0.954× | within |
| `loc/5000` | release | Rust | 245.9 ms | 220.4 ms | 1.116× | 1.292× | within |

CPU is per run, except Lox zoo batch: per operation, as its work varies with speed.

## Runtime peak RSS

| Row | Tier | Kova MiB | RSS / C | x86-64 | RSS / Go | x86-64 | RSS / Rust | x86-64 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `sort-main` | dev | 126.1 | 1.076× | 1.088× | 0.422× | 0.544× | 1.063× | 1.082× |
| `sort-main` | release | 126.1 | 1.076× | 1.088× | 0.422× | 0.544× | 1.063× | 1.082× |
| `map-main` | dev | 74.1 | 1.081× | 1.099× | 0.664× | 0.674× | 0.626× | 0.626× |
| `map-main` | release | 74.1 | 1.081× | 1.276× | 0.664× | 0.783× | 0.626× | 0.727× |
| `lru-main` | dev | 11.5 | 1.482× | 1.394× | 0.408× | 0.441× | 0.917× | 0.886× |
| `lru-main` | release | 11.5 | 1.481× | 1.393× | 0.408× | 0.441× | 0.917× | 0.885× |
| `trees-main` | dev | 34.2 | 1.007× | 1.017× | 0.782× | 0.738× | 0.998× | 1.005× |
| `trees-main` | release | 34.2 | 1.008× | 1.017× | 0.782× | 0.737× | 0.999× | 1.004× |
| `json-main` | dev | 174.2 | — | — | 0.571× | — | 0.335× | — |
| `json-main` | release | 176.2 | — | — | 0.578× | 0.537× | 0.339× | 0.340× |
| `sieve-main` | dev | 48.2 | 0.995× | 0.981× | 0.493× | 0.492× | 0.979× | 0.970× |
| `sieve-main` | release | 48.2 | 0.995× | 0.981× | 0.493× | 0.491× | 0.979× | 0.970× |
| `raytrace-main` | dev | 2.2 | 1.528× | 1.050× | 1.173× | 1.090× | 1.256× | 1.011× |
| `raytrace-main` | release | 2.2 | 1.520× | 1.037× | 1.166× | 1.077× | 1.249× | 0.998× |
| `nbody-main` | dev | 2.2 | 1.656× | 1.070× | 1.254× | 1.089× | 1.348× | 1.052× |
| `nbody-main` | release | 2.2 | 1.662× | 1.069× | 1.258× | 1.087× | 1.353× | 1.051× |
| `spectralnorm-main` | dev | 2.3 | 1.564× | 1.047× | 1.210× | 1.122× | 1.294× | 1.038× |
| `spectralnorm-main` | release | 2.3 | 1.564× | 1.043× | 1.210× | 1.118× | 1.294× | 1.034× |
| `mandelbrot-main` | dev | 2.2 | 1.656× | 1.103× | 0.763× | 0.701× | 1.338× | 1.020× |
| `mandelbrot-main` | release | 2.2 | 1.659× | 1.103× | 0.765× | 0.701× | 1.341× | 1.020× |
| `lox/binary_trees/smoke` | dev | 6.5 | — | — | 0.944× | 0.942× | 2.807× | 2.415× |
| `lox/binary_trees/smoke` | release | 6.4 | — | — | 0.924× | 0.908× | 2.748× | 2.327× |
| `lox/equality/smoke` | dev | 4.4 | — | — | 1.161× | 1.663× | 2.119× | 2.575× |
| `lox/equality/smoke` | release | 4.3 | — | — | 1.148× | 1.625× | 2.094× | 2.516× |
| `lox/fib/smoke` | dev | 4.5 | — | — | 0.668× | 0.658× | 2.060× | 1.813× |
| `lox/fib/smoke` | release | 4.4 | — | — | 0.647× | 0.624× | 1.996× | 1.719× |
| `lox/instantiation/smoke` | dev | 4.4 | — | — | 0.660× | 0.923× | 2.127× | 2.603× |
| `lox/instantiation/smoke` | release | 4.3 | — | — | 0.652× | 0.902× | 2.102× | 2.543× |
| `lox/invocation/smoke` | dev | 6.4 | — | — | 0.942× | 0.923× | 2.908× | 2.464× |
| `lox/invocation/smoke` | release | 6.3 | — | — | 0.935× | 0.902× | 2.885× | 2.407× |
| `lox/method_call/smoke` | dev | 6.4 | — | — | 0.964× | 0.910× | 2.918× | 2.467× |
| `lox/method_call/smoke` | release | 6.3 | — | — | 0.953× | 0.886× | 2.886× | 2.401× |
| `lox/properties/smoke` | dev | 6.4 | — | — | 0.943× | 0.923× | 2.909× | 2.495× |
| `lox/properties/smoke` | release | 6.3 | — | — | 0.935× | 0.902× | 2.885× | 2.436× |
| `lox/string_equality/smoke` | dev | 6.4 | — | — | 1.537× | 1.517× | 2.168× | 1.869× |
| `lox/string_equality/smoke` | release | 6.3 | — | — | 1.525× | 1.481× | 2.151× | 1.825× |
| `lox/trees/smoke` | dev | 8.5 | — | — | 1.130× | 1.073× | 2.169× | 2.262× |
| `lox/trees/smoke` | release | 8.4 | — | — | 1.112× | 1.044× | 2.135× | 2.200× |
| `lox/zoo/smoke` | dev | 6.4 | — | — | 0.964× | 0.943× | 3.094× | 2.498× |
| `lox/zoo/smoke` | release | 6.3 | — | — | 0.952× | 0.918× | 3.058× | 2.432× |
| `lox/zoo_batch/smoke` | dev | 6.4 | — | — | 0.965× | — | 3.098× | — |
| `lox/zoo_batch/smoke` | release | 6.4 | — | — | 0.954× | 0.902× | 3.062× | 2.430× |
| `loc/5000` | dev | 4.4 | — | — | 0.572× | — | 0.219× | — |
| `loc/5000` | release | 4.3 | — | — | 0.565× | 0.578× | 0.216× | 1.702× |

## Build cost

One cold build (empty caches: Go builds its standard library) and one edit build (a one-line change) per tier and lane. Kova dev compares with `go build -gcflags=-N -l` and a Cargo debug build, release with `go build` and `cargo build --release`. Here, C is the hand-written C port's Clang `-O2` compile and link; on x86-64 the reference is Kova via C, a replay of the captured Clang build of the C that Kova's earlier back end emitted: a different program. RSS is the largest process's peak.

| Workload | Tier | Cache | Kova CPU ms | Kova RSS MiB | CPU / C | CPU / Go | CPU / Rust | x86-64 Kova CPU ms | x86-64 Kova RSS MiB | x86-64 / Kova via C | x86-64 / Go | x86-64 / Rust |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `sort` | dev | cold | 12.5 | 47.1 | — | 0.003× | 0.064× | 25.4 | 41.8 | — | 0.003× | 0.132× |
| `sort` | dev | edit | 8.9 | 30.5 | — | 0.076× | 0.068× | 18.9 | 30.6 | — | 0.124× | 0.156× |
| `sort` | release | cold | 15.3 | 44.2 | 0.250× | 0.003× | 0.090× | 31.2 | 42.7 | 0.116× | 0.004× | 0.140× |
| `sort` | release | edit | 11.9 | 30.8 | 0.205× | 0.094× | 0.068× | 24.1 | 31.2 | 0.090× | 0.149× | 0.108× |
| `map` | dev | cold | 12.7 | 48.0 | — | 0.003× | 0.058× | 26.3 | 42.5 | — | 0.003× | 0.115× |
| `map` | dev | edit | 9.6 | 30.7 | — | 0.093× | 0.072× | 19.6 | 31.0 | — | 0.138× | 0.154× |
| `map` | release | cold | 14.9 | 46.0 | 0.337× | 0.003× | 0.085× | 30.1 | 43.3 | 0.100× | 0.004× | 0.131× |
| `map` | release | edit | 10.8 | 31.3 | 0.251× | 0.100× | 0.063× | 23.7 | 31.8 | 0.079× | 0.163× | 0.102× |
| `lru` | dev | cold | 14.5 | 49.7 | — | 0.003× | 0.066× | 28.0 | 43.3 | — | 0.004× | 0.123× |
| `lru` | dev | edit | 9.7 | 33.1 | — | 0.087× | 0.072× | 21.2 | 31.8 | — | 0.148× | 0.167× |
| `lru` | release | cold | 16.6 | 48.0 | 0.324× | 0.003× | 0.091× | 32.7 | 43.5 | 0.098× | 0.004× | 0.136× |
| `lru` | release | edit | 12.9 | 31.4 | 0.254× | 0.114× | 0.071× | 26.5 | 32.8 | 0.079× | 0.175× | 0.110× |
| `trees` | dev | cold | 11.2 | 45.7 | — | 0.002× | 0.081× | 22.2 | 40.6 | — | 0.003× | 0.166× |
| `trees` | dev | edit | 6.8 | 28.6 | — | 0.065× | 0.060× | 15.6 | 29.3 | — | 0.111× | 0.155× |
| `trees` | release | cold | 11.6 | 45.2 | 0.396× | 0.002× | 0.127× | 22.3 | 40.5 | 0.116× | 0.003× | 0.203× |
| `trees` | release | edit | 7.8 | 29.5 | 0.271× | 0.072× | 0.087× | 16.1 | 29.3 | 0.084× | 0.112× | 0.147× |
| `json` | dev | cold | 14.2 | 48.0 | — | 0.002× | 0.008× | 29.6 | 43.7 | — | 0.003× | 0.010× |
| `json` | dev | edit | 11.2 | 32.3 | — | 0.075× | 0.072× | 22.2 | 32.3 | — | 0.129× | 0.150× |
| `json` | release | cold | 18.9 | 48.8 | — | 0.003× | 0.007× | 37.6 | 44.9 | 0.075× | 0.004× | 0.008× |
| `json` | release | edit | 15.0 | 33.4 | — | 0.099× | 0.033× | 29.8 | 33.4 | 0.060× | 0.158× | 0.043× |
| `sieve` | dev | cold | 11.9 | 46.2 | — | 0.002× | 0.081× | 22.6 | 40.8 | — | 0.003× | 0.153× |
| `sieve` | dev | edit | 7.3 | 29.7 | — | 0.068× | 0.064× | 15.9 | 29.5 | — | 0.112× | 0.154× |
| `sieve` | release | cold | 11.7 | 46.0 | 0.285× | 0.002× | 0.104× | 23.4 | 40.5 | 0.122× | 0.003× | 0.174× |
| `sieve` | release | edit | 8.2 | 29.5 | 0.204× | 0.076× | 0.074× | 16.7 | 29.4 | 0.089× | 0.115× | 0.125× |
| `set` | dev | cold | 13.1 | 48.3 | — | — | — | 25.7 | 42.2 | — | — | — |
| `set` | dev | edit | 8.9 | 31.2 | — | — | — | 19.0 | 30.8 | — | — | — |
| `set` | release | cold | 13.5 | 47.0 | — | — | — | 28.6 | 42.5 | 0.103× | — | — |
| `set` | release | edit | 10.6 | 32.8 | — | — | — | 22.2 | 31.4 | 0.080× | — | — |
| `raytrace` | dev | cold | 13.0 | 50.6 | — | 0.003× | 0.079× | 28.8 | 43.7 | — | 0.004× | 0.156× |
| `raytrace` | dev | edit | 9.2 | 31.2 | — | 0.073× | 0.079× | 21.3 | 32.0 | — | 0.127× | 0.184× |
| `raytrace` | release | cold | 16.4 | 48.5 | 0.264× | 0.003× | 0.108× | 32.4 | 44.0 | — | 0.004× | 0.161× |
| `raytrace` | release | edit | 11.9 | 30.9 | 0.191× | 0.085× | 0.080× | 24.5 | 31.8 | — | 0.128× | 0.122× |
| `nbody` | dev | cold | 11.9 | 48.4 | — | 0.002× | 0.088× | 23.7 | 41.7 | — | 0.003× | 0.172× |
| `nbody` | dev | edit | 7.5 | 29.0 | — | 0.064× | 0.067× | 16.6 | 29.8 | — | 0.113× | 0.159× |
| `nbody` | release | cold | 12.4 | 45.5 | 0.333× | 0.003× | 0.112× | 24.7 | 41.1 | — | 0.003× | 0.188× |
| `nbody` | release | edit | 8.6 | 30.4 | 0.221× | 0.076× | 0.079× | 17.8 | 29.9 | — | 0.118× | 0.135× |
| `spectralnorm` | dev | cold | 11.0 | 46.4 | — | 0.002× | 0.079× | 23.1 | 41.6 | — | 0.003× | 0.166× |
| `spectralnorm` | dev | edit | 7.4 | 29.2 | — | 0.071× | 0.067× | 16.0 | 29.7 | — | 0.111× | 0.158× |
| `spectralnorm` | release | cold | 11.4 | 46.4 | 0.322× | 0.002× | 0.117× | 24.0 | 40.8 | — | 0.003× | 0.205× |
| `spectralnorm` | release | edit | 7.7 | 29.8 | 0.217× | 0.069× | 0.080× | 17.3 | 29.1 | — | 0.117× | 0.148× |
| `mandelbrot` | dev | cold | 12.9 | 45.6 | — | 0.003× | 0.082× | 25.0 | 42.5 | — | 0.003× | 0.149× |
| `mandelbrot` | dev | edit | 8.8 | 32.4 | — | 0.073× | 0.076× | 17.8 | 30.7 | — | 0.116× | 0.165× |
| `mandelbrot` | release | cold | 13.2 | 46.8 | 0.450× | 0.003× | 0.118× | 25.9 | 42.5 | — | 0.003× | 0.178× |
| `mandelbrot` | release | edit | 9.5 | 30.1 | 0.329× | 0.078× | 0.086× | 19.2 | 30.6 | — | 0.121× | 0.134× |
| `lox` | dev | cold | 25.0 | 58.1 | — | 0.005× | 0.048× | 51.2 | 52.9 | — | 0.006× | 0.081× |
| `lox` | dev | edit | 21.0 | 44.1 | — | 0.128× | 0.127× | 42.4 | 40.7 | — | 0.190× | 0.248× |
| `lox` | release | cold | 38.1 | 58.6 | — | 0.007× | 0.047× | 73.9 | 55.1 | 0.055× | 0.009× | 0.060× |
| `lox` | release | edit | 33.3 | 43.8 | — | 0.179× | 0.042× | 65.9 | 44.3 | 0.049× | 0.249× | 0.054× |
| `loc` | dev | cold | 20.5 | 56.6 | — | 0.003× | 0.039× | 42.2 | 49.9 | — | 0.005× | 0.066× |
| `loc` | dev | edit | 16.0 | 38.3 | — | 0.095× | 0.098× | 34.0 | 37.7 | — | 0.163× | 0.209× |
| `loc` | release | cold | 30.1 | 57.8 | — | 0.005× | 0.036× | 59.4 | 52.1 | 0.046× | 0.007× | 0.045× |
| `loc` | release | edit | 25.7 | 41.4 | — | 0.140× | 0.030× | 51.9 | 40.3 | 0.040× | 0.229× | 0.039× |
| `text_walks` | dev | cold | 12.6 | 48.6 | — | — | — | 24.3 | 42.3 | — | — | — |
| `text_walks` | dev | edit | 8.2 | 29.5 | — | — | — | 17.2 | 30.5 | — | — | — |
| `text_walks` | release | cold | 12.3 | 46.3 | — | — | — | 26.2 | 42.4 | 0.053× | — | — |
| `text_walks` | release | edit | 9.2 | 30.5 | — | — | — | 19.1 | 30.2 | 0.039× | — | — |
| `10k` | dev | cold | 53.0 | 84.3 | — | — | — | 114.4 | 78.8 | — | — | — |
| `10k` | dev | edit | 48.2 | 66.3 | — | — | — | 100.9 | 66.6 | — | — | — |
| `10k` | release | cold | 115.1 | 84.3 | — | — | — | 224.0 | 78.0 | — | — | — |
| `10k` | release | edit | 108.4 | 65.9 | — | — | — | 211.4 | 67.5 | — | — | — |
| `30k` | dev | cold | 130.8 | 156.9 | — | — | — | 288.6 | 148.8 | — | — | — |
| `30k` | dev | edit | 118.7 | 137.3 | — | — | — | 266.9 | 136.2 | — | — | — |
| `30k` | release | cold | 317.0 | 152.8 | — | — | — | 610.3 | 148.4 | — | — | — |
| `30k` | release | edit | 304.4 | 136.7 | — | — | — | 592.6 | 136.2 | — | — | — |
| `100k` | dev | cold | 421.4 | 406.0 | — | — | — | 905.8 | 392.8 | — | — | — |
| `100k` | dev | edit | 359.7 | 386.4 | — | — | — | 847.4 | 382.9 | — | — | — |
| `100k` | release | cold | 1,180.5 | 392.3 | — | — | — | 2,141.2 | 386.3 | — | — | — |
| `100k` | release | edit | 1,121.9 | 375.3 | — | — | — | 1,940.8 | 373.5 | — | — | — |
| `llm_server` | dev | cold | 74.9 | 99.7 | — | 0.005× | — | 159.2 | 94.6 | — | 0.008× | — |
| `llm_server` | dev | edit | 68.5 | 80.6 | — | 0.210× | — | 144.4 | 78.5 | — | 0.340× | — |
| `llm_server` | release | cold | 149.5 | 102.9 | — | 0.010× | — | 288.0 | 94.6 | 0.026× | 0.014× | — |
| `llm_server` | release | edit | 142.2 | 90.1 | — | 0.425× | — | 272.8 | 88.0 | 0.046× | 0.627× | — |
| `http_tls` | dev | cold | 51.4 | 81.6 | — | — | — | 108.1 | 76.4 | — | — | — |
| `http_tls` | dev | edit | 45.3 | 63.8 | — | — | — | 94.4 | 60.6 | — | — | — |
| `http_tls` | release | cold | 95.5 | 82.7 | — | — | — | 185.7 | 76.7 | — | — | — |
| `http_tls` | release | edit | 89.1 | 71.0 | — | — | — | 172.3 | 69.9 | — | — | — |
