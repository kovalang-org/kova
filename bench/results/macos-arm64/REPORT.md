# macos-arm64: runtime and build timed run

**Date:** 2026-12-11T16:59:18+08:00 · **Commit:** `8ad490cad977de07873290ed5ede966fb5d48757` · **Host:** Apple M4 Pro, 14 CPUs, 48 GiB, macOS 27.2 (Darwin 27.2.0), 16 KiB pages. Wall time of the run, building included: 14 min.

Tools: Apple clang version 21.0.0; go version go1.27.3 darwin/arm64; rustc 1.99.1; zig 0.17.1.

Load average (1, 5, 15 min): [1.81, 3.24, 2.44] at the start of timing, [2.84, 2.28, 2.16] at the end.

A timed run: medians of 3 rounds per runtime lane (2 for Lox's full inputs, 1 for `loc/200000`), each row timed again when its rounds spread more than 3% in a lane (the reports read the last series). Timing started once the 1-minute load was at most 2; ‡ marks a row with a reading taken above 3, the limit plus the run itself. Each lane gets one untimed run first, which checks its output (on macOS a freshly built program's first run is cold); the lanes run in an order that rotates each round; builds take one cold and one edit reading each. CPU is user plus system time and RSS the peak resident set, both from `wait4`. Not measured here: bench mode (CPU isolation, frequency cap, cache and bandwidth partitioning); CPU pinning; perf counters; pinned hash seeds; Kova via C and matched C lanes (x86-64 capture).

Kova is built ReleaseFast from the commit. Hand-written C is the host's clang -O2 with the x86-64 flags less `-march=x86-64`; Go and Rust use their default target (the target's baseline). Ratios are Kova divided by the reference; lower is better, with the range over the rounds in brackets.

x86-64 ratios: the `bench.py --full` receipt of 2026-12-11 (`8ad490cad977`, AMD Ryzen 5 8600G w/ Radeon 760M Graphics, bench mode, 3 rounds (2 for Lox's full inputs, 1 for `loc/200000`)) for Kova release, C, Go and Rust; no x86-64 Kova dev runtime.

Bar: Kova / reference here ≤ 1.15 × the same ratio on x86-64, per row, tier and reference.

## Runtime CPU

| Tier | Reference | Within the bar | Outside | No verdict |
| --- | --- | --- | --- | --- |
| release | C | 6 | 3 | 0 |
| release | Go | 14 | 23 | 0 |
| release | Rust | 20 | 17 | 0 |

| Row | Tier | Reference | Kova CPU | Reference CPU | Kova / reference | x86-64 | Bar |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `sort-main` | release | C | 412.5 ms | 324.0 ms | 1.273× (1.26–1.28) | 1.081× | outside |
| `sort-main` | release | Go | 412.5 ms | 1,498.8 ms | 0.275× (0.27–0.28) | 0.281× | within |
| `sort-main` | release | Rust | 412.5 ms | 261.7 ms | 1.577× (1.57–1.59) | 1.306× | outside |
| `map-main` | release | C | 105.2 ms | 70.9 ms | 1.483× (1.46–1.49) | 1.076× | outside |
| `map-main` | release | Go | 105.2 ms | 290.8 ms | 0.362× (0.35–0.37) | 0.603× | within |
| `map-main` | release | Rust | 105.2 ms | 202.2 ms | 0.520× (0.51–0.53) | 0.546× | within |
| `lru-main` | release | C | 286.4 ms | 184.1 ms | 1.555× (1.54–1.56) | 1.390× | within |
| `lru-main` | release | Go | 286.4 ms | 470.2 ms | 0.609× (0.60–0.62) | 0.439× | outside |
| `lru-main` | release | Rust | 286.4 ms | 229.6 ms | 1.247× (1.23–1.26) | 1.199× | within |
| `trees-main` | release | C | 487.0 ms | 705.6 ms | 0.690× (0.63–0.71) | 0.977× | within |
| `trees-main` | release | Go | 487.0 ms | 980.9 ms | 0.497× (0.49–0.50) | 0.386× | outside |
| `trees-main` | release | Rust | 487.0 ms | 825.8 ms | 0.590× (0.58–0.63) | 0.877× | within |
| `json-main` | release | Go | 173.4 ms | 565.8 ms | 0.306× (0.30–0.31) | 0.238× | outside |
| `json-main` | release | Rust | 173.4 ms | 270.3 ms | 0.642× (0.64–0.65) | 0.388× | outside |
| `sieve-main` | release | C | 666.3 ms | 574.7 ms | 1.159× (1.07–1.18) | 0.906× | outside |
| `sieve-main` | release | Go | 666.3 ms | 595.2 ms | 1.119× (0.89–1.20) | 0.791× | outside |
| `sieve-main` | release | Rust | 666.3 ms | 581.6 ms | 1.146× (1.06–1.17) | 0.886× | outside |
| `raytrace-main` | release | C | 148.4 ms | 143.5 ms | 1.034× (1.02–1.04) | 1.002× | within |
| `raytrace-main` | release | Go | 148.4 ms | 228.1 ms | 0.650× (0.64–0.66) | 0.521× | outside |
| `raytrace-main` | release | Rust | 148.4 ms | 141.3 ms | 1.050× (1.04–1.06) | 1.000× | within |
| `nbody-main` | release | C | 178.8 ms | 156.2 ms | 1.145× (1.14–1.15) | 1.140× | within |
| `nbody-main` | release | Go | 178.8 ms | 167.1 ms | 1.070× (1.07–1.08) | 1.050× | within |
| `nbody-main` | release | Rust | 178.8 ms | 109.6 ms | 1.632× (1.62–1.64) | 1.675× | within |
| `spectralnorm-main` | release | C | 273.8 ms | 246.5 ms | 1.111× (1.10–1.12) | 1.000× | within |
| `spectralnorm-main` | release | Go | 273.8 ms | 335.2 ms | 0.817× (0.81–0.82) | 0.945× | within |
| `spectralnorm-main` | release | Rust | 273.8 ms | 243.1 ms | 1.126× (1.12–1.14) | 0.944× | outside |
| `mandelbrot-main` | release | C | 277.7 ms | 274.9 ms | 1.010× (1.00–1.02) | 1.036× | within |
| `mandelbrot-main` | release | Go | 277.7 ms | 357.5 ms | 0.777× (0.76–0.78) | 0.943× | within |
| `mandelbrot-main` | release | Rust | 277.7 ms | 273.3 ms | 1.016× (1.00–1.02) | 0.953× | within |
| `regex_logs-main` | release | Go | 269.9 ms | 2,400.9 ms | 0.112× (0.11–0.12) | 0.092× | outside |
| `regex_logs-main` | release | Rust | 269.9 ms | 305.5 ms | 0.884× (0.87–0.89) | 0.748× | outside |
| `lox/binary_trees/smoke` | release | Go | 5.8 ms | 5.7 ms | 1.006× (0.99–1.02) | 0.563× | outside |
| `lox/binary_trees/smoke` | release | Rust | 5.8 ms | 7.3 ms | 0.793× (0.78–0.82) | 0.737× | within |
| `lox/binary_trees/full` | release | Go | 906.2 ms | 1,022.3 ms | 0.886× (0.88–0.89) | 0.775× | within |
| `lox/binary_trees/full` | release | Rust | 906.2 ms | 1,081.7 ms | 0.838× (0.83–0.84) | 0.789× | within |
| `lox/equality/smoke` | release | Go | 7.3 ms | 5.6 ms | 1.317× (1.30–1.34) | 0.964× | outside |
| `lox/equality/smoke` | release | Rust | 7.3 ms | 7.6 ms | 0.963× (0.95–0.99) | 0.851× | within |
| `lox/equality/full` | release | Go | 1,522.0 ms | 1,034.3 ms | 1.471× (1.46–1.48) | 1.223× | outside |
| `lox/equality/full` | release | Rust | 1,522.0 ms | 1,604.0 ms | 0.949× (0.94–0.96) | 0.838× | within |
| `lox/fib/smoke` | release | Go | 6.9 ms | 7.6 ms | 0.897× (0.88–0.90) | 0.547× | outside |
| `lox/fib/smoke` | release | Rust | 6.9 ms | 8.0 ms | 0.853× (0.84–0.86) | 0.710× | outside |
| `lox/fib/full` | release | Go | 1,154.9 ms | 1,288.6 ms | 0.896× (0.89–0.90) | 0.767× | outside |
| `lox/fib/full` | release | Rust | 1,154.9 ms | 1,387.1 ms | 0.833× (0.82–0.84) | 0.721× | outside |
| `lox/instantiation/smoke` | release | Go | 7.2 ms | 9.7 ms | 0.742× (0.74–0.76) | 0.529× | outside |
| `lox/instantiation/smoke` | release | Rust | 7.2 ms | 7.7 ms | 0.937× (0.93–0.95) | 0.807× | outside |
| `lox/instantiation/full` | release | Go | 1,247.5 ms | 1,679.8 ms | 0.743× (0.73–0.75) | 0.629× | outside |
| `lox/instantiation/full` | release | Rust | 1,247.5 ms | 1,321.2 ms | 0.944× (0.94–0.95) | 0.783× | outside |
| `lox/invocation/smoke` | release | Go | 7.2 ms | 9.3 ms | 0.770× (0.75–0.78) | 0.528× | outside |
| `lox/invocation/smoke` | release | Rust | 7.2 ms | 7.1 ms | 1.015× (1.00–1.03) | 0.792× | outside |
| `lox/invocation/full` | release | Go | 1,217.3 ms | 1,596.3 ms | 0.763× (0.76–0.77) | 0.680× | within |
| `lox/invocation/full` | release | Rust | 1,217.3 ms | 1,178.9 ms | 1.033× (1.03–1.04) | 0.773× | outside |
| `lox/method_call/smoke` | release | Go | 12.8 ms | 13.7 ms | 0.938× (0.92–0.95) | 0.683× | outside |
| `lox/method_call/smoke` | release | Rust | 12.8 ms | 17.2 ms | 0.744× (0.73–0.75) | 0.656× | within |
| `lox/method_call/full` | release | Go | 591.6 ms | 611.4 ms | 0.968× (0.96–0.97) | 0.812× | outside |
| `lox/method_call/full` | release | Rust | 591.6 ms | 811.7 ms | 0.729× (0.72–0.74) | 0.646× | within |
| `lox/properties/smoke` | release | Go | 9.0 ms | 10.3 ms | 0.871× (0.86–0.88) | 0.555× | outside |
| `lox/properties/smoke` | release | Rust | 9.0 ms | 11.8 ms | 0.764× (0.75–0.79) | 0.638× | outside |
| `lox/properties/full` | release | Go | 1,573.6 ms | 1,770.4 ms | 0.889× (0.88–0.90) | 0.708× | outside |
| `lox/properties/full` | release | Rust | 1,573.6 ms | 2,125.3 ms | 0.740× (0.73–0.75) | 0.635× | outside |
| `lox/string_equality/smoke` | release | Go | 90.4 ms | 71.9 ms | 1.258× (1.24–1.29) | 1.257× | within |
| `lox/string_equality/smoke` | release | Rust | 90.4 ms | 125.4 ms | 0.721× (0.70–0.73) | 0.739× | within |
| `lox/string_equality/full` | release | Go | 1,115.8 ms | 849.3 ms | 1.314× (1.31–1.32) | 1.291× | within |
| `lox/string_equality/full` | release | Rust | 1,115.8 ms | 1,579.0 ms | 0.707× (0.70–0.71) | 0.737× | within |
| `lox/trees/smoke` | release | Go | 9.4 ms | 9.2 ms | 1.018× (1.00–1.03) | 0.695× | outside |
| `lox/trees/smoke` | release | Rust | 9.4 ms | 10.5 ms | 0.895× (0.89–0.90) | 0.814× | within |
| `lox/trees/full` | release | Go | 776.8 ms | 702.4 ms | 1.106× (1.10–1.12) | 1.248× | within |
| `lox/trees/full` | release | Rust | 776.8 ms | 623.3 ms | 1.246× (1.24–1.26) | 0.925× | outside |
| `lox/zoo/smoke` | release | Go | 4.6 ms | 5.3 ms | 0.870× (0.84–0.88) | 0.576× | outside |
| `lox/zoo/smoke` | release | Rust | 4.6 ms | 5.4 ms | 0.852× (0.82–0.88) | 0.687× | outside |
| `lox/zoo/full` | release | Go | 1,165.4 ms | 1,331.0 ms | 0.876× (0.86–0.89) | 0.789× | within |
| `lox/zoo/full` | release | Rust | 1,165.4 ms | 1,455.2 ms | 0.801× (0.79–0.81) | 0.662× | outside |
| `lox/zoo_batch/smoke` | release | Go | 0.1211 µs/op | 0.1459 µs/op | 0.830× (0.82–0.86) | 0.747× | within |
| `lox/zoo_batch/smoke` | release | Rust | 0.1211 µs/op | 0.1565 µs/op | 0.774× (0.76–0.80) | 0.687× | within |
| `lox/zoo_batch/full` | release | Go | 0.1224 µs/op | 0.1442 µs/op | 0.849× (0.84–0.86) | 0.784× | within |
| `lox/zoo_batch/full` | release | Rust | 0.1224 µs/op | 0.1545 µs/op | 0.792× (0.79–0.80) | 0.685× | outside |
| `loc/5000` | release | Go | 334.3 ms | 318.9 ms | 1.048× (1.04–1.07) | 0.911× | outside |
| `loc/5000` | release | Rust | 334.3 ms | 1,257.9 ms | 0.266× (0.26–0.27) | 1.248× | within |
| `loc/200000` | release | Go | 14,573.2 ms | 13,987.7 ms | 1.042× | 0.934× | within |
| `loc/200000` | release | Rust | 14,573.2 ms | 49,024.8 ms | 0.297× | 1.236× | within |
| `loc/zig-std` | release | Go | 134.2 ms | 126.1 ms | 1.064× (1.05–1.09) | 0.797× | outside |
| `loc/zig-std` | release | Rust | 134.2 ms | 150.4 ms | 0.892× (0.88–0.95) | 1.683× | within |
| `loc/zig-lib` ‡ | release | Go | 1,899.8 ms | 1,786.8 ms | 1.063× (1.05–1.08) | 0.837× | outside |
| `loc/zig-lib` ‡ | release | Rust | 1,899.8 ms | 4,896.7 ms | 0.388× (0.38–0.40) | 1.344× | within |

CPU is per run, except Lox zoo batch: per operation, as its work varies with speed.

## Runtime peak RSS

| Row | Tier | Kova MiB | RSS / C | x86-64 | RSS / Go | x86-64 | RSS / Rust | x86-64 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `sort-main` | release | 120.9 | 1.022× | 1.088× | 0.507× | 0.450× | 1.020× | 1.083× |
| `map-main` | release | 79.3 | 0.946× | 1.274× | 0.691× | 0.778× | 0.517× | 0.727× |
| `lru-main` | release | 11.4 | 1.366× | 1.381× | 0.340× | 0.434× | 0.881× | 0.887× |
| `trees-main` | release | 34.1 | 1.907× | 1.019× | 0.782× | 0.823× | 1.886× | 1.004× |
| `json-main` | release | 174.8 | — | — | 0.522× | 0.542× | 0.357× | 0.340× |
| `sieve-main` | release | 49.6 | 1.003× | 0.983× | 0.496× | 0.491× | 0.999× | 0.970× |
| `raytrace-main` | release | 2.1 | 1.177× | 1.069× | 0.530× | 1.077× | 1.047× | 0.996× |
| `nbody-main` | release | 1.9 | 1.117× | 1.131× | 0.508× | 1.085× | 0.992× | 1.057× |
| `spectralnorm-main` | release | 2.0 | 1.123× | 1.021× | 0.510× | 1.118× | 0.985× | 1.051× |
| `mandelbrot-main` | release | 2.0 | 1.126× | 1.123× | 0.392× | 0.699× | 1.000× | 0.989× |
| `regex_logs-main` | release | 110.2 | — | — | 0.529× | 0.543× | 1.001× | 1.016× |
| `lox/binary_trees/smoke` | release | 3.5 | — | — | 0.390× | 0.907× | 1.270× | 2.278× |
| `lox/binary_trees/full` | release | 14.4 | — | — | 0.806× | 0.942× | 1.206× | 1.465× |
| `lox/equality/smoke` | release | 3.1 | — | — | 0.514× | 1.622× | 1.279× | 2.546× |
| `lox/equality/full` | release | 3.1 | — | — | 0.341× | 0.885× | 1.272× | 2.612× |
| `lox/fib/smoke` | release | 3.3 | — | — | 0.376× | 0.622× | 1.321× | 1.639× |
| `lox/fib/full` | release | 3.5 | — | — | 0.379× | 0.618× | 1.359× | 1.719× |
| `lox/instantiation/smoke` | release | 3.1 | — | — | 0.349× | 0.900× | 1.292× | 2.555× |
| `lox/instantiation/full` | release | 3.1 | — | — | 0.352× | 0.900× | 1.284× | 2.588× |
| `lox/invocation/smoke` | release | 3.2 | — | — | 0.366× | 0.900× | 1.278× | 2.369× |
| `lox/invocation/full` | release | 3.2 | — | — | 0.366× | 0.886× | 1.251× | 2.466× |
| `lox/method_call/smoke` | release | 3.3 | — | — | 0.385× | 0.885× | 1.313× | 2.427× |
| `lox/method_call/full` | release | 3.3 | — | — | 0.373× | 0.883× | 1.280× | 2.359× |
| `lox/properties/smoke` | release | 3.4 | — | — | 0.373× | 0.900× | 1.257× | 2.422× |
| `lox/properties/full` | release | 3.4 | — | — | 0.374× | 0.887× | 1.239× | 2.458× |
| `lox/string_equality/smoke` | release | 4.2 | — | — | 0.669× | 1.479× | 1.263× | 1.846× |
| `lox/string_equality/full` | release | 4.2 | — | — | 0.457× | 0.917× | 1.269× | 1.846× |
| `lox/trees/smoke` | release | 6.8 | — | — | 0.687× | 1.026× | 1.790× | 2.231× |
| `lox/trees/full` | release | 53.9 | — | — | 0.678× | 0.751× | 1.504× | 1.587× |
| `lox/zoo/smoke` | release | 3.2 | — | — | 0.365× | 0.917× | 1.287× | 2.424× |
| `lox/zoo/full` | release | 3.1 | — | — | 0.356× | 0.875× | 1.245× | 2.487× |
| `lox/zoo_batch/smoke` | release | 3.2 | — | — | 0.365× | 0.901× | 1.300× | 2.420× |
| `lox/zoo_batch/full` | release | 3.2 | — | — | 0.348× | 0.888× | 1.284× | 2.483× |
| `loc/5000` | release | 3.1 | — | — | 0.311× | 0.586× | 0.912× | 1.716× |
| `loc/200000` | release | 3.5 | — | — | 0.340× | 0.564× | 0.949× | 1.745× |
| `loc/zig-std` | release | 3.8 | — | — | 0.368× | 0.842× | 0.560× | 1.886× |
| `loc/zig-lib` | release | 11.1 | — | — | 0.518× | 0.807× | 0.402× | 1.264× |

## Build cost

One cold build (empty caches: Go builds its standard library) and one edit build (a one-line change) per tier and lane. Kova dev compares with `go build -gcflags=-N -l` and a Cargo debug build, release with `go build` and `cargo build --release`. Here, C is the hand-written C port's Clang `-O2` compile and link; on x86-64 the reference is Kova via C, a replay of the captured Clang build of the C that Kova's earlier back end emitted: a different program. RSS is the largest process's peak.

| Workload | Tier | Cache | Kova CPU ms | Kova RSS MiB | CPU / C | CPU / Go | CPU / Rust | x86-64 Kova CPU ms | x86-64 Kova RSS MiB | x86-64 / Kova via C | x86-64 / Go | x86-64 / Rust |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `sort` | dev | cold | 18.8 | 30.4 | — | 0.004× | 0.052× | 28.6 | 43.2 | — | 0.003× | 0.126× |
| `sort` | dev | edit | 9.6 | 27.1 | — | 0.056× | 0.037× | 19.3 | 31.7 | — | 0.112× | 0.136× |
| `sort` | release | cold | 14.1 | 31.5 | 0.146× | 0.003× | 0.042× | 31.8 | 43.9 | 0.109× | 0.004× | 0.130× |
| `sort` | release | edit | 12.0 | 28.5 | 0.110× | 0.069× | 0.037× | 24.9 | 32.3 | 0.086× | 0.139× | 0.100× |
| `map` | dev | cold | 13.2 | 31.0 | — | 0.003× | 0.037× | 27.1 | 44.2 | — | 0.003× | 0.097× |
| `map` | dev | edit | 10.0 | 28.0 | — | 0.066× | 0.036× | 23.2 | 32.3 | — | 0.137× | 0.154× |
| `map` | release | cold | 13.6 | 33.4 | 0.161× | 0.003× | 0.041× | 32.9 | 44.8 | 0.101× | 0.004× | 0.126× |
| `map` | release | edit | 11.6 | 29.0 | 0.123× | 0.077× | 0.035× | 27.1 | 33.1 | 0.085× | 0.161× | 0.103× |
| `lru` | dev | cold | 12.6 | 33.1 | — | 0.002× | 0.036× | 33.3 | 45.1 | — | 0.004× | 0.127× |
| `lru` | dev | edit | 10.5 | 28.7 | — | 0.064× | 0.038× | 23.5 | 33.3 | — | 0.145× | 0.160× |
| `lru` | release | cold | 15.2 | 34.4 | 0.128× | 0.003× | 0.044× | 36.0 | 45.2 | 0.102× | 0.004× | 0.138× |
| `lru` | release | edit | 13.4 | 30.2 | 0.136× | 0.083× | 0.039× | 29.0 | 35.1 | 0.080× | 0.169× | 0.107× |
| `trees` | dev | cold | 10.0 | 28.6 | — | 0.002× | 0.044× | 23.4 | 41.8 | — | 0.003× | 0.149× |
| `trees` | dev | edit | 7.8 | 25.1 | — | 0.050× | 0.038× | 18.6 | 30.0 | — | 0.120× | 0.149× |
| `trees` | release | cold | 10.0 | 29.6 | 0.144× | 0.002× | 0.048× | 24.4 | 42.0 | 0.116× | 0.003× | 0.194× |
| `trees` | release | edit | 8.2 | 25.8 | 0.111× | 0.053× | 0.039× | 17.7 | 30.1 | 0.086× | 0.106× | 0.145× |
| `json` | dev | cold | 13.7 | 31.6 | — | 0.002× | 0.006× | 29.8 | 45.1 | — | 0.003× | 0.009× |
| `json` | dev | edit | 11.4 | 28.1 | — | 0.056× | 0.040× | 24.4 | 33.2 | — | 0.125× | 0.143× |
| `json` | release | cold | 17.7 | 34.1 | — | 0.003× | 0.005× | 45.8 | 46.3 | 0.085× | 0.005× | 0.009× |
| `json` | release | edit | 15.8 | 30.1 | — | 0.072× | 0.024× | 35.3 | 34.9 | 0.066× | 0.167× | 0.047× |
| `sieve` | dev | cold | 10.1 | 28.7 | — | 0.002× | 0.045× | 25.8 | 42.1 | — | 0.003× | 0.154× |
| `sieve` | dev | edit | 8.3 | 25.3 | — | 0.054× | 0.039× | 17.3 | 30.3 | — | 0.101× | 0.148× |
| `sieve` | release | cold | 10.8 | 29.9 | 0.119× | 0.002× | 0.044× | 27.0 | 41.8 | 0.129× | 0.003× | 0.186× |
| `sieve` | release | edit | 8.6 | 26.2 | 0.111× | 0.052× | 0.035× | 19.2 | 30.4 | 0.089× | 0.119× | 0.128× |
| `set` | dev | cold | 11.4 | 30.4 | — | — | — | 28.4 | 43.8 | — | — | — |
| `set` | dev | edit | 9.4 | 27.4 | — | — | — | 20.5 | 32.1 | — | — | — |
| `set` | release | cold | 12.7 | 32.5 | — | — | — | 33.2 | 44.7 | 0.111× | — | — |
| `set` | release | edit | 11.0 | 28.0 | — | — | — | 23.4 | 32.8 | 0.077× | — | — |
| `raytrace` | dev | cold | 12.7 | 32.7 | — | 0.002× | 0.048× | 31.0 | 45.2 | — | 0.004× | 0.146× |
| `raytrace` | dev | edit | 10.6 | 27.2 | — | 0.061× | 0.047× | 22.4 | 32.8 | — | 0.120× | 0.175× |
| `raytrace` | release | cold | 15.2 | 33.0 | 0.153× | 0.003× | 0.051× | 33.7 | 45.2 | — | 0.004× | 0.145× |
| `raytrace` | release | edit | 12.7 | 28.6 | 0.120× | 0.068× | 0.043× | 27.3 | 33.1 | — | 0.130× | 0.116× |
| `nbody` | dev | cold | 10.5 | 30.5 | — | 0.002× | 0.050× | 24.6 | 43.0 | — | 0.003× | 0.152× |
| `nbody` | dev | edit | 8.4 | 24.9 | — | 0.050× | 0.045× | 18.7 | 30.9 | — | 0.110× | 0.145× |
| `nbody` | release | cold | 11.3 | 30.2 | 0.156× | 0.002× | 0.049× | 26.6 | 42.4 | — | 0.003× | 0.176× |
| `nbody` | release | edit | 9.1 | 25.3 | 0.118× | 0.056× | 0.041× | 20.8 | 30.8 | — | 0.124× | 0.139× |
| `spectralnorm` | dev | cold | 10.3 | 28.9 | — | 0.002× | 0.042× | 24.3 | 42.9 | — | 0.003× | 0.158× |
| `spectralnorm` | dev | edit | 8.1 | 24.8 | — | 0.051× | 0.040× | 18.4 | 30.9 | — | 0.114× | 0.152× |
| `spectralnorm` | release | cold | 10.8 | 29.1 | 0.136× | 0.002× | 0.047× | 27.0 | 42.6 | — | 0.003× | 0.199× |
| `spectralnorm` | release | edit | 8.6 | 25.2 | 0.109× | 0.054× | 0.039× | 18.8 | 30.8 | — | 0.113× | 0.136× |
| `mandelbrot` | dev | cold | 11.1 | 29.9 | — | 0.002× | 0.044× | 28.5 | 43.7 | — | 0.003× | 0.147× |
| `mandelbrot` | dev | edit | 9.0 | 26.8 | — | 0.052× | 0.041× | 20.7 | 31.6 | — | 0.112× | 0.177× |
| `mandelbrot` | release | cold | 12.3 | 31.0 | 0.187× | 0.002× | 0.057× | 29.4 | 43.8 | — | 0.003× | 0.197× |
| `mandelbrot` | release | edit | 10.0 | 27.4 | 0.156× | 0.058× | 0.042× | 22.3 | 31.6 | — | 0.135× | 0.149× |
| `regex_logs` | dev | cold | 60.1 | 79.4 | — | 0.010× | 0.015× | 158.2 | 90.1 | — | 0.016× | 0.022× |
| `regex_logs` | dev | edit | 57.7 | 74.5 | — | 0.302× | 0.151× | 149.5 | 77.6 | — | 0.737× | 0.525× |
| `regex_logs` | release | cold | 114.3 | 91.9 | — | 0.020× | 0.010× | 264.6 | 91.1 | — | 0.027× | 0.014× |
| `regex_logs` | release | edit | 112.4 | 88.4 | — | 0.604× | 0.138× | 252.5 | 88.8 | — | 1.257× | 0.263× |
| `lox` | dev | cold | 23.2 | 42.5 | — | 0.004× | 0.035× | 59.3 | 54.6 | — | 0.006× | 0.080× |
| `lox` | dev | edit | 20.6 | 36.5 | — | 0.098× | 0.058× | 46.6 | 42.2 | — | 0.188× | 0.229× |
| `lox` | release | cold | 35.6 | 45.1 | — | 0.007× | 0.034× | 79.7 | 55.9 | 0.054× | 0.009× | 0.060× |
| `lox` | release | edit | 33.4 | 42.6 | — | 0.140× | 0.032× | 74.4 | 46.7 | 0.051× | 0.257× | 0.055× |
| `loc` | dev | cold | 19.1 | 39.6 | — | 0.003× | 0.029× | 47.7 | 51.6 | — | 0.005× | 0.063× |
| `loc` | dev | edit | 16.5 | 34.9 | — | 0.072× | 0.047× | 35.9 | 39.1 | — | 0.144× | 0.184× |
| `loc` | release | cold | 29.0 | 42.3 | — | 0.004× | 0.026× | 64.2 | 54.2 | 0.046× | 0.006× | 0.045× |
| `loc` | release | edit | 26.7 | 37.6 | — | 0.108× | 0.024× | 59.3 | 41.8 | 0.042× | 0.235× | 0.042× |
| `text_walks` | dev | cold | 11.0 | 30.4 | — | — | — | 26.0 | 44.1 | — | — | — |
| `text_walks` | dev | edit | 8.8 | 27.1 | — | — | — | 18.9 | 31.8 | — | — | — |
| `text_walks` | release | cold | 11.7 | 31.0 | — | — | — | 29.7 | 44.3 | 0.057× | — | — |
| `text_walks` | release | edit | 9.9 | 26.8 | — | — | — | 20.6 | 31.6 | 0.039× | — | — |
| `10k` | dev | cold | 49.8 | 68.4 | — | — | — | 136.0 | 80.3 | — | — | — |
| `10k` | dev | edit | 45.6 | 62.6 | — | — | — | 113.5 | 68.0 | — | — | — |
| `10k` | release | cold | 99.1 | 68.9 | — | — | — | 246.7 | 79.3 | — | — | — |
| `10k` | release | edit | 95.8 | 64.6 | — | — | — | 231.8 | 68.8 | — | — | — |
| `30k` | dev | cold | 129.4 | 140.2 | — | — | — | 341.8 | 151.0 | — | — | — |
| `30k` | dev | edit | 119.9 | 136.0 | — | — | — | 319.5 | 138.1 | — | — | — |
| `30k` | release | cold | 275.9 | 140.2 | — | — | — | 682.9 | 149.9 | — | — | — |
| `30k` | release | edit | 268.5 | 136.3 | — | — | — | 644.5 | 137.7 | — | — | — |
| `100k` | dev | cold | 409.7 | 397.4 | — | — | — | 1,064.1 | 397.0 | — | — | — |
| `100k` | dev | edit | 382.8 | 392.9 | — | — | — | 1,013.8 | 387.0 | — | — | — |
| `100k` | release | cold | 892.3 | 392.1 | — | — | — | 2,166.1 | 388.5 | — | — | — |
| `100k` | release | edit | 864.7 | 388.5 | — | — | — | 2,132.7 | 375.4 | — | — | — |
| `llm_server` | dev | cold | 74.5 | 86.0 | — | 0.005× | — | 180.9 | 97.1 | — | 0.008× | — |
| `llm_server` | dev | edit | 66.8 | 76.8 | — | 0.138× | — | 155.3 | 80.8 | — | 0.302× | — |
| `llm_server` | release | cold | 145.7 | 95.9 | — | 0.009× | — | 326.8 | 98.7 | 0.027× | 0.014× | — |
| `llm_server` | release | edit | 141.3 | 90.1 | — | 0.285× | — | 305.9 | 90.0 | 0.048× | 0.598× | — |
| `http_tls` | dev | cold | 50.1 | 66.4 | — | — | — | 127.3 | 78.3 | — | — | — |
| `http_tls` | dev | edit | 44.2 | 59.2 | — | — | — | 101.2 | 62.6 | — | — | — |
| `http_tls` | release | cold | 93.6 | 77.4 | — | — | — | 212.3 | 76.9 | — | — | — |
| `http_tls` | release | edit | 88.3 | 70.4 | — | — | — | 193.3 | 71.6 | — | — | — |
