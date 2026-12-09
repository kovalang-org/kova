# macos-arm64: runtime and build smoke test

**Date:** 2026-12-08T18:20:53+08:00 · **Commit:** `fdb5336b57d4ae2a42f28b3de1418be4c024c4e3` · **Host:** Apple M4 Pro, 14 CPUs, 48 GiB, macOS 27.2 (Darwin 27.2.0), 16 KiB pages.

Tools: Apple clang version 21.0.0; go version go1.27.3 darwin/arm64; rustc 1.99.1; zig 0.17.1.

Load average (1, 5, 15 min): [16.82, 14.48, 13.43] at start, [7.48, 13.32, 13.67] at end.

A smoke test, not a scoreboard run: median of 3 readings per runtime lane, lanes rotated per round, one cold and one edit reading per build, under whatever else the host was running. CPU is user plus system time and RSS the peak resident set, both from `wait4`. Not measured here: bench mode (CPU isolation, frequency cap, cache and bandwidth partitioning); CPU pinning; perf counters; pinned hash seeds; frozen Clang -O2 and matched C lanes (x86-64 capture); Lox full inputs and the larger LOC trees (left out of the default x86-64 run too).

Kova is built ReleaseFast from the commit. Hand-written C is the host's clang -O2 with the x86-64 flags less `-march=x86-64`; Go and Rust use their default target (the target's baseline). Ratios are Kova divided by the reference; lower is better.

x86-64 ratios: `bench/results/latest.json.gz` (2026-12-08, `bb3ab088745d`, AMD Ryzen 5 8600G w/ Radeon 760M Graphics, bench mode, 5 rounds) for Kova release, C, Go and Rust; Kova dev runtime from the interleaved baseline pair of the same revision (2026-12-08 12:34 +0800, 5 pairs, bench mode), the new lane's median.

Bar: Kova / reference here ≤ 1.15 × the same ratio on x86-64, per row, tier and reference.

## Runtime CPU

| Tier | Reference | Within the bar | Outside | No verdict |
| --- | --- | --- | --- | --- |
| dev | C | 4 | 5 | 0 |
| dev | Go | 5 | 16 | 1 |
| dev | Rust | 6 | 15 | 1 |
| release | C | 3 | 6 | 0 |
| release | Go | 8 | 14 | 0 |
| release | Rust | 4 | 18 | 0 |

| Row | Tier | Reference | Kova CPU | Reference CPU | Kova / reference | x86-64 | Bar |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `sort-main` | dev | C | 2,894.2 ms | 402.7 ms | 7.187× | 5.314× | outside |
| `sort-main` | dev | Go | 2,894.2 ms | 1,858.4 ms | 1.557× | 1.370× | within |
| `sort-main` | dev | Rust | 2,894.2 ms | 323.2 ms | 8.953× | 6.415× | outside |
| `sort-main` | release | C | 551.4 ms | 402.7 ms | 1.369× | 1.362× | within |
| `sort-main` | release | Go | 551.4 ms | 1,858.4 ms | 0.297× | 0.351× | within |
| `sort-main` | release | Rust | 551.4 ms | 323.2 ms | 1.706× | 1.644× | within |
| `map-main` | dev | C | 1,262.8 ms | 145.7 ms | 8.667× | 3.978× | outside |
| `map-main` | dev | Go | 1,262.8 ms | 481.8 ms | 2.621× | 2.195× | outside |
| `map-main` | dev | Rust | 1,262.8 ms | 324.7 ms | 3.889× | 2.087× | outside |
| `map-main` | release | C | 299.0 ms | 145.7 ms | 2.052× | 1.499× | outside |
| `map-main` | release | Go | 299.0 ms | 481.8 ms | 0.621× | 0.827× | within |
| `map-main` | release | Rust | 299.0 ms | 324.7 ms | 0.921× | 0.787× | outside |
| `lru-main` | dev | C | 2,894.1 ms | 267.9 ms | 10.805× | 4.995× | outside |
| `lru-main` | dev | Go | 2,894.1 ms | 1,008.7 ms | 2.869× | 1.778× | outside |
| `lru-main` | dev | Rust | 2,894.1 ms | 352.5 ms | 8.211× | 4.431× | outside |
| `lru-main` | release | C | 608.6 ms | 267.9 ms | 2.272× | 1.573× | outside |
| `lru-main` | release | Go | 608.6 ms | 1,008.7 ms | 0.603× | 0.560× | within |
| `lru-main` | release | Rust | 608.6 ms | 352.5 ms | 1.727× | 1.395× | outside |
| `trees-main` | dev | C | 1,738.8 ms | 877.7 ms | 1.981× | 1.930× | within |
| `trees-main` | dev | Go | 1,738.8 ms | 1,706.9 ms | 1.019× | 0.803× | outside |
| `trees-main` | dev | Rust | 1,738.8 ms | 1,002.5 ms | 1.734× | 1.710× | within |
| `trees-main` | release | C | 1,247.6 ms | 877.7 ms | 1.421× | 1.040× | outside |
| `trees-main` | release | Go | 1,247.6 ms | 1,706.9 ms | 0.731× | 0.433× | outside |
| `trees-main` | release | Rust | 1,247.6 ms | 1,002.5 ms | 1.245× | 0.922× | outside |
| `json-main` | dev | Go | 1,012.6 ms | 702.0 ms | 1.442× | 0.955× | outside |
| `json-main` | dev | Rust | 1,012.6 ms | 345.0 ms | 2.935× | 1.456× | outside |
| `json-main` | release | Go | 360.2 ms | 702.0 ms | 0.513× | 0.315× | outside |
| `json-main` | release | Rust | 360.2 ms | 345.0 ms | 1.044× | 0.480× | outside |
| `sieve-main` | dev | C | 1,275.5 ms | 605.6 ms | 2.106× | 1.750× | outside |
| `sieve-main` | dev | Go | 1,275.5 ms | 789.7 ms | 1.615× | 1.527× | within |
| `sieve-main` | dev | Rust | 1,275.5 ms | 603.4 ms | 2.114× | 1.727× | outside |
| `sieve-main` | release | C | 807.4 ms | 605.6 ms | 1.333× | 1.016× | outside |
| `sieve-main` | release | Go | 807.4 ms | 789.7 ms | 1.022× | 0.886× | outside |
| `sieve-main` | release | Rust | 807.4 ms | 603.4 ms | 1.338× | 1.003× | outside |
| `raytrace-main` | dev | C | 4,274.5 ms | 188.8 ms | 22.638× | 20.152× | within |
| `raytrace-main` | dev | Go | 4,274.5 ms | 318.6 ms | 13.417× | 10.543× | outside |
| `raytrace-main` | dev | Rust | 4,274.5 ms | 184.7 ms | 23.142× | 20.209× | within |
| `raytrace-main` | release | C | 245.7 ms | 188.8 ms | 1.301× | 1.036× | outside |
| `raytrace-main` | release | Go | 245.7 ms | 318.6 ms | 0.771× | 0.542× | outside |
| `raytrace-main` | release | Rust | 245.7 ms | 184.7 ms | 1.330× | 1.039× | outside |
| `nbody-main` | dev | C | 4,869.0 ms | 219.1 ms | 22.218× | 17.428× | outside |
| `nbody-main` | dev | Go | 4,869.0 ms | 219.6 ms | 22.168× | 16.043× | outside |
| `nbody-main` | dev | Rust | 4,869.0 ms | 143.7 ms | 33.881× | 25.706× | outside |
| `nbody-main` | release | C | 228.3 ms | 219.1 ms | 1.042× | 1.127× | within |
| `nbody-main` | release | Go | 228.3 ms | 219.6 ms | 1.040× | 1.037× | within |
| `nbody-main` | release | Rust | 228.3 ms | 143.7 ms | 1.589× | 1.662× | within |
| `spectralnorm-main` | dev | C | 1,407.4 ms | 323.8 ms | 4.346× | 4.582× | within |
| `spectralnorm-main` | dev | Go | 1,407.4 ms | 454.3 ms | 3.098× | 4.283× | within |
| `spectralnorm-main` | dev | Rust | 1,407.4 ms | 317.8 ms | 4.428× | 4.319× | within |
| `spectralnorm-main` | release | C | 388.7 ms | 323.8 ms | 1.200× | 1.022× | outside |
| `spectralnorm-main` | release | Go | 388.7 ms | 454.3 ms | 0.855× | 0.956× | within |
| `spectralnorm-main` | release | Rust | 388.7 ms | 317.8 ms | 1.223× | 0.964× | outside |
| `mandelbrot-main` | dev | C | 712.8 ms | 388.9 ms | 1.833× | 2.026× | within |
| `mandelbrot-main` | dev | Go | 712.8 ms | 488.9 ms | 1.458× | 1.843× | within |
| `mandelbrot-main` | dev | Rust | 712.8 ms | 368.1 ms | 1.936× | 1.862× | within |
| `mandelbrot-main` | release | C | 410.2 ms | 388.9 ms | 1.055× | 1.043× | within |
| `mandelbrot-main` | release | Go | 410.2 ms | 488.9 ms | 0.839× | 0.949× | within |
| `mandelbrot-main` | release | Rust | 410.2 ms | 368.1 ms | 1.114× | 0.958× | outside |
| `lox/binary_trees/smoke` | dev | Go | 53.9 ms | 8.1 ms | 6.628× | 4.260× | outside |
| `lox/binary_trees/smoke` | dev | Rust | 53.9 ms | 10.5 ms | 5.152× | 4.687× | within |
| `lox/binary_trees/smoke` | release | Go | 12.9 ms | 8.1 ms | 1.584× | 0.857× | outside |
| `lox/binary_trees/smoke` | release | Rust | 12.9 ms | 10.5 ms | 1.232× | 0.943× | outside |
| `lox/equality/smoke` | dev | Go | 41.9 ms | 7.2 ms | 5.812× | 4.028× | outside |
| `lox/equality/smoke` | dev | Rust | 41.9 ms | 9.4 ms | 4.448× | 3.457× | outside |
| `lox/equality/smoke` | release | Go | 10.5 ms | 7.2 ms | 1.456× | 1.081× | outside |
| `lox/equality/smoke` | release | Rust | 10.5 ms | 9.4 ms | 1.115× | 0.928× | outside |
| `lox/fib/smoke` | dev | Go | 51.3 ms | 8.5 ms | 6.070× | 4.180× | outside |
| `lox/fib/smoke` | dev | Rust | 51.3 ms | 8.7 ms | 5.873× | 4.768× | outside |
| `lox/fib/smoke` | release | Go | 12.8 ms | 8.5 ms | 1.514× | 0.818× | outside |
| `lox/fib/smoke` | release | Rust | 12.8 ms | 8.7 ms | 1.465× | 0.933× | outside |
| `lox/instantiation/smoke` | dev | Go | 93.3 ms | 10.5 ms | 8.874× | 4.811× | outside |
| `lox/instantiation/smoke` | dev | Rust | 93.3 ms | 8.4 ms | 11.091× | 7.135× | outside |
| `lox/instantiation/smoke` | release | Go | 16.2 ms | 10.5 ms | 1.540× | 0.817× | outside |
| `lox/instantiation/smoke` | release | Rust | 16.2 ms | 8.4 ms | 1.925× | 1.212× | outside |
| `lox/invocation/smoke` | dev | Go | 82.4 ms | 10.7 ms | 7.688× | 4.572× | outside |
| `lox/invocation/smoke` | dev | Rust | 82.4 ms | 8.4 ms | 9.869× | 6.349× | outside |
| `lox/invocation/smoke` | release | Go | 16.3 ms | 10.7 ms | 1.524× | 0.816× | outside |
| `lox/invocation/smoke` | release | Rust | 16.3 ms | 8.4 ms | 1.956× | 1.133× | outside |
| `lox/method_call/smoke` | dev | Go | 132.4 ms | 16.4 ms | 8.072× | 5.301× | outside |
| `lox/method_call/smoke` | dev | Rust | 132.4 ms | 19.7 ms | 6.718× | 4.758× | outside |
| `lox/method_call/smoke` | release | Go | 25.7 ms | 16.4 ms | 1.565× | 0.939× | outside |
| `lox/method_call/smoke` | release | Rust | 25.7 ms | 19.7 ms | 1.302× | 0.843× | outside |
| `lox/properties/smoke` | dev | Go | 95.1 ms | 12.7 ms | 7.485× | 4.392× | outside |
| `lox/properties/smoke` | dev | Rust | 95.1 ms | 14.3 ms | 6.673× | 4.729× | outside |
| `lox/properties/smoke` | release | Go | 19.4 ms | 12.7 ms | 1.527× | 0.812× | outside |
| `lox/properties/smoke` | release | Rust | 19.4 ms | 14.3 ms | 1.361× | 0.874× | outside |
| `lox/string_equality/smoke` | dev | Go | 772.4 ms | 75.9 ms | 10.182× | 7.042× | outside |
| `lox/string_equality/smoke` | dev | Rust | 772.4 ms | 135.0 ms | 5.723× | 4.228× | outside |
| `lox/string_equality/smoke` | release | Go | 116.4 ms | 75.9 ms | 1.534× | 1.373× | within |
| `lox/string_equality/smoke` | release | Rust | 116.4 ms | 135.0 ms | 0.862× | 0.824× | within |
| `lox/trees/smoke` | dev | Go | 72.8 ms | 10.9 ms | 6.701× | 4.610× | outside |
| `lox/trees/smoke` | dev | Rust | 72.8 ms | 12.2 ms | 5.992× | 4.853× | outside |
| `lox/trees/smoke` | release | Go | 16.8 ms | 10.9 ms | 1.542× | 0.958× | outside |
| `lox/trees/smoke` | release | Rust | 16.8 ms | 12.2 ms | 1.379× | 1.009× | outside |
| `lox/zoo/smoke` | dev | Go | 40.8 ms | 6.8 ms | 6.046× | 4.040× | outside |
| `lox/zoo/smoke` | dev | Rust | 40.8 ms | 6.7 ms | 6.126× | 4.785× | outside |
| `lox/zoo/smoke` | release | Go | 9.2 ms | 6.8 ms | 1.359× | 0.744× | outside |
| `lox/zoo/smoke` | release | Rust | 9.2 ms | 6.7 ms | 1.377× | 0.881× | outside |
| `lox/zoo_batch/smoke` | dev | Go | 1.3466 µs/op | 0.1624 µs/op | 8.290× | — | no x86-64 ratio |
| `lox/zoo_batch/smoke` | dev | Rust | 1.3466 µs/op | 0.1696 µs/op | 7.938× | — | no x86-64 ratio |
| `lox/zoo_batch/smoke` | release | Go | 0.2554 µs/op | 0.1624 µs/op | 1.572× | 1.052× | outside |
| `lox/zoo_batch/smoke` | release | Rust | 0.2554 µs/op | 0.1696 µs/op | 1.505× | 0.924× | outside |
| `loc/5000` | dev | Go | 1,053.5 ms | 348.4 ms | 3.024× | 3.236× | within |
| `loc/5000` | dev | Rust | 1,053.5 ms | 671.4 ms | 1.569× | 4.389× | within |
| `loc/5000` | release | Go | 410.8 ms | 348.4 ms | 1.179× | 1.047× | within |
| `loc/5000` | release | Rust | 410.8 ms | 671.4 ms | 0.612× | 1.420× | within |

CPU is per run, except Lox zoo batch: per operation, as its work varies with speed.

## Runtime peak RSS

| Row | Tier | Kova MiB | RSS / C | x86-64 | RSS / Go | x86-64 | RSS / Rust | x86-64 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `sort-main` | dev | 118.4 | 1.000× | 1.088× | 0.497× | 0.544× | 0.999× | 1.082× |
| `sort-main` | release | 118.4 | 1.000× | 1.058× | 0.497× | 0.529× | 0.999× | 1.053× |
| `map-main` | dev | 82.0 | 0.977× | 1.242× | 0.717× | 0.766× | 0.534× | 0.710× |
| `map-main` | release | 79.7 | 0.951× | 1.198× | 0.697× | 0.739× | 0.519× | 0.684× |
| `lru-main` | dev | 12.3 | 1.362× | 1.481× | 0.414× | 0.471× | 0.946× | 0.942× |
| `lru-main` | release | 11.0 | 1.218× | 1.479× | 0.370× | 0.471× | 0.846× | 0.941× |
| `trees-main` | dev | 34.0 | 1.904× | 1.019× | 0.476× | 0.747× | 1.882× | 1.004× |
| `trees-main` | release | 34.0 | 1.903× | 1.019× | 0.476× | 0.747× | 1.881× | 1.003× |
| `json-main` | dev | 172.0 | — | — | 0.590× | 0.519× | 0.351× | 0.330× |
| `json-main` | release | 176.5 | — | — | 0.605× | 0.535× | 0.360× | 0.340× |
| `sieve-main` | dev | 49.5 | 1.001× | 0.981× | 0.495× | 0.492× | 0.997× | 0.971× |
| `sieve-main` | release | 49.5 | 1.001× | 0.981× | 0.495× | 0.491× | 0.997× | 0.970× |
| `raytrace-main` | dev | 2.0 | 1.142× | 1.054× | 0.510× | 1.092× | 1.016× | 1.012× |
| `raytrace-main` | release | 1.9 | 1.062× | 1.039× | 0.474× | 1.077× | 0.945× | 0.998× |
| `nbody-main` | dev | 1.8 | 1.054× | 1.068× | 0.476× | 1.089× | 0.936× | 1.054× |
| `nbody-main` | release | 1.8 | 1.045× | 1.065× | 0.472× | 1.085× | 0.928× | 1.051× |
| `spectralnorm-main` | dev | 1.9 | 1.053× | 1.068× | 0.478× | 1.122× | 0.930× | 1.027× |
| `spectralnorm-main` | release | 1.9 | 1.044× | 1.063× | 0.474× | 1.116× | 0.922× | 1.021× |
| `mandelbrot-main` | dev | 1.8 | 1.054× | 1.129× | 0.367× | 0.703× | 0.936× | 0.995× |
| `mandelbrot-main` | release | 1.8 | 1.036× | 1.129× | 0.361× | 0.703× | 0.920× | 0.995× |
| `lox/binary_trees/smoke` | dev | 2.9 | — | — | 0.321× | 0.654× | 1.081× | 1.648× |
| `lox/binary_trees/smoke` | release | 2.7 | — | — | 0.297× | 0.618× | 1.000× | 1.558× |
| `lox/equality/smoke` | dev | 2.4 | — | — | 0.409× | 1.145× | 1.020× | 1.765× |
| `lox/equality/smoke` | release | 2.3 | — | — | 0.391× | 1.112× | 0.974× | 1.714× |
| `lox/fib/smoke` | dev | 3.0 | — | — | 0.334× | 0.658× | 1.189× | 1.762× |
| `lox/fib/smoke` | release | 2.7 | — | — | 0.300× | 0.625× | 1.069× | 1.674× |
| `lox/instantiation/smoke` | dev | 2.6 | — | — | 0.291× | 0.635× | 1.072× | 1.774× |
| `lox/instantiation/smoke` | release | 2.4 | — | — | 0.277× | 0.617× | 1.020× | 1.725× |
| `lox/invocation/smoke` | dev | 2.7 | — | — | 0.300× | 0.635× | 1.043× | 1.700× |
| `lox/invocation/smoke` | release | 2.5 | — | — | 0.288× | 0.617× | 1.000× | 1.653× |
| `lox/method_call/smoke` | dev | 2.7 | — | — | 0.298× | 0.624× | 1.049× | 1.717× |
| `lox/method_call/smoke` | release | 2.5 | — | — | 0.279× | 0.607× | 0.982× | 1.671× |
| `lox/properties/smoke` | dev | 2.7 | — | — | 0.302× | 0.920× | 1.018× | 2.525× |
| `lox/properties/smoke` | release | 2.6 | — | — | 0.289× | 0.903× | 0.977× | 2.476× |
| `lox/string_equality/smoke` | dev | 3.1 | — | — | 0.485× | 1.512× | 0.930× | 1.915× |
| `lox/string_equality/smoke` | release | 3.0 | — | — | 0.466× | 1.483× | 0.892× | 1.878× |
| `lox/trees/smoke` | dev | 6.5 | — | — | 0.665× | 1.071× | 1.730× | 2.260× |
| `lox/trees/smoke` | release | 6.3 | — | — | 0.641× | 1.044× | 1.668× | 2.203× |
| `lox/zoo/smoke` | dev | 2.6 | — | — | 0.296× | 0.650× | 1.070× | 1.754× |
| `lox/zoo/smoke` | release | 2.5 | — | — | 0.277× | 0.629× | 1.000× | 1.697× |
| `lox/zoo_batch/smoke` | dev | 2.6 | — | — | 0.301× | — | 1.050× | — |
| `lox/zoo_batch/smoke` | release | 2.5 | — | — | 0.283× | 0.619× | 0.988× | 1.645× |
| `loc/5000` | dev | 2.4 | — | — | 0.245× | 0.599× | 0.712× | 1.737× |
| `loc/5000` | release | 2.3 | — | — | 0.234× | 0.594× | 0.680× | 1.722× |

## Build cost

One cold build (empty caches: Go builds its standard library) and one edit build (a one-line change) per tier and lane. Kova dev compares with `go build -gcflags=-N -l` and a Cargo debug build, release with `go build` and `cargo build --release`. Here, Clang is the hand-written C port's compile and link; on x86-64 it is the frozen Clang -O2 replay of the captured C build, a different program. RSS is the largest process's peak.

| Workload | Tier | Cache | Kova CPU ms | Kova RSS MiB | CPU / Clang | CPU / Go | CPU / Rust | x86-64 Kova CPU ms | x86-64 Kova RSS MiB | x86-64 / Clang | x86-64 / Go | x86-64 / Rust |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `sort` | dev | cold | 76.6 | 38.1 | — | 0.013× | 0.215× | 28.4 | 41.9 | — | 0.004× | 0.137× |
| `sort` | dev | edit | 74.9 | 37.9 | — | 0.397× | 0.260× | 26.2 | 40.8 | — | 0.165× | 0.201× |
| `sort` | release | cold | 68.9 | 37.6 | 0.559× | 0.012× | 0.193× | 33.5 | 44.5 | 0.121× | 0.004× | 0.144× |
| `sort` | release | edit | 72.9 | 37.9 | 0.644× | 0.374× | 0.203× | 32.5 | 43.3 | 0.117× | 0.193× | 0.141× |
| `map` | dev | cold | 65.1 | 38.1 | — | 0.011× | 0.160× | 28.7 | 42.9 | — | 0.004× | 0.119× |
| `map` | dev | edit | 78.6 | 38.2 | — | 0.440× | 0.252× | 29.8 | 41.8 | — | 0.204× | 0.219× |
| `map` | release | cold | 69.7 | 37.5 | 0.730× | 0.012× | 0.174× | 34.2 | 45.0 | 0.110× | 0.004× | 0.140× |
| `map` | release | edit | 74.8 | 37.8 | 0.778× | 0.416× | 0.192× | 33.4 | 43.8 | 0.108× | 0.224× | 0.141× |
| `lru` | dev | cold | 80.9 | 38.0 | — | 0.013× | 0.206× | 30.9 | 43.8 | — | 0.004× | 0.129× |
| `lru` | dev | edit | 78.8 | 38.3 | — | 0.421× | 0.251× | 29.2 | 42.6 | — | 0.199× | 0.216× |
| `lru` | release | cold | 81.3 | 37.8 | 0.721× | 0.013× | 0.189× | 37.0 | 45.6 | 0.107× | 0.005× | 0.146× |
| `lru` | release | edit | 75.8 | 37.5 | 0.686× | 0.303× | 0.199× | 36.2 | 44.4 | 0.106× | 0.231× | 0.146× |
| `trees` | dev | cold | 87.3 | 38.1 | — | 0.015× | 0.359× | 24.8 | 40.8 | — | 0.003× | 0.174× |
| `trees` | dev | edit | 82.7 | 38.0 | — | 0.463× | 0.373× | 23.3 | 39.7 | — | 0.158× | 0.215× |
| `trees` | release | cold | 77.5 | 37.5 | 0.861× | 0.013× | 0.316× | 24.9 | 41.2 | 0.124× | 0.003× | 0.211× |
| `trees` | release | edit | 76.4 | 37.4 | 1.125× | 0.450× | 0.314× | 23.8 | 40.3 | 0.117× | 0.163× | 0.205× |
| `json` | dev | cold | 76.0 | 37.8 | — | 0.010× | 0.030× | 32.3 | 43.6 | — | 0.003× | 0.010× |
| `json` | dev | edit | 66.8 | 37.9 | — | 0.287× | 0.211× | 34.0 | 42.6 | — | 0.172× | 0.195× |
| `json` | release | cold | 83.5 | 37.9 | — | 0.011× | 0.022× | 39.7 | 45.4 | 0.077× | 0.004× | 0.008× |
| `json` | release | edit | 93.7 | 37.7 | — | 0.398× | 0.117× | 38.1 | 44.5 | 0.074× | 0.196× | 0.054× |
| `sieve` | dev | cold | 72.9 | 38.0 | — | 0.012× | 0.257× | 25.0 | 40.8 | — | 0.003× | 0.157× |
| `sieve` | dev | edit | 63.0 | 37.9 | — | 0.353× | 0.251× | 23.4 | 39.8 | — | 0.160× | 0.212× |
| `sieve` | release | cold | 80.5 | 37.6 | 0.952× | 0.013× | 0.269× | 25.6 | 41.4 | 0.126× | 0.003× | 0.179× |
| `sieve` | release | edit | 85.8 | 37.6 | 0.922× | 0.479× | 0.325× | 24.6 | 40.4 | 0.124× | 0.167× | 0.173× |
| `set` | dev | cold | 65.1 | 38.0 | — | — | — | 28.0 | 42.7 | — | — | — |
| `set` | dev | edit | 85.6 | 38.1 | — | — | — | 27.0 | 41.6 | — | — | — |
| `set` | release | cold | 83.8 | 37.8 | — | — | — | 33.2 | 43.5 | 0.115× | — | — |
| `set` | release | edit | 80.1 | 37.8 | — | — | — | 32.0 | 42.4 | 0.111× | — | — |
| `raytrace` | dev | cold | 88.8 | 37.8 | — | 0.014× | 0.273× | 30.1 | 43.1 | — | 0.004× | 0.155× |
| `raytrace` | dev | edit | 81.8 | 38.3 | — | 0.381× | 0.333× | 28.5 | 41.9 | — | 0.158× | 0.236× |
| `raytrace` | release | cold | 79.0 | 37.8 | 0.671× | 0.014× | 0.258× | 34.4 | 43.2 | — | 0.004× | 0.162× |
| `raytrace` | release | edit | 77.0 | 37.8 | 0.708× | 0.378× | 0.247× | 34.1 | 41.8 | — | 0.172× | 0.160× |
| `nbody` | dev | cold | 77.3 | 38.0 | — | 0.014× | 0.309× | 25.3 | 40.9 | — | 0.003× | 0.173× |
| `nbody` | dev | edit | 77.8 | 38.0 | — | 0.420× | 0.343× | 23.7 | 39.8 | — | 0.151× | 0.209× |
| `nbody` | release | cold | 78.8 | 37.6 | 0.848× | 0.015× | 0.278× | 26.9 | 42.3 | — | 0.003× | 0.193× |
| `nbody` | release | edit | 73.0 | 37.9 | 0.795× | 0.403× | 0.242× | 25.9 | 41.2 | — | 0.168× | 0.187× |
| `spectralnorm` | dev | cold | 78.2 | 38.0 | — | 0.013× | 0.289× | 24.6 | 40.6 | — | 0.003× | 0.163× |
| `spectralnorm` | dev | edit | 84.2 | 38.0 | — | 0.432× | 0.359× | 23.7 | 39.4 | — | 0.162× | 0.216× |
| `spectralnorm` | release | cold | 70.2 | 37.8 | 0.836× | 0.012× | 0.267× | 26.3 | 42.3 | — | 0.003× | 0.211× |
| `spectralnorm` | release | edit | 71.9 | 37.7 | 0.822× | 0.355× | 0.292× | 25.3 | 41.1 | — | 0.169× | 0.205× |
| `mandelbrot` | dev | cold | 80.1 | 37.8 | — | 0.013× | 0.250× | 27.6 | 41.8 | — | 0.003× | 0.155× |
| `mandelbrot` | dev | edit | 76.9 | 37.9 | — | 0.400× | 0.292× | 25.3 | 40.7 | — | 0.158× | 0.222× |
| `mandelbrot` | release | cold | 87.4 | 37.6 | 1.135× | 0.015× | 0.335× | 29.7 | 42.3 | — | 0.004× | 0.192× |
| `mandelbrot` | release | edit | 75.2 | 37.8 | 0.960× | 0.399× | 0.294× | 27.5 | 41.2 | — | 0.172× | 0.184× |
| `lox` | dev | cold | 88.0 | 41.8 | — | 0.014× | 0.119× | 54.0 | 52.1 | — | 0.006× | 0.083× |
| `lox` | dev | edit | 82.2 | 41.0 | — | 0.354× | 0.213× | 50.6 | 50.8 | — | 0.224× | 0.281× |
| `lox` | release | cold | 105.0 | 48.4 | — | 0.016× | 0.089× | 90.3 | 57.4 | 0.059× | 0.010× | 0.065× |
| `lox` | release | edit | 102.8 | 47.5 | — | 0.356× | 0.088× | 88.2 | 56.3 | 0.059× | 0.306× | 0.064× |
| `loc` | dev | cold | 81.2 | 38.7 | — | 0.011× | 0.103× | 44.2 | 48.1 | — | 0.005× | 0.067× |
| `loc` | dev | edit | 91.9 | 38.4 | — | 0.320× | 0.241× | 41.4 | 47.0 | — | 0.191× | 0.238× |
| `loc` | release | cold | 95.3 | 43.0 | — | 0.012× | 0.072× | 63.1 | 53.7 | 0.048× | 0.007× | 0.047× |
| `loc` | release | edit | 99.9 | 42.3 | — | 0.334× | 0.075× | 61.9 | 50.7 | 0.047× | 0.266× | 0.046× |
| `text_walks` | dev | cold | 85.1 | 37.8 | — | — | — | 25.1 | 41.1 | — | — | — |
| `text_walks` | dev | edit | 74.2 | 38.0 | — | — | — | 24.1 | 40.0 | — | — | — |
| `text_walks` | release | cold | 66.9 | 37.9 | — | — | — | 29.4 | 42.6 | 0.058× | — | — |
| `text_walks` | release | edit | 77.5 | 37.8 | — | — | — | 26.9 | 40.9 | 0.053× | — | — |
| `10k` | dev | cold | 126.6 | 71.4 | — | — | — | 123.8 | 78.7 | — | — | — |
| `10k` | dev | edit | 115.7 | 70.5 | — | — | — | 112.5 | 77.6 | — | — | — |
| `10k` | release | cold | 181.5 | 74.7 | — | — | — | 228.8 | 83.0 | — | — | — |
| `10k` | release | edit | 179.2 | 73.5 | — | — | — | 215.9 | 81.9 | — | — | — |
| `30k` | dev | cold | 209.3 | 155.4 | — | — | — | 305.1 | 151.0 | — | — | — |
| `30k` | dev | edit | 210.7 | 154.6 | — | — | — | 288.6 | 149.9 | — | — | — |
| `30k` | release | cold | 365.3 | 157.4 | — | — | — | 599.9 | 154.6 | — | — | — |
| `30k` | release | edit | 369.9 | 156.2 | — | — | — | 584.2 | 153.6 | — | — | — |
| `100k` | dev | cold | 525.0 | 451.3 | — | — | — | 957.1 | 410.8 | — | — | — |
| `100k` | dev | edit | 486.5 | 450.6 | — | — | — | 903.0 | 409.7 | — | — | — |
| `100k` | release | cold | 1,016.7 | 451.3 | — | — | — | 1,930.2 | 413.0 | — | — | — |
| `100k` | release | edit | 998.8 | 451.2 | — | — | — | 1,879.2 | 411.9 | — | — | — |
| `llm_server` | dev | cold | failed | — | — | — | — | 159.7 | 94.1 | — | 0.007× | — |
| `llm_server` | dev | edit | — | — | — | — | — | 152.5 | 92.9 | — | 0.351× | — |
| `llm_server` | release | cold | failed | — | — | — | — | 287.5 | 102.5 | 0.025× | 0.013× | — |
| `llm_server` | release | edit | — | — | — | — | — | 281.9 | 104.1 | 0.047× | 0.622× | — |
| `http_tls` | dev | cold | failed | — | — | — | — | 111.2 | 76.1 | — | — | — |
| `http_tls` | dev | edit | — | — | — | — | — | 104.9 | 74.9 | — | — | — |
| `http_tls` | release | cold | failed | — | — | — | — | 193.0 | 85.9 | — | — | — |
| `http_tls` | release | edit | — | — | — | — | — | 187.6 | 84.6 | — | — | — |

## Not run or failed

| Row | Lane | Reason |
| --- | --- | --- |
| `llm_server` build | kova dev cold | exit 1: std-crypto-c.h.check.c:2:10: fatal error: 'std/crypto/c.h' file not found |
| `llm_server` build | kova release cold | exit 1: std-crypto-c.h.check.c:2:10: fatal error: 'std/crypto/c.h' file not found |
| `http_tls` build | kova dev cold | exit 1: std-crypto-c.h.check.c:2:10: fatal error: 'std/crypto/c.h' file not found |
| `http_tls` build | kova release cold | exit 1: std-crypto-c.h.check.c:2:10: fatal error: 'std/crypto/c.h' file not found |
