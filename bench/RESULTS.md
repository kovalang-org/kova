# Latest benchmark results

**Date:** 2026-12-08 · **Commit:** `bb3ab088745d9e6a7f14caf52fb9eea453fa4af5` · **Host:** AMD Ryzen 5 8600G w/ Radeon 760M Graphics (Linux 7.2.13-100.fc43.x86_64, x86_64).

[Full measurement receipt](results/latest.json.gz) · [How to run](README.md)

Medians of 5 runtime and 5 build rounds. Ratios are Kova divided by the indicated lane; lower is better. A dash means no measurement. Rows marked “source changed since capture” compare the current Kova source with the captured C source.

## Runtime CPU time

CPU time is user plus system time. Lox zoo batch CPU is per operation; other times are per input.

| Workload / input | Kova CPU | Clang -O2 | Go | Rust | Hand-written C (Clang -O2) |
| --- | --- | --- | --- | --- | --- |
| `sort-main` (source changed since capture) | 759.56 ms | 1.393× | 0.351× | 1.644× | 1.362× |
| `map-main` (source changed since capture) | 482.34 ms | 1.393× | 0.827× | 0.787× | 1.499× |
| `lru-main` | 605.79 ms | 1.365× | 0.560× | 1.395× | 1.573× |
| `trees-main` (source changed since capture) | 867.90 ms | 0.861× | 0.433× | 0.922× | 1.040× |
| `json-main` (source changed since capture) | 372.45 ms | 0.727× | 0.315× | 0.480× | — |
| `sieve-main` (source changed since capture) | 989.44 ms | 0.951× | 0.886× | 1.003× | 1.016× |
| `set-main` (source changed since capture) | 340.38 ms | 1.214× | — | — | — |
| `raytrace-main` | 237.32 ms | — | 0.542× | 1.039× | 1.036× |
| `nbody-main` | 303.88 ms | — | 1.037× | 1.662× | 1.127× |
| `spectralnorm-main` | 492.21 ms | — | 0.956× | 0.964× | 1.022× |
| `mandelbrot-main` | 518.70 ms | — | 0.949× | 0.958× | 1.043× |
| `lox/binary_trees/smoke` (source changed since capture) | 10.28 ms | 1.011× | 0.857× | 0.943× | — |
| `lox/binary_trees/full` (source changed since capture) | 2,032.36 ms | 0.845× | 1.089× | 1.058× | — |
| `lox/equality/smoke` (source changed since capture) | 11.51 ms | 0.855× | 1.081× | 0.928× | — |
| `lox/equality/full` (source changed since capture) | 2,736.44 ms | 0.868× | 1.339× | 0.945× | — |
| `lox/fib/smoke` (source changed since capture) | 12.52 ms | 0.921× | 0.818× | 0.933× | — |
| `lox/fib/full` (source changed since capture) | 2,399.66 ms | 0.902× | 1.069× | 0.976× | — |
| `lox/instantiation/smoke` (source changed since capture) | 15.97 ms | 0.959× | 0.817× | 1.212× | — |
| `lox/instantiation/full` (source changed since capture) | 3,075.87 ms | 0.967× | 0.997× | 1.236× | — |
| `lox/invocation/smoke` (source changed since capture) | 15.39 ms | 0.948× | 0.816× | 1.133× | — |
| `lox/invocation/full` (source changed since capture) | 2,968.88 ms | 0.935× | 1.023× | 1.166× | — |
| `lox/method_call/smoke` (source changed since capture) | 26.29 ms | 0.966× | 0.939× | 0.843× | — |
| `lox/method_call/full` (source changed since capture) | 1,305.52 ms | 0.974× | 1.101× | 0.850× | — |
| `lox/properties/smoke` (source changed since capture) | 18.81 ms | 0.948× | 0.812× | 0.874× | — |
| `lox/properties/full` (source changed since capture) | 3,615.82 ms | 0.961× | 0.983× | 0.869× | — |
| `lox/string_equality/smoke` (source changed since capture) | 171.91 ms | 0.947× | 1.373× | 0.824× | — |
| `lox/string_equality/full` (source changed since capture) | 2,103.57 ms | 0.933× | 1.397× | 0.808× | — |
| `lox/trees/smoke` (source changed since capture) | 17.87 ms | 0.895× | 0.958× | 1.009× | — |
| `lox/trees/full` (source changed since capture) | 2,522.26 ms | 0.873× | 1.704× | 1.225× | — |
| `lox/zoo/smoke` (source changed since capture) | 8.32 ms | 0.909× | 0.744× | 0.881× | — |
| `lox/zoo/full` (source changed since capture) | 2,579.97 ms | 0.925× | 1.098× | 0.905× | — |
| `lox/zoo_batch/smoke` (source changed since capture) | 0.274 µs/op | 0.925× | 1.052× | 0.924× | — |
| `lox/zoo_batch/full` (source changed since capture) | 0.2756 µs/op | 0.931× | 1.088× | 0.931× | — |
| `loc/5000` (source changed since capture) | 389.32 ms | 1.481× | 1.047× | 1.420× | — |
| `loc/200000` (source changed since capture) | 15,537.22 ms | 1.458× | 1.051× | 1.390× | — |
| `loc/zig-std` (source changed since capture) | 182.37 ms | 1.835× | 0.911× | 1.928× | — |
| `loc/zig-lib` (source changed since capture) | 2,212.53 ms | 1.769× | 0.906× | 1.452× | — |
| `text_walks/lines` (source changed since capture) | 160.51 ms | 0.699× | — | — | — |
| `text_walks/split` (source changed since capture) | 269.90 ms | 0.914× | — | — | — |
| `text_walks/words` (source changed since capture) | 432.54 ms | 1.055× | — | — | — |

## Build cost

Cold builds start with an empty per-build cache. Edit builds rebuild after a one-line change. Clang replays the captured compile and link steps; it does not run a C emitter. Group peak includes charged page cache; K is the number of concurrent builds.

| Workload | Tier | Cache | K | Kova CPU (ms) | Kova group peak (MiB) | CPU / Clang -O2 | CPU / Go | CPU / Rust |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `sort` (source changed since capture) | dev | cold | 1 | 28.40 | 32.71 | — | 0.004× | 0.137× |
| `sort` (source changed since capture) | dev | edit | 1 | 26.19 | 32.59 | — | 0.165× | 0.201× |
| `sort` (source changed since capture) | release | cold | 1 | 33.49 | 35.09 | 0.121× | 0.004× | 0.144× |
| `sort` (source changed since capture) | release | edit | 1 | 32.48 | 35.05 | 0.117× | 0.193× | 0.141× |
| `map` (source changed since capture) | dev | cold | 1 | 28.70 | 33.49 | — | 0.004× | 0.119× |
| `map` (source changed since capture) | dev | edit | 1 | 29.82 | 33.46 | — | 0.204× | 0.219× |
| `map` (source changed since capture) | release | cold | 1 | 34.17 | 35.48 | 0.110× | 0.004× | 0.140× |
| `map` (source changed since capture) | release | edit | 1 | 33.42 | 35.36 | 0.108× | 0.224× | 0.141× |
| `lru` | dev | cold | 1 | 30.94 | 34.38 | — | 0.004× | 0.129× |
| `lru` | dev | edit | 1 | 29.21 | 34.30 | — | 0.199× | 0.216× |
| `lru` | release | cold | 1 | 37.02 | 36.02 | 0.107× | 0.005× | 0.146× |
| `lru` | release | edit | 1 | 36.22 | 35.85 | 0.106× | 0.231× | 0.146× |
| `trees` (source changed since capture) | dev | cold | 1 | 24.77 | 31.79 | — | 0.003× | 0.174× |
| `trees` (source changed since capture) | dev | edit | 1 | 23.28 | 31.67 | — | 0.158× | 0.215× |
| `trees` (source changed since capture) | release | cold | 1 | 24.95 | 31.99 | 0.124× | 0.003× | 0.211× |
| `trees` (source changed since capture) | release | edit | 1 | 23.77 | 31.99 | 0.117× | 0.163× | 0.205× |
| `json` (source changed since capture) | dev | cold | 1 | 32.31 | 34.34 | — | 0.003× | 0.010× |
| `json` (source changed since capture) | dev | edit | 1 | 33.99 | 34.20 | — | 0.172× | 0.195× |
| `json` (source changed since capture) | release | cold | 1 | 39.66 | 36.02 | 0.077× | 0.004× | 0.008× |
| `json` (source changed since capture) | release | edit | 1 | 38.08 | 36.12 | 0.074× | 0.196× | 0.054× |
| `sieve` (source changed since capture) | dev | cold | 1 | 24.99 | 31.89 | — | 0.003× | 0.157× |
| `sieve` (source changed since capture) | dev | edit | 1 | 23.39 | 31.77 | — | 0.160× | 0.212× |
| `sieve` (source changed since capture) | release | cold | 1 | 25.55 | 32.31 | 0.126× | 0.003× | 0.179× |
| `sieve` (source changed since capture) | release | edit | 1 | 24.61 | 32.22 | 0.124× | 0.167× | 0.173× |
| `set` (source changed since capture) | dev | cold | 1 | 27.96 | 33.40 | — | — | — |
| `set` (source changed since capture) | dev | edit | 1 | 27.04 | 33.22 | — | — | — |
| `set` (source changed since capture) | release | cold | 1 | 33.20 | 33.84 | 0.115× | — | — |
| `set` (source changed since capture) | release | edit | 1 | 32.00 | 33.94 | 0.111× | — | — |
| `raytrace` | dev | cold | 1 | 30.11 | 34.05 | — | 0.004× | 0.155× |
| `raytrace` | dev | edit | 1 | 28.45 | 33.89 | — | 0.158× | 0.236× |
| `raytrace` | release | cold | 1 | 34.43 | 33.87 | — | 0.004× | 0.162× |
| `raytrace` | release | edit | 1 | 34.13 | 33.42 | — | 0.172× | 0.160× |
| `nbody` | dev | cold | 1 | 25.30 | 31.93 | — | 0.003× | 0.173× |
| `nbody` | dev | edit | 1 | 23.73 | 31.92 | — | 0.151× | 0.209× |
| `nbody` | release | cold | 1 | 26.88 | 33.16 | — | 0.003× | 0.193× |
| `nbody` | release | edit | 1 | 25.88 | 33.03 | — | 0.168× | 0.187× |
| `spectralnorm` | dev | cold | 1 | 24.57 | 31.69 | — | 0.003× | 0.163× |
| `spectralnorm` | dev | edit | 1 | 23.68 | 31.69 | — | 0.162× | 0.216× |
| `spectralnorm` | release | cold | 1 | 26.31 | 33.05 | — | 0.003× | 0.211× |
| `spectralnorm` | release | edit | 1 | 25.28 | 32.98 | — | 0.169× | 0.205× |
| `mandelbrot` | dev | cold | 1 | 27.62 | 32.68 | — | 0.003× | 0.155× |
| `mandelbrot` | dev | edit | 1 | 25.32 | 32.61 | — | 0.158× | 0.222× |
| `mandelbrot` | release | cold | 1 | 29.66 | 32.81 | — | 0.004× | 0.192× |
| `mandelbrot` | release | edit | 1 | 27.53 | 32.70 | — | 0.172× | 0.184× |
| `lox` (source changed since capture) | dev | cold | 1 | 53.98 | 42.95 | — | 0.006× | 0.083× |
| `lox` (source changed since capture) | dev | edit | 1 | 50.57 | 42.63 | — | 0.224× | 0.281× |
| `lox` (source changed since capture) | release | cold | 1 | 90.30 | 47.89 | 0.059× | 0.010× | 0.065× |
| `lox` (source changed since capture) | release | edit | 1 | 88.21 | 47.75 | 0.059× | 0.306× | 0.064× |
| `loc` (source changed since capture) | dev | cold | 1 | 44.17 | 38.83 | — | 0.005× | 0.067× |
| `loc` (source changed since capture) | dev | edit | 1 | 41.37 | 38.77 | — | 0.191× | 0.238× |
| `loc` (source changed since capture) | release | cold | 1 | 63.10 | 43.95 | 0.048× | 0.007× | 0.047× |
| `loc` (source changed since capture) | release | edit | 1 | 61.94 | 41.95 | 0.047× | 0.266× | 0.046× |
| `text_walks` (source changed since capture) | dev | cold | 1 | 25.13 | 32.19 | — | — | — |
| `text_walks` (source changed since capture) | dev | edit | 1 | 24.15 | 32.12 | — | — | — |
| `text_walks` (source changed since capture) | release | cold | 1 | 29.40 | 33.31 | 0.058× | — | — |
| `text_walks` (source changed since capture) | release | edit | 1 | 26.85 | 32.77 | 0.053× | — | — |
| `10k` | dev | cold | 1 | 123.77 | 70.59 | — | — | — |
| `10k` | dev | edit | 1 | 112.52 | 70.22 | — | — | — |
| `10k` | release | cold | 1 | 228.76 | 74.70 | — | — | — |
| `10k` | release | edit | 1 | 215.92 | 74.30 | — | — | — |
| `30k` | dev | cold | 1 | 305.11 | 145.57 | — | — | — |
| `30k` | dev | edit | 1 | 288.64 | 144.38 | — | — | — |
| `30k` | release | cold | 1 | 599.90 | 149.01 | — | — | — |
| `30k` | release | edit | 1 | 584.20 | 148.03 | — | — | — |
| `100k` | dev | cold | 1 | 957.10 | 414.78 | — | — | — |
| `100k` | dev | edit | 1 | 902.97 | 411.08 | — | — | — |
| `100k` | release | cold | 1 | 1,930.15 | 417.42 | — | — | — |
| `100k` | release | edit | 1 | 1,879.21 | 413.57 | — | — | — |
| `llm_server` (source changed since capture) | dev | cold | 1 | 159.68 | 83.74 | — | 0.007× | — |
| `llm_server` (source changed since capture) | dev | edit | 1 | 152.48 | 83.07 | — | 0.351× | — |
| `llm_server` (source changed since capture) | release | cold | 1 | 287.50 | 90.98 | 0.025× | 0.013× | — |
| `llm_server` (source changed since capture) | release | edit | 1 | 281.88 | 93.34 | 0.047× | 0.622× | — |
| `http_tls` | dev | cold | 1 | 111.20 | 65.07 | — | — | — |
| `http_tls` | dev | edit | 1 | 104.89 | 64.47 | — | — | — |
| `http_tls` | release | cold | 1 | 192.98 | 74.13 | — | — | — |
| `http_tls` | release | edit | 1 | 187.62 | 73.34 | — | — | — |

## Runtime peak memory

Peak RSS is per run, not per operation.

| Workload / input | Kova (MiB) | Clang -O2 (MiB) | Δ vs Clang (MiB) | RSS / Clang -O2 | RSS / Go | RSS / Rust |
| --- | --- | --- | --- | --- | --- | --- |
| `sort-main` (source changed since capture) | 122.66 | 115.95 | +6.71 | 1.058× | 0.529× | 1.053× |
| `map-main` (source changed since capture) | 80.80 | 71.29 | +9.52 | 1.133× | 0.739× | 0.684× |
| `lru-main` | 12.19 | 9.77 | +2.41 | 1.247× | 0.471× | 0.941× |
| `trees-main` (source changed since capture) | 34.17 | 33.28 | +0.89 | 1.027× | 0.747× | 1.003× |
| `json-main` (source changed since capture) | 176.06 | 191.03 | -14.97 | 0.922× | 0.535× | 0.340× |
| `sieve-main` (source changed since capture) | 48.17 | 49.04 | -0.87 | 0.982× | 0.491× | 0.970× |
| `set-main` (source changed since capture) | 50.18 | 40.81 | +9.37 | 1.230× | — | — |
| `raytrace-main` | 2.19 | — | — | — | 1.077× | 0.998× |
| `nbody-main` | 2.19 | — | — | — | 1.085× | 1.051× |
| `spectralnorm-main` | 2.25 | — | — | — | 1.116× | 1.021× |
| `mandelbrot-main` | 2.19 | — | — | — | 0.703× | 0.995× |
| `lox/binary_trees/smoke` (source changed since capture) | 4.34 | 2.38 | +1.96 | 1.827× | 0.618× | 1.558× |
| `lox/binary_trees/full` (source changed since capture) | 18.42 | 13.75 | +4.67 | 1.339× | 1.157× | 1.751× |
| `lox/equality/smoke` (source changed since capture) | 4.33 | 2.22 | +2.11 | 1.952× | 1.112× | 1.714× |
| `lox/equality/full` (source changed since capture) | 4.34 | 2.25 | +2.09 | 1.930× | 0.608× | 1.770× |
| `lox/fib/smoke` (source changed since capture) | 4.39 | 2.31 | +2.07 | 1.897× | 0.625× | 1.674× |
| `lox/fib/full` (source changed since capture) | 4.41 | 2.31 | +2.10 | 1.909× | 0.622× | 1.667× |
| `lox/instantiation/smoke` (source changed since capture) | 4.33 | 2.23 | +2.10 | 1.942× | 0.617× | 1.725× |
| `lox/instantiation/full` (source changed since capture) | 4.33 | 2.22 | +2.11 | 1.949× | 0.616× | 1.744× |
| `lox/invocation/smoke` (source changed since capture) | 4.33 | 2.07 | +2.27 | 2.096× | 0.617× | 1.653× |
| `lox/invocation/full` (source changed since capture) | 4.33 | 2.11 | +2.23 | 2.058× | 0.607× | 1.633× |
| `lox/method_call/smoke` (source changed since capture) | 4.34 | 2.25 | +2.09 | 1.932× | 0.607× | 1.671× |
| `lox/method_call/full` (source changed since capture) | 4.34 | 2.25 | +2.09 | 1.930× | 0.603× | 1.628× |
| `lox/properties/smoke` (source changed since capture) | 6.34 | 2.18 | +4.16 | 2.912× | 0.903× | 2.476× |
| `lox/properties/full` (source changed since capture) | 6.33 | 2.25 | +4.08 | 2.809× | 0.889× | 2.427× |
| `lox/string_equality/smoke` (source changed since capture) | 6.33 | 2.72 | +3.61 | 2.326× | 1.483× | 1.878× |
| `lox/string_equality/full` (source changed since capture) | 6.33 | 2.72 | +3.61 | 2.329× | 0.918× | 1.825× |
| `lox/trees/smoke` (source changed since capture) | 8.38 | 4.68 | +3.69 | 1.788× | 1.044× | 2.203× |
| `lox/trees/full` (source changed since capture) | 62.75 | 65.13 | -2.38 | 0.963× | 0.812× | 1.732× |
| `lox/zoo/smoke` (source changed since capture) | 4.34 | 2.13 | +2.21 | 2.037× | 0.629× | 1.697× |
| `lox/zoo/full` (source changed since capture) | 4.33 | 2.12 | +2.21 | 2.046× | 0.573× | 1.653× |
| `lox/zoo_batch/smoke` (source changed since capture) | 4.34 | 2.19 | +2.15 | 1.982× | 0.619× | 1.645× |
| `lox/zoo_batch/full` (source changed since capture) | 4.34 | 2.18 | +2.16 | 1.987× | 0.606× | 1.676× |
| `loc/5000` (source changed since capture) | 4.40 | 1.99 | +2.41 | 2.212× | 0.594× | 1.722× |
| `loc/200000` (source changed since capture) | 4.40 | 2.01 | +2.39 | 2.191× | 0.571× | 1.727× |
| `loc/zig-std` (source changed since capture) | 6.40 | 2.91 | +3.48 | 2.196× | 0.894× | 1.909× |
| `loc/zig-lib` (source changed since capture) | 14.40 | 12.69 | +1.71 | 1.135× | 0.832× | 1.287× |
| `text_walks/lines` (source changed since capture) | 58.51 | 52.03 | +6.48 | 1.125× | — | — |
| `text_walks/split` (source changed since capture) | 58.51 | 52.07 | +6.45 | 1.124× | — | — |
| `text_walks/words` (source changed since capture) | 58.51 | 51.93 | +6.58 | 1.127× | — | — |
