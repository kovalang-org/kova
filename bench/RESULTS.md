# Latest benchmark results

**Date:** 2026-12-10 · **Commit:** `876fc5bb8945cffc2a87d33c9561055e41379747` · **Host:** AMD Ryzen 5 8600G w/ Radeon 760M Graphics (Linux 7.2.13-100.fc43.x86_64, x86_64).

[Full measurement receipt](results/latest.json.gz) · [How to run](README.md)

Medians of 5 runtime and 5 build rounds. Ratios are Kova divided by the indicated lane; lower is better. A dash means the lane has no program for that row or tier.

Lanes: **Kova** is the compiler at the commit above; its runtime rows run programs built with `kova build --release`. **Kova via C** is the same Kova programs compiled to C by Kova's earlier back end and then by Clang `-O2`, captured once ([frozen C reference](README.md#frozen-c-reference), not published, so its figures reproduce only where it is present): runtime rows run the captured executables, and build rows replay the captured Clang steps. **Hand-written C** (Clang `-O2`), **Go** and **Rust** are ports of the same programs to those languages.

† marks a workload whose Kova source was edited after its Kova via C capture: there the Kova via C figures come from the earlier source, and both pass the same output check. The edits are listed under [Edits since the C capture](#edits-since-the-c-capture).

## Runtime CPU time

CPU time is user plus system time. Lox zoo batch CPU is per operation; other times are per input.

| Workload / input | Kova CPU | Kova via C | Go | Rust | Hand-written C (Clang -O2) |
| --- | --- | --- | --- | --- | --- |
| `sort-main` † | 623.77 ms | 1.165× | 0.289× | 1.354× | 1.131× |
| `map-main` † | 373.24 ms | 1.067× | 0.641× | 0.615× | 1.152× |
| `lru-main` | 573.92 ms | 1.306× | 0.528× | 1.334× | 1.502× |
| `trees-main` † | 758.38 ms | 0.753× | 0.376× | 0.799× | 0.909× |
| `json-main` † | 302.19 ms | 0.595× | 0.255× | 0.401× | — |
| `sieve-main` † | 911.31 ms | 0.858× | 0.801× | 0.900× | 0.919× |
| `set-main` † | 286.96 ms | 1.024× | — | — | — |
| `raytrace-main` | 228.69 ms | — | 0.519× | 1.001× | 0.985× |
| `nbody-main` | 305.56 ms | — | 1.049× | 1.667× | 1.129× |
| `spectralnorm-main` | 478.47 ms | — | 0.932× | 0.938× | 0.995× |
| `mandelbrot-main` | 584.99 ms | — | 0.940× | 0.950× | 1.033× |
| `lox/binary_trees/smoke` † | 9.22 ms | 0.771× | 0.688× | 0.715× | — |
| `lox/binary_trees/full` † | 1,554.74 ms | 0.655× | 0.834× | 0.806× | — |
| `lox/equality/smoke` † | 10.71 ms | 0.809× | 0.982× | 0.870× | — |
| `lox/equality/full` † | 2,519.89 ms | 0.794× | 1.243× | 0.870× | — |
| `lox/fib/smoke` † | 9.35 ms | 0.696× | 0.630× | 0.714× | — |
| `lox/fib/full` † | 1,741.71 ms | 0.663× | 0.780× | 0.716× | — |
| `lox/instantiation/smoke` † | 10.40 ms | 0.627× | 0.544× | 0.777× | — |
| `lox/instantiation/full` † | 1,973.83 ms | 0.618× | 0.641× | 0.787× | — |
| `lox/invocation/smoke` † | 10.63 ms | 0.653× | 0.569× | 0.783× | — |
| `lox/invocation/full` † | 1,988.95 ms | 0.630× | 0.682× | 0.778× | — |
| `lox/method_call/smoke` † | 20.30 ms | 0.742× | 0.749× | 0.660× | — |
| `lox/method_call/full` † | 972.54 ms | 0.731× | 0.829× | 0.645× | — |
| `lox/properties/smoke` † | 13.65 ms | 0.693× | 0.603× | 0.645× | — |
| `lox/properties/full` † | 2,563.23 ms | 0.682× | 0.670× | 0.639× | — |
| `lox/string_equality/smoke` † | 157.47 ms | 0.873× | 1.320× | 0.758× | — |
| `lox/string_equality/full` † | 1,967.20 ms | 0.873× | 1.337× | 0.757× | — |
| `lox/trees/smoke` † | 14.16 ms | 0.714× | 0.757× | 0.807× | — |
| `lox/trees/full` † | 2,101.05 ms | 0.726× | 1.417× | 1.020× | — |
| `lox/zoo/smoke` † | 6.29 ms | 0.679× | 0.576× | 0.674× | — |
| `lox/zoo/full` † | 1,835.10 ms | 0.660× | 0.790× | 0.656× | — |
| `lox/zoo_batch/smoke` † | 0.1973 µs/op | 0.673× | 0.763× | 0.675× | — |
| `lox/zoo_batch/full` † | 0.1974 µs/op | 0.672× | 0.789× | 0.683× | — |
| `loc/5000` † | 351.55 ms | 1.352× | 0.954× | 1.292× | — |
| `loc/200000` † | 14,167.15 ms | 1.347× | 0.973× | 1.293× | — |
| `loc/zig-std` † | 157.65 ms | 1.621× | 0.791× | 1.680× | — |
| `loc/zig-lib` † | 1,988.87 ms | 1.627× | 0.829× | 1.327× | — |
| `text_walks/lines` † | 142.36 ms | 0.625× | — | — | — |
| `text_walks/split` † | 249.50 ms | 0.853× | — | — | — |
| `text_walks/words` † | 334.98 ms | 0.819× | — | — | — |

## Build cost

Cold builds start with an empty per-build cache; for Go this includes compiling the standard library packages the program uses. Edit builds rebuild after a one-line change. The dev tier is `kova build`, `go build -gcflags='-N -l'` and `cargo build`; release is `kova build --release`, `go build` and `cargo build --release`. Kova via C builds in release only and replays the captured Clang compile and link steps; the time the earlier back end took to emit the C is not counted. Group peak is the peak memory of the build's whole process group, page cache charged to it included; K is the number of concurrent builds. Rows with no runtime figures are built only; `10k`, `30k`, `100k` are generated Kova packages of that many lines.

| Workload | Tier | Cache | K | Kova CPU (ms) | Kova group peak (MiB) | CPU / Kova via C | CPU / Go | CPU / Rust |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `sort` | dev | cold | 1 | 25.40 | 33.07 | — | 0.003× | 0.132× |
| `sort` | dev | edit | 1 | 18.93 | 26.22 | — | 0.124× | 0.156× |
| `sort` † | release | cold | 1 | 31.19 | 33.62 | 0.116× | 0.004× | 0.140× |
| `sort` † | release | edit | 1 | 24.06 | 26.59 | 0.090× | 0.149× | 0.108× |
| `map` | dev | cold | 1 | 26.31 | 33.36 | — | 0.003× | 0.115× |
| `map` | dev | edit | 1 | 19.60 | 26.59 | — | 0.138× | 0.154× |
| `map` † | release | cold | 1 | 30.07 | 34.25 | 0.100× | 0.004× | 0.131× |
| `map` † | release | edit | 1 | 23.65 | 26.98 | 0.079× | 0.163× | 0.102× |
| `lru` | dev | cold | 1 | 27.98 | 34.23 | — | 0.004× | 0.123× |
| `lru` | dev | edit | 1 | 21.20 | 27.12 | — | 0.148× | 0.167× |
| `lru` | release | cold | 1 | 32.73 | 34.03 | 0.098× | 0.004× | 0.136× |
| `lru` | release | edit | 1 | 26.45 | 28.04 | 0.079× | 0.175× | 0.110× |
| `trees` | dev | cold | 1 | 22.24 | 31.97 | — | 0.003× | 0.166× |
| `trees` | dev | edit | 1 | 15.61 | 25.11 | — | 0.111× | 0.155× |
| `trees` † | release | cold | 1 | 22.33 | 31.50 | 0.116× | 0.003× | 0.203× |
| `trees` † | release | edit | 1 | 16.05 | 24.73 | 0.084× | 0.112× | 0.147× |
| `json` | dev | cold | 1 | 29.57 | 34.86 | — | 0.003× | 0.010× |
| `json` | dev | edit | 1 | 22.20 | 27.80 | — | 0.129× | 0.150× |
| `json` † | release | cold | 1 | 37.59 | 35.74 | 0.075× | 0.004× | 0.008× |
| `json` † | release | edit | 1 | 29.80 | 28.75 | 0.060× | 0.158× | 0.043× |
| `sieve` | dev | cold | 1 | 22.64 | 32.04 | — | 0.003× | 0.153× |
| `sieve` | dev | edit | 1 | 15.91 | 25.18 | — | 0.112× | 0.154× |
| `sieve` † | release | cold | 1 | 23.38 | 31.34 | 0.122× | 0.003× | 0.174× |
| `sieve` † | release | edit | 1 | 16.75 | 24.88 | 0.089× | 0.115× | 0.125× |
| `set` | dev | cold | 1 | 25.71 | 33.14 | — | — | — |
| `set` | dev | edit | 1 | 19.02 | 26.25 | — | — | — |
| `set` † | release | cold | 1 | 28.57 | 33.18 | 0.103× | — | — |
| `set` † | release | edit | 1 | 22.20 | 26.59 | 0.080× | — | — |
| `raytrace` | dev | cold | 1 | 28.81 | 35.01 | — | 0.004× | 0.156× |
| `raytrace` | dev | edit | 1 | 21.33 | 27.68 | — | 0.127× | 0.184× |
| `raytrace` | release | cold | 1 | 32.38 | 34.83 | — | 0.004× | 0.161× |
| `raytrace` | release | edit | 1 | 24.52 | 27.34 | — | 0.128× | 0.122× |
| `nbody` | dev | cold | 1 | 23.73 | 33.30 | — | 0.003× | 0.172× |
| `nbody` | dev | edit | 1 | 16.58 | 25.83 | — | 0.113× | 0.159× |
| `nbody` | release | cold | 1 | 24.65 | 32.29 | — | 0.003× | 0.188× |
| `nbody` | release | edit | 1 | 17.82 | 25.61 | — | 0.118× | 0.135× |
| `spectralnorm` | dev | cold | 1 | 23.11 | 33.00 | — | 0.003× | 0.166× |
| `spectralnorm` | dev | edit | 1 | 15.99 | 25.65 | — | 0.111× | 0.158× |
| `spectralnorm` | release | cold | 1 | 23.96 | 31.98 | — | 0.003× | 0.205× |
| `spectralnorm` | release | edit | 1 | 17.29 | 24.94 | — | 0.117× | 0.148× |
| `mandelbrot` | dev | cold | 1 | 25.05 | 33.90 | — | 0.003× | 0.149× |
| `mandelbrot` | dev | edit | 1 | 17.83 | 26.52 | — | 0.116× | 0.165× |
| `mandelbrot` | release | cold | 1 | 25.89 | 33.42 | — | 0.003× | 0.178× |
| `mandelbrot` | release | edit | 1 | 19.19 | 26.07 | — | 0.121× | 0.134× |
| `lox` | dev | cold | 1 | 51.16 | 44.21 | — | 0.006× | 0.081× |
| `lox` | dev | edit | 1 | 42.35 | 36.21 | — | 0.190× | 0.248× |
| `lox` † | release | cold | 1 | 73.92 | 45.96 | 0.055× | 0.009× | 0.060× |
| `lox` † | release | edit | 1 | 65.95 | 39.58 | 0.049× | 0.249× | 0.054× |
| `loc` | dev | cold | 1 | 42.20 | 41.00 | — | 0.005× | 0.066× |
| `loc` | dev | edit | 1 | 33.96 | 33.02 | — | 0.163× | 0.209× |
| `loc` † | release | cold | 1 | 59.39 | 42.69 | 0.046× | 0.007× | 0.045× |
| `loc` † | release | edit | 1 | 51.85 | 35.33 | 0.040× | 0.229× | 0.039× |
| `text_walks` | dev | cold | 1 | 24.33 | 33.50 | — | — | — |
| `text_walks` | dev | edit | 1 | 17.18 | 26.18 | — | — | — |
| `text_walks` † | release | cold | 1 | 26.21 | 33.35 | 0.053× | — | — |
| `text_walks` † | release | edit | 1 | 19.08 | 25.68 | 0.039× | — | — |
| `10k` | dev | cold | 1 | 114.43 | 71.07 | — | — | — |
| `10k` | dev | edit | 1 | 100.88 | 62.96 | — | — | — |
| `10k` | release | cold | 1 | 224.00 | 69.79 | — | — | — |
| `10k` | release | edit | 1 | 211.43 | 63.49 | — | — | — |
| `30k` | dev | cold | 1 | 288.57 | 143.69 | — | — | — |
| `30k` | dev | edit | 1 | 266.88 | 134.47 | — | — | — |
| `30k` | release | cold | 1 | 610.32 | 142.88 | — | — | — |
| `30k` | release | edit | 1 | 592.58 | 134.09 | — | — | — |
| `100k` | dev | cold | 1 | 905.78 | 397.18 | — | — | — |
| `100k` | dev | edit | 1 | 847.36 | 388.13 | — | — | — |
| `100k` | release | cold | 1 | 2,141.21 | 389.94 | — | — | — |
| `100k` | release | edit | 1 | 1,940.75 | 377.83 | — | — | — |
| `llm_server` | dev | cold | 1 | 159.17 | 85.03 | — | 0.008× | — |
| `llm_server` | dev | edit | 1 | 144.36 | 73.12 | — | 0.340× | — |
| `llm_server` † | release | cold | 1 | 287.97 | 84.17 | 0.026× | 0.014× | — |
| `llm_server` † | release | edit | 1 | 272.83 | 80.36 | 0.046× | 0.627× | — |
| `http_tls` | dev | cold | 1 | 108.06 | 65.96 | — | — | — |
| `http_tls` | dev | edit | 1 | 94.36 | 54.61 | — | — | — |
| `http_tls` | release | cold | 1 | 185.66 | 65.63 | — | — | — |
| `http_tls` | release | edit | 1 | 172.28 | 62.46 | — | — | — |

## Runtime peak memory

Peak RSS is per run, not per operation.

| Workload / input | Kova (MiB) | Kova via C (MiB) | Δ vs Kova via C (MiB) | RSS / Kova via C | RSS / Go | RSS / Rust |
| --- | --- | --- | --- | --- | --- | --- |
| `sort-main` † | 126.15 | 115.92 | +10.23 | 1.088× | 0.544× | 1.082× |
| `map-main` † | 85.99 | 71.27 | +14.72 | 1.207× | 0.783× | 0.727× |
| `lru-main` | 11.47 | 9.77 | +1.70 | 1.174× | 0.441× | 0.885× |
| `trees-main` † | 34.17 | 33.36 | +0.81 | 1.024× | 0.737× | 1.004× |
| `json-main` † | 176.14 | 190.91 | -14.77 | 0.923× | 0.537× | 0.340× |
| `sieve-main` † | 48.17 | 49.14 | -0.97 | 0.980× | 0.491× | 0.970× |
| `set-main` † | 41.43 | 40.64 | +0.79 | 1.019× | — | — |
| `raytrace-main` | 2.19 | — | — | — | 1.077× | 0.998× |
| `nbody-main` | 2.19 | — | — | — | 1.087× | 1.051× |
| `spectralnorm-main` | 2.25 | — | — | — | 1.118× | 1.034× |
| `mandelbrot-main` | 2.18 | — | — | — | 0.701× | 1.020× |
| `lox/binary_trees/smoke` † | 6.37 | 2.43 | +3.94 | 2.618× | 0.908× | 2.327× |
| `lox/binary_trees/full` † | 15.42 | 13.75 | +1.67 | 1.121× | 0.969× | 1.474× |
| `lox/equality/smoke` † | 6.33 | 2.20 | +4.12 | 2.872× | 1.625× | 2.516× |
| `lox/equality/full` † | 6.33 | 2.24 | +4.09 | 2.827× | 0.891× | 2.508× |
| `lox/fib/smoke` † | 4.38 | 2.31 | +2.07 | 1.894× | 0.624× | 1.719× |
| `lox/fib/full` † | 4.40 | 2.24 | +2.16 | 1.963× | 0.620× | 1.690× |
| `lox/instantiation/smoke` † | 6.33 | 2.21 | +4.11 | 2.857× | 0.902× | 2.543× |
| `lox/instantiation/full` † | 6.33 | 2.16 | +4.17 | 2.929× | 0.902× | 2.539× |
| `lox/invocation/smoke` † | 6.33 | 2.09 | +4.24 | 3.028× | 0.902× | 2.407× |
| `lox/invocation/full` † | 6.33 | 2.11 | +4.21 | 2.994× | 0.888× | 2.418× |
| `lox/method_call/smoke` † | 6.33 | 2.25 | +4.08 | 2.809× | 0.886× | 2.401× |
| `lox/method_call/full` † | 6.33 | 2.18 | +4.15 | 2.900× | 0.886× | 2.430× |
| `lox/properties/smoke` † | 6.33 | 2.17 | +4.16 | 2.919× | 0.902× | 2.436× |
| `lox/properties/full` † | 6.33 | 2.24 | +4.09 | 2.822× | 0.888× | 2.414× |
| `lox/string_equality/smoke` † | 6.32 | 2.74 | +3.58 | 2.306× | 1.481× | 1.825× |
| `lox/string_equality/full` † | 6.33 | 2.72 | +3.61 | 2.328× | 0.918× | 1.877× |
| `lox/trees/smoke` † | 8.37 | 4.63 | +3.74 | 1.808× | 1.044× | 2.200× |
| `lox/trees/full` † | 57.63 | 65.06 | -7.43 | 0.886× | 0.756× | 1.587× |
| `lox/zoo/smoke` † | 6.33 | 2.12 | +4.20 | 2.978× | 0.918× | 2.432× |
| `lox/zoo/full` † | 6.33 | 2.13 | +4.20 | 2.974× | 0.891× | 2.464× |
| `lox/zoo_batch/smoke` † | 6.33 | 2.13 | +4.20 | 2.974× | 0.902× | 2.430× |
| `lox/zoo_batch/full` † | 6.34 | 2.12 | +4.22 | 2.993× | 0.886× | 2.417× |
| `loc/5000` † | 4.35 | 1.88 | +2.46 | 2.309× | 0.578× | 1.702× |
| `loc/200000` † | 4.35 | 2.06 | +2.29 | 2.108× | 0.564× | 1.702× |
| `loc/zig-std` † | 6.35 | 3.03 | +3.32 | 2.094× | 0.815× | 1.923× |
| `loc/zig-lib` † | 14.35 | 12.64 | +1.71 | 1.135× | 0.816× | 1.275× |
| `text_walks/lines` † | 58.51 | 52.03 | +6.48 | 1.125× | — | — |
| `text_walks/split` † | 58.51 | 52.05 | +6.46 | 1.124× | — | — |
| `text_walks/words` † | 58.51 | 52.05 | +6.46 | 1.124× | — | — |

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
