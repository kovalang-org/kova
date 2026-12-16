# Latest benchmark results

**Date:** 2026-12-11 · **Commit:** `8ad490cad977de07873290ed5ede966fb5d48757` · **Host:** AMD Ryzen 5 8600G w/ Radeon 760M Graphics (Linux 7.2.13-100.fc43.x86_64, x86_64).

[Full measurement receipt](results/latest.json.gz) · [How to run](README.md)

Medians of 3 runtime (2 for Lox's full inputs, 1 for `loc/200000`) and 1 build round. Ratios are Kova divided by the indicated lane; lower is better. A dash means the lane has no program for that row or tier.

Lanes: **Kova** is the compiler at the commit above; its runtime rows run programs built with `kova build --release`. **Kova via C** is the same Kova programs compiled to C by Kova's earlier back end and then by Clang `-O2`, captured once ([frozen C reference](README.md#frozen-c-reference), not published, so its figures reproduce only where it is present): runtime rows run the captured executables, and build rows replay the captured Clang steps. **Hand-written C** (Clang `-O2`), **Go** and **Rust** are ports of the same programs to those languages.

† marks a workload whose Kova source was edited after its Kova via C capture: there the Kova via C figures come from the earlier source, and both pass the same output check. The edits are listed under [Edits since the C capture](#edits-since-the-c-capture).

## Runtime CPU time

CPU time is user plus system time. Lox zoo batch CPU is per operation; other times are per input.

| Workload / input | Kova CPU | Kova via C | Go | Rust | Hand-written C (Clang -O2) |
| --- | --- | --- | --- | --- | --- |
| `sort-main` † | 622.15 ms | 1.106× | 0.281× | 1.306× | 1.081× |
| `map-main` † | 375.24 ms | 1.013× | 0.603× | 0.546× | 1.076× |
| `lru-main` | 546.54 ms | 1.166× | 0.439× | 1.199× | 1.390× |
| `trees-main` † | 854.95 ms | 0.799× | 0.386× | 0.877× | 0.977× |
| `json-main` † | 330.08 ms | 0.523× | 0.238× | 0.388× | — |
| `sieve-main` † | 910.33 ms | 0.851× | 0.791× | 0.886× | 0.906× |
| `set-main` † | 294.05 ms | 0.965× | — | — | — |
| `raytrace-main` | 230.60 ms | — | 0.521× | 1.000× | 1.002× |
| `nbody-main` | 308.77 ms | — | 1.050× | 1.675× | 1.140× |
| `spectralnorm-main` | 484.01 ms | — | 0.945× | 0.944× | 1.000× |
| `mandelbrot-main` | 517.22 ms | — | 0.943× | 0.953× | 1.036× |
| `regex_logs-main` | 362.93 ms | — | 0.092× | 0.748× | — |
| `lox/binary_trees/smoke` † | 8.22 ms | 0.790× | 0.563× | 0.737× | — |
| `lox/binary_trees/full` † | 1,586.93 ms | 0.626× | 0.775× | 0.789× | — |
| `lox/equality/smoke` † | 10.62 ms | 0.792× | 0.964× | 0.851× | — |
| `lox/equality/full` † | 2,468.17 ms | 0.770× | 1.223× | 0.838× | — |
| `lox/fib/smoke` † | 9.40 ms | 0.673× | 0.547× | 0.710× | — |
| `lox/fib/full` † | 1,758.56 ms | 0.667× | 0.767× | 0.721× | — |
| `lox/instantiation/smoke` † | 10.80 ms | 0.639× | 0.529× | 0.807× | — |
| `lox/instantiation/full` † | 1,961.03 ms | 0.604× | 0.629× | 0.783× | — |
| `lox/invocation/smoke` † | 11.11 ms | 0.663× | 0.528× | 0.792× | — |
| `lox/invocation/full` † | 2,005.84 ms | 0.635× | 0.680× | 0.773× | — |
| `lox/method_call/smoke` † | 20.59 ms | 0.742× | 0.683× | 0.656× | — |
| `lox/method_call/full` † | 975.41 ms | 0.718× | 0.812× | 0.646× | — |
| `lox/properties/smoke` † | 13.84 ms | 0.686× | 0.555× | 0.638× | — |
| `lox/properties/full` † | 2,624.50 ms | 0.686× | 0.708× | 0.635× | — |
| `lox/string_equality/smoke` † | 156.23 ms | 0.855× | 1.257× | 0.739× | — |
| `lox/string_equality/full` † | 1,929.01 ms | 0.845× | 1.291× | 0.737× | — |
| `lox/trees/smoke` † | 14.81 ms | 0.721× | 0.695× | 0.814× | — |
| `lox/trees/full` † | 2,251.22 ms | 0.732× | 1.248× | 0.925× | — |
| `lox/zoo/smoke` † | 6.48 ms | 0.696× | 0.576× | 0.687× | — |
| `lox/zoo/full` † | 1,884.16 ms | 0.666× | 0.789× | 0.662× | — |
| `lox/zoo_batch/smoke` † | 0.2073 µs/op | 0.694× | 0.747× | 0.687× | — |
| `lox/zoo_batch/full` † | 0.2013 µs/op | 0.677× | 0.784× | 0.685× | — |
| `loc/5000` † | 350.19 ms | 1.291× | 0.911× | 1.248× | — |
| `loc/200000` † | 14,097.61 ms | 1.285× | 0.934× | 1.236× | — |
| `loc/zig-std` † | 163.57 ms | 1.632× | 0.797× | 1.683× | — |
| `loc/zig-lib` † | 2,082.58 ms | 1.652× | 0.837× | 1.344× | — |
| `text_walks/lines` † | 140.07 ms | 0.591× | — | — | — |
| `text_walks/split` † | 251.13 ms | 0.830× | — | — | — |
| `text_walks/words` † | 265.89 ms | 0.636× | — | — | — |

## Build cost

Cold builds start with an empty per-build cache; for Go this includes compiling the standard library packages the program uses. Edit builds rebuild after a one-line change. The dev tier is `kova build`, `go build -gcflags='-N -l'` and `cargo build`; release is `kova build --release`, `go build` and `cargo build --release`. Kova via C builds in release only and replays the captured Clang compile and link steps; the time the earlier back end took to emit the C is not counted. For each serial release build row with a Kova via C measurement, Kova CPU must be at most 15% of that lane's CPU before rounding. Group peak is the peak memory of the build's whole process group, page cache charged to it included; K is the number of concurrent builds. Rows with no runtime figures are built only; `10k`, `30k`, `100k` are generated Kova packages of that many lines.

| Workload | Tier | Cache | K | Kova CPU (ms) | Kova group peak (MiB) | CPU / Kova via C | CPU / Go | CPU / Rust |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `sort` | dev | cold | 1 | 28.60 | 33.94 | — | 0.003× | 0.126× |
| `sort` | dev | edit | 1 | 19.30 | 26.99 | — | 0.112× | 0.136× |
| `sort` † | release | cold | 1 | 31.81 | 34.16 | 0.109× | 0.004× | 0.130× |
| `sort` † | release | edit | 1 | 24.92 | 27.68 | 0.086× | 0.139× | 0.100× |
| `map` | dev | cold | 1 | 27.08 | 34.49 | — | 0.003× | 0.097× |
| `map` | dev | edit | 1 | 23.20 | 27.32 | — | 0.137× | 0.154× |
| `map` † | release | cold | 1 | 32.93 | 34.77 | 0.101× | 0.004× | 0.126× |
| `map` † | release | edit | 1 | 27.11 | 27.88 | 0.085× | 0.161× | 0.103× |
| `lru` | dev | cold | 1 | 33.28 | 35.27 | — | 0.004× | 0.127× |
| `lru` | dev | edit | 1 | 23.53 | 28.18 | — | 0.145× | 0.160× |
| `lru` | release | cold | 1 | 35.97 | 34.92 | 0.102× | 0.004× | 0.138× |
| `lru` | release | edit | 1 | 29.03 | 29.67 | 0.080× | 0.169× | 0.107× |
| `trees` | dev | cold | 1 | 23.39 | 32.62 | — | 0.003× | 0.149× |
| `trees` | dev | edit | 1 | 18.57 | 25.79 | — | 0.120× | 0.149× |
| `trees` † | release | cold | 1 | 24.45 | 32.50 | 0.116× | 0.003× | 0.194× |
| `trees` † | release | edit | 1 | 17.68 | 25.56 | 0.086× | 0.106× | 0.145× |
| `json` | dev | cold | 1 | 29.80 | 35.66 | — | 0.003× | 0.009× |
| `json` | dev | edit | 1 | 24.35 | 28.35 | — | 0.125× | 0.143× |
| `json` † | release | cold | 1 | 45.85 | 36.40 | 0.085× | 0.005× | 0.009× |
| `json` † | release | edit | 1 | 35.32 | 29.57 | 0.066× | 0.167× | 0.047× |
| `sieve` | dev | cold | 1 | 25.80 | 32.86 | — | 0.003× | 0.154× |
| `sieve` | dev | edit | 1 | 17.29 | 26.02 | — | 0.101× | 0.148× |
| `sieve` † | release | cold | 1 | 26.95 | 32.22 | 0.129× | 0.003× | 0.186× |
| `sieve` † | release | edit | 1 | 19.16 | 25.78 | 0.089× | 0.119× | 0.128× |
| `set` | dev | cold | 1 | 28.43 | 34.08 | — | — | — |
| `set` | dev | edit | 1 | 20.54 | 27.13 | — | — | — |
| `set` † | release | cold | 1 | 33.17 | 34.55 | 0.111× | — | — |
| `set` † | release | edit | 1 | 23.35 | 27.29 | 0.077× | — | — |
| `raytrace` | dev | cold | 1 | 30.99 | 35.75 | — | 0.004× | 0.146× |
| `raytrace` | dev | edit | 1 | 22.38 | 28.01 | — | 0.120× | 0.175× |
| `raytrace` | release | cold | 1 | 33.67 | 35.48 | — | 0.004× | 0.145× |
| `raytrace` | release | edit | 1 | 27.25 | 28.23 | — | 0.130× | 0.116× |
| `nbody` | dev | cold | 1 | 24.63 | 33.99 | — | 0.003× | 0.152× |
| `nbody` | dev | edit | 1 | 18.72 | 26.80 | — | 0.110× | 0.145× |
| `nbody` | release | cold | 1 | 26.58 | 33.15 | — | 0.003× | 0.176× |
| `nbody` | release | edit | 1 | 20.78 | 26.14 | — | 0.124× | 0.139× |
| `spectralnorm` | dev | cold | 1 | 24.26 | 33.74 | — | 0.003× | 0.158× |
| `spectralnorm` | dev | edit | 1 | 18.40 | 26.61 | — | 0.114× | 0.152× |
| `spectralnorm` | release | cold | 1 | 26.95 | 33.25 | — | 0.003× | 0.199× |
| `spectralnorm` | release | edit | 1 | 18.77 | 26.07 | — | 0.113× | 0.136× |
| `mandelbrot` | dev | cold | 1 | 28.53 | 34.47 | — | 0.003× | 0.147× |
| `mandelbrot` | dev | edit | 1 | 20.73 | 27.32 | — | 0.112× | 0.177× |
| `mandelbrot` | release | cold | 1 | 29.35 | 34.17 | — | 0.003× | 0.197× |
| `mandelbrot` | release | edit | 1 | 22.26 | 26.88 | — | 0.135× | 0.149× |
| `regex_logs` | dev | cold | 1 | 158.20 | 80.89 | — | 0.016× | 0.022× |
| `regex_logs` | dev | edit | 1 | 149.48 | 72.77 | — | 0.737× | 0.525× |
| `regex_logs` | release | cold | 1 | 264.62 | 82.70 | — | 0.027× | 0.014× |
| `regex_logs` | release | edit | 1 | 252.53 | 82.51 | — | 1.257× | 0.263× |
| `lox` | dev | cold | 1 | 59.26 | 45.30 | — | 0.006× | 0.080× |
| `lox` | dev | edit | 1 | 46.57 | 37.29 | — | 0.188× | 0.229× |
| `lox` † | release | cold | 1 | 79.73 | 46.14 | 0.054× | 0.009× | 0.060× |
| `lox` † | release | edit | 1 | 74.41 | 41.46 | 0.051× | 0.257× | 0.055× |
| `loc` | dev | cold | 1 | 47.69 | 42.23 | — | 0.005× | 0.063× |
| `loc` | dev | edit | 1 | 35.92 | 33.97 | — | 0.144× | 0.184× |
| `loc` † | release | cold | 1 | 64.19 | 44.14 | 0.046× | 0.006× | 0.045× |
| `loc` † | release | edit | 1 | 59.28 | 36.22 | 0.042× | 0.235× | 0.042× |
| `text_walks` | dev | cold | 1 | 26.03 | 34.75 | — | — | — |
| `text_walks` | dev | edit | 1 | 18.87 | 27.15 | — | — | — |
| `text_walks` † | release | cold | 1 | 29.71 | 34.58 | 0.057× | — | — |
| `text_walks` † | release | edit | 1 | 20.64 | 26.78 | 0.039× | — | — |
| `10k` | dev | cold | 1 | 135.99 | 71.91 | — | — | — |
| `10k` | dev | edit | 1 | 113.48 | 63.84 | — | — | — |
| `10k` | release | cold | 1 | 246.69 | 70.38 | — | — | — |
| `10k` | release | edit | 1 | 231.75 | 64.32 | — | — | — |
| `30k` | dev | cold | 1 | 341.81 | 145.39 | — | — | — |
| `30k` | dev | edit | 1 | 319.51 | 136.14 | — | — | — |
| `30k` | release | cold | 1 | 682.89 | 143.37 | — | — | — |
| `30k` | release | edit | 1 | 644.48 | 134.77 | — | — | — |
| `100k` | dev | cold | 1 | 1,064.10 | 400.85 | — | — | — |
| `100k` | dev | edit | 1 | 1,013.81 | 391.79 | — | — | — |
| `100k` | release | cold | 1 | 2,166.06 | 390.73 | — | — | — |
| `100k` | release | edit | 1 | 2,132.68 | 378.43 | — | — | — |
| `llm_server` | dev | cold | 1 | 180.90 | 86.81 | — | 0.008× | — |
| `llm_server` | dev | edit | 1 | 155.32 | 74.73 | — | 0.302× | — |
| `llm_server` † | release | cold | 1 | 326.82 | 87.09 | 0.027× | 0.014× | — |
| `llm_server` † | release | edit | 1 | 305.86 | 81.86 | 0.048× | 0.598× | — |
| `http_tls` | dev | cold | 1 | 127.29 | 67.28 | — | — | — |
| `http_tls` | dev | edit | 1 | 101.16 | 55.73 | — | — | — |
| `http_tls` | release | cold | 1 | 212.31 | 65.01 | — | — | — |
| `http_tls` | release | edit | 1 | 193.28 | 63.25 | — | — | — |

## Runtime peak memory

Peak RSS is per run, not per operation.

| Workload / input | Kova (MiB) | Kova via C (MiB) | Δ vs Kova via C (MiB) | RSS / Kova via C | RSS / Go | RSS / Rust |
| --- | --- | --- | --- | --- | --- | --- |
| `sort-main` † | 126.15 | 115.93 | +10.22 | 1.088× | 0.450× | 1.083× |
| `map-main` † | 85.99 | 71.18 | +14.80 | 1.208× | 0.778× | 0.727× |
| `lru-main` | 11.46 | 9.78 | +1.68 | 1.172× | 0.434× | 0.887× |
| `trees-main` † | 34.18 | 33.30 | +0.88 | 1.026× | 0.823× | 1.004× |
| `json-main` † | 176.09 | 190.92 | -14.84 | 0.922× | 0.542× | 0.340× |
| `sieve-main` † | 48.17 | 49.05 | -0.88 | 0.982× | 0.491× | 0.970× |
| `set-main` † | 41.43 | 40.80 | +0.62 | 1.015× | — | — |
| `raytrace-main` | 2.19 | — | — | — | 1.077× | 0.996× |
| `nbody-main` | 2.19 | — | — | — | 1.085× | 1.057× |
| `spectralnorm-main` | 2.25 | — | — | — | 1.118× | 1.051× |
| `mandelbrot-main` | 2.18 | — | — | — | 0.699× | 0.989× |
| `regex_logs-main` | 111.89 | — | — | — | 0.543× | 1.016× |
| `lox/binary_trees/smoke` † | 6.36 | 2.36 | +4.00 | 2.693× | 0.907× | 2.278× |
| `lox/binary_trees/full` † | 15.41 | 13.72 | +1.69 | 1.123× | 0.942× | 1.465× |
| `lox/equality/smoke` † | 6.32 | 2.31 | +4.00 | 2.731× | 1.622× | 2.546× |
| `lox/equality/full` † | 6.32 | 2.27 | +4.05 | 2.790× | 0.885× | 2.612× |
| `lox/fib/smoke` † | 4.37 | 2.21 | +2.16 | 1.979× | 0.622× | 1.639× |
| `lox/fib/full` † | 4.39 | 2.24 | +2.16 | 1.965× | 0.618× | 1.719× |
| `lox/instantiation/smoke` † | 6.32 | 2.25 | +4.07 | 2.807× | 0.900× | 2.555× |
| `lox/instantiation/full` † | 6.32 | 2.21 | +4.10 | 2.853× | 0.900× | 2.588× |
| `lox/invocation/smoke` † | 6.32 | 2.04 | +4.29 | 3.106× | 0.900× | 2.369× |
| `lox/invocation/full` † | 6.32 | 2.04 | +4.28 | 3.105× | 0.886× | 2.466× |
| `lox/method_call/smoke` † | 6.32 | 2.23 | +4.09 | 2.830× | 0.885× | 2.427× |
| `lox/method_call/full` † | 6.32 | 2.28 | +4.04 | 2.774× | 0.883× | 2.359× |
| `lox/properties/smoke` † | 6.32 | 2.25 | +4.07 | 2.804× | 0.900× | 2.422× |
| `lox/properties/full` † | 6.32 | 2.22 | +4.10 | 2.848× | 0.887× | 2.458× |
| `lox/string_equality/smoke` † | 6.32 | 2.75 | +3.57 | 2.297× | 1.479× | 1.846× |
| `lox/string_equality/full` † | 6.32 | 2.77 | +3.55 | 2.282× | 0.917× | 1.846× |
| `lox/trees/smoke` † | 8.36 | 4.69 | +3.67 | 1.782× | 1.026× | 2.231× |
| `lox/trees/full` † | 57.62 | 65.12 | -7.50 | 0.885× | 0.751× | 1.587× |
| `lox/zoo/smoke` † | 6.32 | 2.05 | +4.27 | 3.084× | 0.917× | 2.424× |
| `lox/zoo/full` † | 6.32 | 2.16 | +4.16 | 2.929× | 0.875× | 2.487× |
| `lox/zoo_batch/smoke` † | 6.32 | 2.18 | +4.14 | 2.896× | 0.901× | 2.420× |
| `lox/zoo_batch/full` † | 6.32 | 2.22 | +4.10 | 2.845× | 0.888× | 2.483× |
| `loc/5000` † | 4.34 | 1.88 | +2.46 | 2.307× | 0.586× | 1.716× |
| `loc/200000` † | 4.35 | 2.12 | +2.23 | 2.054× | 0.564× | 1.745× |
| `loc/zig-std` † | 6.34 | 3.02 | +3.32 | 2.101× | 0.842× | 1.886× |
| `loc/zig-lib` † | 14.27 | 12.57 | +1.70 | 1.135× | 0.807× | 1.264× |
| `text_walks/lines` † | 58.52 | 51.96 | +6.55 | 1.126× | — | — |
| `text_walks/split` † | 58.52 | 51.96 | +6.56 | 1.126× | — | — |
| `text_walks/words` † | 58.52 | 51.94 | +6.57 | 1.127× | — | — |

## Runtime CPU time on macOS (arm64)

**Date:** 2026-12-11 · **Commit:** `8ad490cad977de07873290ed5ede966fb5d48757` · **Host:** Apple M4 Pro, 14 CPUs, 48 GiB, macOS 27.2 (Darwin 27.2.0), 16 KiB pages.

[Report with build cost and memory](results/macos-arm64/REPORT.md) · [How to run](README.md#other-targets)

Medians of 3 runtime rounds (2 for Lox's full inputs, 1 for `loc/200000`), after one untimed run per lane, with the lanes in an order that rotates each round; a row whose rounds spread more than 3% in a lane is timed again. Kova is built ReleaseFast from the commit, its programs with `kova build --release`; hand-written C is the host's Clang `-O2` with the x86-64 flags less `-march=x86-64`, and Go and Rust build for their default target. Each ratio is Kova divided by the lane, lower is better, with its range over the rounds in brackets; beside it, the same ratio on x86-64 from the receipt above (hand-written C, not Kova via C). Nothing isolates the timed programs: no bench mode or CPU pinning.

Timing starts once the 1-minute load average is at most 2 (1.81 at the start); its highest during timing was 3.43. ‡ marks a row with a reading taken above 3, the limit plus the run itself.

| Workload / input | Kova CPU | Kova / C | x86-64 | Kova / Go | x86-64 | Kova / Rust | x86-64 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `sort-main` | 412.55 ms | 1.273× (1.26–1.28) | 1.081× | 0.275× (0.27–0.28) | 0.281× | 1.577× (1.57–1.59) | 1.306× |
| `map-main` | 105.19 ms | 1.483× (1.46–1.49) | 1.076× | 0.362× (0.35–0.37) | 0.603× | 0.520× (0.51–0.53) | 0.546× |
| `lru-main` | 286.39 ms | 1.555× (1.54–1.56) | 1.390× | 0.609× (0.60–0.62) | 0.439× | 1.247× (1.23–1.26) | 1.199× |
| `trees-main` | 487.05 ms | 0.690× (0.63–0.71) | 0.977× | 0.497× (0.49–0.50) | 0.386× | 0.590× (0.58–0.63) | 0.877× |
| `json-main` | 173.41 ms | — | — | 0.306× (0.30–0.31) | 0.238× | 0.642× (0.64–0.65) | 0.388× |
| `sieve-main` | 666.30 ms | 1.159× (1.07–1.18) | 0.906× | 1.119× (0.89–1.20) | 0.791× | 1.146× (1.06–1.17) | 0.886× |
| `raytrace-main` | 148.38 ms | 1.034× (1.02–1.04) | 1.002× | 0.650× (0.64–0.66) | 0.521× | 1.050× (1.04–1.06) | 1.000× |
| `nbody-main` | 178.82 ms | 1.145× (1.14–1.15) | 1.140× | 1.070× (1.07–1.08) | 1.050× | 1.632× (1.62–1.64) | 1.675× |
| `spectralnorm-main` | 273.76 ms | 1.111× (1.10–1.12) | 1.000× | 0.817× (0.81–0.82) | 0.945× | 1.126× (1.12–1.14) | 0.944× |
| `mandelbrot-main` | 277.72 ms | 1.010× (1.00–1.02) | 1.036× | 0.777× (0.76–0.78) | 0.943× | 1.016× (1.00–1.02) | 0.953× |
| `regex_logs-main` | 269.94 ms | — | — | 0.112× (0.11–0.12) | 0.092× | 0.884× (0.87–0.89) | 0.748× |
| `lox/binary_trees/smoke` | 5.75 ms | — | — | 1.006× (0.99–1.02) | 0.563× | 0.793× (0.78–0.82) | 0.737× |
| `lox/binary_trees/full` | 906.21 ms | — | — | 0.886× (0.88–0.89) | 0.775× | 0.838× (0.83–0.84) | 0.789× |
| `lox/equality/smoke` | 7.32 ms | — | — | 1.317× (1.30–1.34) | 0.964× | 0.963× (0.95–0.99) | 0.851× |
| `lox/equality/full` | 1,522.01 ms | — | — | 1.471× (1.46–1.48) | 1.223× | 0.949× (0.94–0.96) | 0.838× |
| `lox/fib/smoke` | 6.86 ms | — | — | 0.897× (0.88–0.90) | 0.547× | 0.853× (0.84–0.86) | 0.710× |
| `lox/fib/full` | 1,154.90 ms | — | — | 0.896× (0.89–0.90) | 0.767× | 0.833× (0.82–0.84) | 0.721× |
| `lox/instantiation/smoke` | 7.18 ms | — | — | 0.742× (0.74–0.76) | 0.529× | 0.937× (0.93–0.95) | 0.807× |
| `lox/instantiation/full` | 1,247.50 ms | — | — | 0.743× (0.73–0.75) | 0.629× | 0.944× (0.94–0.95) | 0.783× |
| `lox/invocation/smoke` | 7.19 ms | — | — | 0.770× (0.75–0.78) | 0.528× | 1.015× (1.00–1.03) | 0.792× |
| `lox/invocation/full` | 1,217.29 ms | — | — | 0.763× (0.76–0.77) | 0.680× | 1.033× (1.03–1.04) | 0.773× |
| `lox/method_call/smoke` | 12.81 ms | — | — | 0.938× (0.92–0.95) | 0.683× | 0.744× (0.73–0.75) | 0.656× |
| `lox/method_call/full` | 591.61 ms | — | — | 0.968× (0.96–0.97) | 0.812× | 0.729× (0.72–0.74) | 0.646× |
| `lox/properties/smoke` | 8.99 ms | — | — | 0.871× (0.86–0.88) | 0.555× | 0.764× (0.75–0.79) | 0.638× |
| `lox/properties/full` | 1,573.61 ms | — | — | 0.889× (0.88–0.90) | 0.708× | 0.740× (0.73–0.75) | 0.635× |
| `lox/string_equality/smoke` | 90.38 ms | — | — | 1.258× (1.24–1.29) | 1.257× | 0.721× (0.70–0.73) | 0.739× |
| `lox/string_equality/full` | 1,115.78 ms | — | — | 1.314× (1.31–1.32) | 1.291× | 0.707× (0.70–0.71) | 0.737× |
| `lox/trees/smoke` | 9.40 ms | — | — | 1.018× (1.00–1.03) | 0.695× | 0.895× (0.89–0.90) | 0.814× |
| `lox/trees/full` | 776.75 ms | — | — | 1.106× (1.10–1.12) | 1.248× | 1.246× (1.24–1.26) | 0.925× |
| `lox/zoo/smoke` | 4.59 ms | — | — | 0.870× (0.84–0.88) | 0.576× | 0.852× (0.82–0.88) | 0.687× |
| `lox/zoo/full` | 1,165.37 ms | — | — | 0.876× (0.86–0.89) | 0.789× | 0.801× (0.79–0.81) | 0.662× |
| `lox/zoo_batch/smoke` | 0.1211 µs/op | — | — | 0.830× (0.82–0.86) | 0.747× | 0.774× (0.76–0.80) | 0.687× |
| `lox/zoo_batch/full` | 0.1224 µs/op | — | — | 0.849× (0.84–0.86) | 0.784× | 0.792× (0.79–0.80) | 0.685× |
| `loc/5000` | 334.28 ms | — | — | 1.048× (1.04–1.07) | 0.911× | 0.266× (0.26–0.27) | 1.248× |
| `loc/200000` | 14,573.20 ms | — | — | 1.042× | 0.934× | 0.297× | 1.236× |
| `loc/zig-std` | 134.16 ms | — | — | 1.064× (1.05–1.09) | 0.797× | 0.892× (0.88–0.95) | 1.683× |
| `loc/zig-lib` ‡ | 1,899.80 ms | — | — | 1.063× (1.05–1.08) | 0.837× | 0.388× (0.38–0.40) | 1.344× |

## Runtime CPU time on Linux (arm64)

**Date:** 2026-12-11 · **Commit:** `8ad490cad977de07873290ed5ede966fb5d48757` · **Host:** a virtual machine (Lima, Apple Virtualization) on Apple M4 Pro: arm64, 10 CPUs, 27 GiB, Fedora Linux 45 (Cloud Edition) (Linux 7.3.8-300.fc45.aarch64), 4 KiB pages.

[Report with build cost and memory](results/linux-arm64/REPORT.md) · [How to run](README.md#other-targets)

Medians of 3 runtime rounds (2 for Lox's full inputs, 1 for `loc/200000`), after one untimed run per lane, with the lanes in an order that rotates each round; a row whose rounds spread more than 3% in a lane is timed again. Kova is built ReleaseFast from the commit, its programs with `kova build --release`; hand-written C is the host's Clang `-O2` with the x86-64 flags less `-march=x86-64`, and Go and Rust build for their default target. Each ratio is Kova divided by the lane, lower is better, with its range over the rounds in brackets; beside it, the same ratio on x86-64 from the receipt above (hand-written C, not Kova via C). Nothing isolates the timed programs: no bench mode or CPU pinning.

Timing starts once the 1-minute load average is at most 2 (1.15 at the start); its highest during timing was 2.05, and on the Mac hosting the virtual machine 2.27.

| Workload / input | Kova CPU | Kova / C | x86-64 | Kova / Go | x86-64 | Kova / Rust | x86-64 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `sort-main` | 423.89 ms | 1.235× (1.23–1.24) | 1.081× | 0.277× (0.27–0.28) | 0.281× | 1.561× (1.55–1.58) | 1.306× |
| `map-main` | 105.72 ms | 1.329× (1.32–1.35) | 1.076× | 0.286× (0.28–0.29) | 0.603× | 0.450× (0.42–0.47) | 0.546× |
| `lru-main` | 303.98 ms | 1.590× (1.58–1.61) | 1.390× | 0.512× (0.51–0.53) | 0.439× | 1.258× (1.25–1.27) | 1.199× |
| `trees-main` | 659.02 ms | 0.598× (0.59–0.61) | 0.977× | 0.424× (0.41–0.43) | 0.386× | 0.568× (0.56–0.58) | 0.877× |
| `json-main` | 221.23 ms | — | — | 0.348× (0.33–0.38) | 0.238× | 0.980× (0.95–0.99) | 0.388× |
| `sieve-main` | 501.12 ms | 0.989× (0.77–1.20) | 0.906× | 0.165× (0.15–0.17) | 0.791× | 1.029× (0.85–1.15) | 0.886× |
| `raytrace-main` | 148.61 ms | 1.044× (1.03–1.05) | 1.002× | 0.650× (0.64–0.66) | 0.521× | 1.039× (1.03–1.05) | 1.000× |
| `nbody-main` | 179.95 ms | 1.077× (1.07–1.08) | 1.140× | 1.069× (1.06–1.08) | 1.050× | 1.626× (1.61–1.64) | 1.675× |
| `spectralnorm-main` | 276.61 ms | 1.142× (1.13–1.15) | 1.000× | 0.815× (0.81–0.83) | 0.945× | 1.126× (1.11–1.14) | 0.944× |
| `mandelbrot-main` | 280.37 ms | 1.014× (1.01–1.02) | 1.036× | 0.776× (0.77–0.78) | 0.943× | 1.028× (1.02–1.04) | 0.953× |
| `regex_logs-main` | 293.52 ms | — | — | 0.119× (0.11–0.15) | 0.092× | 0.925× (0.90–1.10) | 0.748× |
| `lox/binary_trees/smoke` | 5.17 ms | — | — | 0.750× (0.73–0.80) | 0.563× | 0.751× (0.73–0.76) | 0.737× |
| `lox/binary_trees/full` | 1,000.56 ms | — | — | 0.959× (0.95–0.97) | 0.775× | 0.852× (0.84–0.86) | 0.789× |
| `lox/equality/smoke` | 6.45 ms | — | — | 1.157× (1.15–1.21) | 0.964× | 0.963× (0.95–1.01) | 0.851× |
| `lox/equality/full` | 1,559.59 ms | — | — | 1.479× (1.47–1.49) | 1.223× | 1.000× (0.99–1.00) | 0.838× |
| `lox/fib/smoke` | 6.32 ms | — | — | 0.715× (0.66–0.80) | 0.547× | 0.865× (0.83–0.89) | 0.710× |
| `lox/fib/full` | 1,156.38 ms | — | — | 0.694× (0.68–0.71) | 0.767× | 0.818× (0.81–0.83) | 0.721× |
| `lox/instantiation/smoke` | 7.16 ms | — | — | 0.572× (0.54–0.72) | 0.529× | 1.048× (1.00–1.18) | 0.807× |
| `lox/instantiation/full` | 1,236.07 ms | — | — | 0.489× (0.48–0.50) | 0.629× | 0.855× (0.78–0.95) | 0.783× |
| `lox/invocation/smoke` | 6.99 ms | — | — | 0.585× (0.58–0.70) | 0.528× | 0.946× (0.93–0.99) | 0.792× |
| `lox/invocation/full` | 1,214.17 ms | — | — | 0.527× (0.52–0.54) | 0.680× | 0.860× (0.85–0.87) | 0.773× |
| `lox/method_call/smoke` | 13.43 ms | — | — | 0.836× (0.82–0.92) | 0.683× | 0.777× (0.76–0.80) | 0.656× |
| `lox/method_call/full` | 644.91 ms | — | — | 0.895× (0.80–1.02) | 0.812× | 0.773× (0.74–0.80) | 0.646× |
| `lox/properties/smoke` | 9.30 ms | — | — | 0.713× (0.66–0.87) | 0.555× | 0.821× (0.78–0.85) | 0.638× |
| `lox/properties/full` | 1,608.63 ms | — | — | 0.753× (0.63–0.92) | 0.708× | 0.695× (0.67–0.72) | 0.635× |
| `lox/string_equality/smoke` | 90.92 ms | — | — | 1.298× (1.28–1.31) | 1.257× | 0.715× (0.71–0.72) | 0.739× |
| `lox/string_equality/full` | 1,129.66 ms | — | — | 1.332× (1.33–1.34) | 1.291× | 0.717× (0.71–0.72) | 0.737× |
| `lox/trees/smoke` | 9.48 ms | — | — | 0.761× (0.73–0.77) | 0.695× | 0.859× (0.84–0.88) | 0.814× |
| `lox/trees/full` | 872.96 ms | — | — | 1.173× (1.16–1.19) | 1.248× | 1.141× (1.13–1.15) | 0.925× |
| `lox/zoo/smoke` | 3.97 ms | — | — | 0.649× (0.64–0.68) | 0.576× | 0.809× (0.77–0.92) | 0.687× |
| `lox/zoo/full` | 1,283.18 ms | — | — | 0.682× (0.66–0.71) | 0.789× | 0.731× (0.68–0.79) | 0.662× |
| `lox/zoo_batch/smoke` | 0.1347 µs/op | — | — | 0.674× (0.65–0.90) | 0.747× | 0.810× (0.76–0.85) | 0.687× |
| `lox/zoo_batch/full` | 0.1306 µs/op | — | — | 0.657× (0.65–0.66) | 0.784× | 0.837× (0.83–0.84) | 0.685× |
| `loc/5000` | 237.86 ms | — | — | 0.838× (0.82–0.85) | 0.911× | 1.063× (1.04–1.08) | 1.248× |
| `loc/200000` | 9,056.29 ms | — | — | 0.831× | 0.934× | 1.051× | 1.236× |
| `loc/zig-std` | 94.67 ms | — | — | 0.747× (0.73–0.77) | 0.797× | 1.196× (1.18–1.23) | 1.683× |
| `loc/zig-lib` | 1,212.13 ms | — | — | 0.752× (0.73–0.76) | 0.837× | 0.974× (0.95–0.99) | 1.344× |

## Edits since the C capture

The Kova source of each workload below differs from the source its Kova via C lane was built from. The benchmark accepts only these edits, each pinned by file hash and recorded with the description below; a source with any other difference is not measured.

| Workload | Edits |
| --- | --- |
| `sort` | the comparator sort is spelled sort_by; same comparator and stable sort |
| `map` | key pairs using keys.chunks(2), with unchanged removals |
| `trees` | loop and match syntax differ from the capture |
| `json` | match syntax, range bounds, result spelling, byte indexing and the byte-to-string constructor name differ from the capture; strings are built in place and unescaped runs copied whole |
| `sieve` | three-part loops as condition loops |
| `set` | range bounds parenthesised |
| `lox` | match and result spelling, parenthesized range bounds, direct byte indexing, branch-initialized lets and declared equality |
| `loc` | worker task group, match syntax, the byte-to-string constructor name and the comparator sort spelled sort_by differ from the capture; text uses growable String builders |
| `text_walks` | fixture comment and growable String text builder |
| `llm_server` | HTTP header accessor, JSON error type, match syntax, test I/O and test result spelling differ from the capture; text uses growable String builders |
