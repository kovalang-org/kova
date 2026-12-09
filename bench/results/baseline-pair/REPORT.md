# Baseline pair

2026-12-10 02:02 +0800. Base `4f6f273d7` (ReleaseFast, Zig 0.17.1) and new `876fc5bb8` (ReleaseFast, Zig 0.17.1), each building its own revision's sources. 5 pairs per row on CPU 5, one measure-quiet session; the order alternates per pair. CPU is user plus system; compile RSS is the largest process RSS, runtime RSS the program's peak RSS. Δ is the median of per-pair new/base − 1. Verdict: ok ≤ +5%, over above; close: within 2 points of +5% on either side. Bar: no row over +5% and no median increase across rows.

Baseline parity: candidate release builds use `KOVA_INTERNAL_OPT=baseline`; `KOVA_INTERNAL_OPT` is unset for the frozen base and candidate dev builds.

Load average (1 min): 0.97 at start, 1.06 at end, 1.0–1.1 across chunks.

## Host memory

Free 2 MiB blocks (order 9 and up) per zone at the start: DMA 5, DMA32 1,026, Normal 2,534; at the end: DMA 5, DMA32 1,026, Normal 2,672. Host-wide during 76 timing chunks: 0 compaction stalls (0 failed), 0 huge page fallbacks, 5,682 huge page faults granted.

## Summary

| Stat | Tier | Cache | Rows | Over | Close | Median Δ across rows | Bar |
| --- | --- | --- | --- | --- | --- | --- | --- |
| compile CPU | dev | cold | 15 | 0 | 1 | -0.4% | met |
| compile CPU | dev | edit | 15 | 0 | 1 | -22.3% | met |
| compile CPU | release | cold | 15 | 0 | 0 | -12.9% | met |
| compile CPU | release | edit | 15 | 0 | 0 | -27.3% | met |
| compile RSS | dev | cold | 15 | 0 | 0 | -9.9% | met |
| compile RSS | dev | edit | 15 | 0 | 0 | -32.6% | met |
| compile RSS | release | cold | 15 | 0 | 0 | -12.8% | met |
| compile RSS | release | edit | 15 | 0 | 0 | -33.8% | met |
| runtime CPU | dev | — | 23 | 0 | 0 | -31.3% | met |
| runtime CPU | release | — | 23 | 0 | 0 | -39.5% | met |
| runtime RSS | dev | — | 23 | 7 | 0 | +0.0% | not met |
| runtime RSS | release | — | 23 | 7 | 0 | -0.0% | not met |

## Rows

| Stat | Tier | Cache | Row | Pairs | Base median | New median | Median Δ | Δ range | Verdict |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| compile CPU | dev | cold | 10k | 5 | 112.0 ms | 112.4 ms | +0.5% | -1.4% … +1.1% | ok |
| compile CPU | dev | cold | 30k | 5 | 288.1 ms | 291.4 ms | +1.7% | -0.2% … +2.2% | ok |
| compile CPU | dev | cold | 100k | 5 | 912.0 ms | 911.6 ms | -0.9% | -1.4% … +1.7% | ok |
| compile CPU | dev | cold | sort | 5 | 25.6 ms | 25.3 ms | -1.7% | -11.8% … +1.0% | ok |
| compile CPU | dev | cold | map | 5 | 27.0 ms | 26.1 ms | -1.7% | -5.4% … -0.9% | ok |
| compile CPU | dev | cold | lru | 5 | 28.4 ms | 28.3 ms | -0.4% | -3.8% … +5.5% | ok |
| compile CPU | dev | cold | trees | 5 | 23.1 ms | 22.3 ms | -3.3% | -3.7% … +7.4% | ok |
| compile CPU | dev | cold | sieve | 5 | 23.2 ms | 22.7 ms | -2.2% | -4.3% … -0.7% | ok |
| compile CPU | dev | cold | set | 5 | 25.7 ms | 25.6 ms | +0.2% | -2.7% … +1.0% | ok |
| compile CPU | dev | cold | raytrace | 5 | 27.8 ms | 28.2 ms | +3.7% | -0.2% … +4.9% | ok, close |
| compile CPU | dev | cold | nbody | 5 | 23.9 ms | 23.6 ms | -0.9% | -2.0% … +0.8% | ok |
| compile CPU | dev | cold | spectralnorm | 5 | 23.3 ms | 23.1 ms | -0.7% | -2.0% … +0.2% | ok |
| compile CPU | dev | cold | mandelbrot | 5 | 24.8 ms | 25.2 ms | +1.3% | -4.5% … +2.3% | ok |
| compile CPU | dev | cold | lox | 5 | 49.7 ms | 50.3 ms | +2.4% | +1.1% … +3.6% | ok |
| compile CPU | dev | cold | http_tls | 5 | 106.3 ms | 108.2 ms | +1.7% | +1.5% … +2.7% | ok |
| compile CPU | dev | edit | 10k | 5 | 101.9 ms | 102.8 ms | +0.6% | -2.2% … +2.9% | ok |
| compile CPU | dev | edit | 30k | 5 | 258.9 ms | 266.1 ms | +2.7% | -2.1% … +5.1% | ok |
| compile CPU | dev | edit | 100k | 5 | 815.6 ms | 854.7 ms | +4.5% | +3.2% … +6.0% | ok, close |
| compile CPU | dev | edit | sort | 5 | 24.5 ms | 19.0 ms | -22.3% | -29.5% … -21.4% | ok |
| compile CPU | dev | edit | map | 5 | 25.7 ms | 19.8 ms | -23.1% | -31.5% … -20.7% | ok |
| compile CPU | dev | edit | lru | 5 | 27.0 ms | 21.3 ms | -21.3% | -23.3% … -10.8% | ok |
| compile CPU | dev | edit | trees | 5 | 21.8 ms | 15.6 ms | -28.1% | -40.2% … -28.1% | ok |
| compile CPU | dev | edit | sieve | 5 | 22.0 ms | 15.9 ms | -27.1% | -28.6% … -27.1% | ok |
| compile CPU | dev | edit | set | 5 | 24.6 ms | 18.9 ms | -22.7% | -23.1% … -22.3% | ok |
| compile CPU | dev | edit | raytrace | 5 | 25.8 ms | 21.1 ms | -18.2% | -18.8% … -9.2% | ok |
| compile CPU | dev | edit | nbody | 5 | 22.7 ms | 16.7 ms | -26.8% | -36.0% … -24.7% | ok |
| compile CPU | dev | edit | spectralnorm | 5 | 22.0 ms | 16.0 ms | -27.3% | -36.5% … -26.5% | ok |
| compile CPU | dev | edit | mandelbrot | 5 | 23.6 ms | 17.7 ms | -24.9% | -25.4% … -10.7% | ok |
| compile CPU | dev | edit | lox | 5 | 46.2 ms | 42.3 ms | -8.5% | -9.0% … -8.1% | ok |
| compile CPU | dev | edit | http_tls | 5 | 101.2 ms | 94.2 ms | -7.2% | -7.4% … -5.6% | ok |
| compile CPU | release | cold | 10k | 5 | 385.1 ms | 227.6 ms | -40.9% | -41.3% … -40.6% | ok |
| compile CPU | release | cold | 30k | 5 | 1,102.8 ms | 625.9 ms | -43.3% | -43.7% … -42.6% | ok |
| compile CPU | release | cold | 100k | 5 | 3,599.6 ms | 2,314.1 ms | -35.7% | -36.1% … -35.4% | ok |
| compile CPU | release | cold | sort | 5 | 30.4 ms | 31.0 ms | +2.2% | +0.5% … +5.7% | ok |
| compile CPU | release | cold | map | 5 | 35.9 ms | 30.7 ms | -14.7% | -17.9% … -13.7% | ok |
| compile CPU | release | cold | lru | 5 | 38.7 ms | 33.6 ms | -12.9% | -13.1% … -11.7% | ok |
| compile CPU | release | cold | trees | 5 | 23.6 ms | 22.8 ms | -4.2% | -6.2% … -0.7% | ok |
| compile CPU | release | cold | sieve | 5 | 24.7 ms | 23.1 ms | -4.8% | -8.9% … -4.3% | ok |
| compile CPU | release | cold | set | 5 | 32.6 ms | 29.1 ms | -10.4% | -15.8% … -9.7% | ok |
| compile CPU | release | cold | raytrace | 5 | 37.6 ms | 32.5 ms | -13.3% | -15.3% … -5.7% | ok |
| compile CPU | release | cold | nbody | 5 | 26.5 ms | 24.9 ms | -6.7% | -7.2% … -5.4% | ok |
| compile CPU | release | cold | spectralnorm | 5 | 25.0 ms | 23.9 ms | -5.8% | -13.5% … -3.5% | ok |
| compile CPU | release | cold | mandelbrot | 5 | 27.5 ms | 26.4 ms | -4.2% | -12.4% … -1.2% | ok |
| compile CPU | release | cold | lox | 5 | 95.5 ms | 74.1 ms | -22.8% | -23.5% … -22.0% | ok |
| compile CPU | release | cold | http_tls | 5 | 228.6 ms | 193.0 ms | -15.3% | -17.5% … -14.2% | ok |
| compile CPU | release | edit | 10k | 5 | 376.6 ms | 216.5 ms | -42.3% | -43.0% … -38.1% | ok |
| compile CPU | release | edit | 30k | 5 | 1,066.9 ms | 610.6 ms | -43.0% | -43.6% … -42.6% | ok |
| compile CPU | release | edit | 100k | 5 | 3,504.0 ms | 2,346.8 ms | -32.8% | -33.5% … -32.3% | ok |
| compile CPU | release | edit | sort | 5 | 29.0 ms | 24.5 ms | -15.8% | -16.7% … -10.5% | ok |
| compile CPU | release | edit | map | 5 | 34.5 ms | 24.2 ms | -29.9% | -37.6% … -29.8% | ok |
| compile CPU | release | edit | lru | 5 | 37.2 ms | 27.1 ms | -27.3% | -27.6% … -24.6% | ok |
| compile CPU | release | edit | trees | 5 | 22.2 ms | 16.1 ms | -27.3% | -29.5% … -25.4% | ok |
| compile CPU | release | edit | sieve | 5 | 23.2 ms | 16.9 ms | -26.9% | -34.8% … -25.7% | ok |
| compile CPU | release | edit | set | 5 | 31.4 ms | 23.1 ms | -25.7% | -32.2% … -24.8% | ok |
| compile CPU | release | edit | raytrace | 5 | 36.0 ms | 24.9 ms | -31.3% | -31.6% … -30.5% | ok |
| compile CPU | release | edit | nbody | 5 | 25.0 ms | 18.1 ms | -27.7% | -28.8% … -27.3% | ok |
| compile CPU | release | edit | spectralnorm | 5 | 23.6 ms | 17.2 ms | -26.9% | -30.9% … -25.2% | ok |
| compile CPU | release | edit | mandelbrot | 5 | 26.1 ms | 19.3 ms | -25.8% | -26.2% … -25.2% | ok |
| compile CPU | release | edit | lox | 5 | 93.2 ms | 65.5 ms | -29.6% | -31.2% … -28.9% | ok |
| compile CPU | release | edit | http_tls | 5 | 224.3 ms | 177.8 ms | -20.4% | -22.1% … -19.8% | ok |
| compile RSS | dev | cold | 10k | 5 | 86.5 MiB | 78.7 MiB | -9.0% | -9.1% … -8.9% | ok |
| compile RSS | dev | cold | 30k | 5 | 165.4 MiB | 148.7 MiB | -10.1% | -10.1% … -10.1% | ok |
| compile RSS | dev | cold | 100k | 5 | 446.6 MiB | 392.8 MiB | -12.0% | -12.1% … -12.0% | ok |
| compile RSS | dev | cold | sort | 5 | 46.4 MiB | 41.9 MiB | -9.7% | -9.9% … -9.5% | ok |
| compile RSS | dev | cold | map | 5 | 47.7 MiB | 42.5 MiB | -11.0% | -11.1% … -10.8% | ok |
| compile RSS | dev | cold | lru | 5 | 48.1 MiB | 43.3 MiB | -9.9% | -10.3% … -9.6% | ok |
| compile RSS | dev | cold | trees | 5 | 45.5 MiB | 40.6 MiB | -10.7% | -11.0% … -10.6% | ok |
| compile RSS | dev | cold | sieve | 5 | 45.5 MiB | 40.8 MiB | -10.4% | -10.6% … -10.2% | ok |
| compile RSS | dev | cold | set | 5 | 46.9 MiB | 42.2 MiB | -10.1% | -10.1% … -9.9% | ok |
| compile RSS | dev | cold | raytrace | 5 | 48.1 MiB | 43.8 MiB | -9.0% | -9.1% … -8.8% | ok |
| compile RSS | dev | cold | nbody | 5 | 46.2 MiB | 41.6 MiB | -9.9% | -10.1% … -9.6% | ok |
| compile RSS | dev | cold | spectralnorm | 5 | 45.9 MiB | 41.6 MiB | -9.3% | -9.6% … -9.0% | ok |
| compile RSS | dev | cold | mandelbrot | 5 | 47.1 MiB | 42.6 MiB | -9.6% | -9.9% … -9.2% | ok |
| compile RSS | dev | cold | lox | 5 | 58.1 MiB | 52.8 MiB | -8.9% | -9.0% … -8.8% | ok |
| compile RSS | dev | cold | http_tls | 5 | 82.8 MiB | 76.3 MiB | -7.9% | -8.1% … -7.7% | ok |
| compile RSS | dev | edit | 10k | 5 | 85.5 MiB | 66.6 MiB | -22.1% | -22.2% … -22.0% | ok |
| compile RSS | dev | edit | 30k | 5 | 164.3 MiB | 136.2 MiB | -17.1% | -17.3% … -17.1% | ok |
| compile RSS | dev | edit | 100k | 5 | 445.6 MiB | 382.9 MiB | -14.0% | -14.1% … -14.0% | ok |
| compile RSS | dev | edit | sort | 5 | 45.6 MiB | 30.5 MiB | -33.0% | -33.2% … -32.9% | ok |
| compile RSS | dev | edit | map | 5 | 46.7 MiB | 31.1 MiB | -33.4% | -33.5% … -33.0% | ok |
| compile RSS | dev | edit | lru | 5 | 47.1 MiB | 31.8 MiB | -32.6% | -32.8% … -32.5% | ok |
| compile RSS | dev | edit | trees | 5 | 44.4 MiB | 29.3 MiB | -34.0% | -34.1% … -34.0% | ok |
| compile RSS | dev | edit | sieve | 5 | 44.4 MiB | 29.4 MiB | -33.9% | -34.1% … -33.6% | ok |
| compile RSS | dev | edit | set | 5 | 45.8 MiB | 30.9 MiB | -32.5% | -32.7% … -32.3% | ok |
| compile RSS | dev | edit | raytrace | 5 | 47.0 MiB | 32.0 MiB | -31.9% | -32.2% … -31.9% | ok |
| compile RSS | dev | edit | nbody | 5 | 45.2 MiB | 29.7 MiB | -34.3% | -34.5% … -34.0% | ok |
| compile RSS | dev | edit | spectralnorm | 5 | 44.8 MiB | 29.7 MiB | -33.8% | -34.0% … -33.4% | ok |
| compile RSS | dev | edit | mandelbrot | 5 | 46.1 MiB | 30.7 MiB | -33.5% | -33.7% … -33.3% | ok |
| compile RSS | dev | edit | lox | 5 | 57.2 MiB | 40.7 MiB | -29.0% | -29.3% … -28.7% | ok |
| compile RSS | dev | edit | http_tls | 5 | 82.1 MiB | 60.7 MiB | -26.1% | -26.3% … -26.0% | ok |
| compile RSS | release | cold | 10k | 5 | 94.5 MiB | 79.4 MiB | -16.1% | -16.1% … -15.9% | ok |
| compile RSS | release | cold | 30k | 5 | 182.6 MiB | 149.0 MiB | -18.4% | -18.5% … -18.3% | ok |
| compile RSS | release | cold | 100k | 5 | 496.5 MiB | 387.5 MiB | -21.9% | -22.0% … -21.9% | ok |
| compile RSS | release | cold | sort | 5 | 47.9 MiB | 42.4 MiB | -11.6% | -12.0% … -11.3% | ok |
| compile RSS | release | cold | map | 5 | 49.3 MiB | 43.0 MiB | -12.8% | -13.1% … -12.7% | ok |
| compile RSS | release | cold | lru | 5 | 50.9 MiB | 43.5 MiB | -14.5% | -14.7% … -14.4% | ok |
| compile RSS | release | cold | trees | 5 | 46.0 MiB | 40.5 MiB | -11.9% | -12.1% … -11.8% | ok |
| compile RSS | release | cold | sieve | 5 | 46.8 MiB | 40.5 MiB | -13.5% | -13.6% … -13.2% | ok |
| compile RSS | release | cold | set | 5 | 48.8 MiB | 42.8 MiB | -12.3% | -12.7% … -12.1% | ok |
| compile RSS | release | cold | raytrace | 5 | 50.4 MiB | 44.2 MiB | -12.2% | -12.6% … -11.9% | ok |
| compile RSS | release | cold | nbody | 5 | 46.6 MiB | 41.2 MiB | -11.7% | -12.0% … -11.3% | ok |
| compile RSS | release | cold | spectralnorm | 5 | 46.1 MiB | 41.0 MiB | -11.0% | -11.3% … -10.8% | ok |
| compile RSS | release | cold | mandelbrot | 5 | 47.7 MiB | 42.5 MiB | -10.8% | -11.1% … -10.4% | ok |
| compile RSS | release | cold | lox | 5 | 65.7 MiB | 55.5 MiB | -15.5% | -15.6% … -15.4% | ok |
| compile RSS | release | cold | http_tls | 5 | 94.3 MiB | 79.4 MiB | -15.7% | -15.9% … -15.5% | ok |
| compile RSS | release | edit | 10k | 5 | 93.5 MiB | 67.7 MiB | -27.5% | -27.7% … -27.4% | ok |
| compile RSS | release | edit | 30k | 5 | 181.6 MiB | 137.4 MiB | -24.3% | -24.4% … -24.3% | ok |
| compile RSS | release | edit | 100k | 5 | 495.5 MiB | 374.4 MiB | -24.4% | -24.5% … -24.4% | ok |
| compile RSS | release | edit | sort | 5 | 47.0 MiB | 31.2 MiB | -33.5% | -33.7% … -33.3% | ok |
| compile RSS | release | edit | map | 5 | 48.3 MiB | 32.0 MiB | -33.8% | -34.0% … -33.3% | ok |
| compile RSS | release | edit | lru | 5 | 49.8 MiB | 33.1 MiB | -33.6% | -33.9% … -33.5% | ok |
| compile RSS | release | edit | trees | 5 | 44.9 MiB | 29.3 MiB | -34.8% | -35.0% … -34.7% | ok |
| compile RSS | release | edit | sieve | 5 | 46.0 MiB | 29.3 MiB | -36.3% | -36.4% … -36.0% | ok |
| compile RSS | release | edit | set | 5 | 47.9 MiB | 31.5 MiB | -34.3% | -34.5% … -34.2% | ok |
| compile RSS | release | edit | raytrace | 5 | 49.3 MiB | 31.5 MiB | -36.2% | -36.3% … -36.0% | ok |
| compile RSS | release | edit | nbody | 5 | 45.5 MiB | 30.1 MiB | -33.9% | -34.1% … -33.8% | ok |
| compile RSS | release | edit | spectralnorm | 5 | 45.2 MiB | 29.8 MiB | -34.0% | -34.2% … -33.6% | ok |
| compile RSS | release | edit | mandelbrot | 5 | 46.6 MiB | 30.8 MiB | -34.0% | -34.2% … -33.7% | ok |
| compile RSS | release | edit | lox | 5 | 64.9 MiB | 44.7 MiB | -31.0% | -31.2% … -30.8% | ok |
| compile RSS | release | edit | http_tls | 5 | 94.6 MiB | 70.0 MiB | -26.0% | -26.2% … -25.9% | ok |
| runtime CPU | dev | — | sort-main | 5 | 3,880.6 ms | 2,875.0 ms | -25.9% | -26.0% … -25.7% | ok |
| runtime CPU | dev | — | map-main | 5 | 1,476.3 ms | 1,263.1 ms | -14.2% | -15.0% … -14.0% | ok |
| runtime CPU | dev | — | lru-main | 5 | 2,255.7 ms | 1,888.8 ms | -16.2% | -16.4% … -15.8% | ok |
| runtime CPU | dev | — | trees-main | 5 | 2,724.3 ms | 1,355.7 ms | -50.4% | -51.5% … -48.7% | ok |
| runtime CPU | dev | — | sieve-main | 5 | 3,094.3 ms | 1,753.7 ms | -43.2% | -43.5% … -43.1% | ok |
| runtime CPU | dev | — | set-main | 5 | 1,292.0 ms | 1,111.2 ms | -14.1% | -14.5% … -13.6% | ok |
| runtime CPU | dev | — | raytrace-main | 5 | 5,899.8 ms | 4,517.8 ms | -23.6% | -24.7% … -21.1% | ok |
| runtime CPU | dev | — | nbody-main | 5 | 5,896.7 ms | 4,717.3 ms | -19.9% | -20.1% … -19.9% | ok |
| runtime CPU | dev | — | spectralnorm-main | 5 | 5,178.0 ms | 2,187.0 ms | -57.8% | -57.8% … -57.7% | ok |
| runtime CPU | dev | — | mandelbrot-main | 5 | 2,178.1 ms | 992.8 ms | -54.4% | -54.4% … -54.3% | ok |
| runtime CPU | dev | — | lox/binary_trees/smoke | 5 | 61.4 ms | 42.3 ms | -31.3% | -32.7% … -31.1% | ok |
| runtime CPU | dev | — | lox/equality/smoke | 5 | 58.5 ms | 42.2 ms | -27.8% | -28.9% … -26.8% | ok |
| runtime CPU | dev | — | lox/fib/smoke | 5 | 79.1 ms | 49.0 ms | -38.3% | -38.5% … -37.8% | ok |
| runtime CPU | dev | — | lox/instantiation/smoke | 5 | 118.1 ms | 71.9 ms | -39.2% | -44.9% … -36.4% | ok |
| runtime CPU | dev | — | lox/invocation/smoke | 5 | 107.4 ms | 65.7 ms | -38.9% | -40.3% … -37.5% | ok |
| runtime CPU | dev | — | lox/method_call/smoke | 5 | 181.4 ms | 124.5 ms | -31.3% | -31.9% … -30.6% | ok |
| runtime CPU | dev | — | lox/properties/smoke | 5 | 124.9 ms | 81.0 ms | -35.2% | -36.0% … -29.6% | ok |
| runtime CPU | dev | — | lox/string_equality/smoke | 5 | 1,052.0 ms | 886.2 ms | -15.8% | -16.1% … -15.6% | ok |
| runtime CPU | dev | — | lox/trees/smoke | 5 | 102.7 ms | 69.5 ms | -32.4% | -33.1% … -31.3% | ok |
| runtime CPU | dev | — | lox/zoo/smoke | 5 | 54.6 ms | 36.4 ms | -33.9% | -34.8% … -33.2% | ok |
| runtime CPU | dev | — | lox/zoo_batch/smoke | 5 | 103.1 ms | 106.8 ms | +2.9% | -2.6% … +4.4% | ok |
| runtime CPU | dev | — | build_scale/10k | 5 | 1.6 ms | 1.3 ms | -19.3% | -19.9% … -18.3% | ok |
| runtime CPU | dev | — | build_scale/100k | 5 | 12.7 ms | 9.2 ms | -27.3% | -28.9% … -27.1% | ok |
| runtime CPU | release | — | sort-main | 5 | 861.9 ms | 621.0 ms | -27.9% | -28.0% … -27.7% | ok |
| runtime CPU | release | — | map-main | 5 | 595.9 ms | 361.6 ms | -39.5% | -39.6% … -37.0% | ok |
| runtime CPU | release | — | lru-main | 5 | 656.7 ms | 572.2 ms | -13.0% | -13.9% … -11.3% | ok |
| runtime CPU | release | — | trees-main | 5 | 1,230.5 ms | 760.9 ms | -38.6% | -40.9% … -28.1% | ok |
| runtime CPU | release | — | sieve-main | 5 | 1,344.1 ms | 1,119.6 ms | -16.7% | -17.1% … -16.2% | ok |
| runtime CPU | release | — | set-main | 5 | 423.0 ms | 291.8 ms | -31.1% | -31.9% … -28.6% | ok |
| runtime CPU | release | — | raytrace-main | 5 | 2,070.3 ms | 1,277.5 ms | -38.3% | -41.6% … -29.4% | ok |
| runtime CPU | release | — | nbody-main | 5 | 1,260.3 ms | 302.3 ms | -76.1% | -76.1% … -76.0% | ok |
| runtime CPU | release | — | spectralnorm-main | 5 | 2,689.4 ms | 482.9 ms | -82.0% | -82.2% … -81.5% | ok |
| runtime CPU | release | — | mandelbrot-main | 5 | 798.0 ms | 512.9 ms | -35.7% | -35.9% … -35.6% | ok |
| runtime CPU | release | — | lox/binary_trees/smoke | 5 | 17.8 ms | 10.0 ms | -43.9% | -44.7% … -43.0% | ok |
| runtime CPU | release | — | lox/equality/smoke | 5 | 25.8 ms | 16.7 ms | -35.4% | -39.9% … -33.8% | ok |
| runtime CPU | release | — | lox/fib/smoke | 5 | 22.7 ms | 13.1 ms | -42.3% | -42.4% … -41.3% | ok |
| runtime CPU | release | — | lox/instantiation/smoke | 5 | 25.7 ms | 12.2 ms | -52.5% | -52.6% … -50.7% | ok |
| runtime CPU | release | — | lox/invocation/smoke | 5 | 25.8 ms | 12.6 ms | -51.1% | -51.7% … -50.7% | ok |
| runtime CPU | release | — | lox/method_call/smoke | 5 | 49.7 ms | 26.0 ms | -47.6% | -48.2% … -47.1% | ok |
| runtime CPU | release | — | lox/properties/smoke | 5 | 32.8 ms | 16.3 ms | -50.7% | -51.6% … -47.1% | ok |
| runtime CPU | release | — | lox/string_equality/smoke | 5 | 397.2 ms | 265.3 ms | -33.1% | -33.3% … -32.6% | ok |
| runtime CPU | release | — | lox/trees/smoke | 5 | 32.3 ms | 16.9 ms | -47.5% | -49.0% … -47.3% | ok |
| runtime CPU | release | — | lox/zoo/smoke | 5 | 14.5 ms | 7.7 ms | -46.7% | -49.9% … -44.7% | ok |
| runtime CPU | release | — | lox/zoo_batch/smoke | 5 | 102.3 ms | 101.1 ms | -0.9% | -2.5% … +0.2% | ok |
| runtime CPU | release | — | build_scale/10k | 5 | 0.9 ms | 0.7 ms | -31.3% | -32.3% … -22.7% | ok |
| runtime CPU | release | — | build_scale/100k | 5 | 6.9 ms | 3.5 ms | -48.4% | -48.5% … -48.4% | ok |
| runtime RSS | dev | — | sort-main | 5 | 126.0 MiB | 126.1 MiB | +0.1% | -0.0% … +6.3% | ok |
| runtime RSS | dev | — | map-main | 5 | 83.8 MiB | 74.1 MiB | -11.7% | -11.7% … -6.7% | ok |
| runtime RSS | dev | — | lru-main | 5 | 12.2 MiB | 11.5 MiB | -5.8% | -5.8% … -5.8% | ok |
| runtime RSS | dev | — | trees-main | 5 | 34.2 MiB | 34.2 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | dev | — | sieve-main | 5 | 48.2 MiB | 48.2 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | dev | — | set-main | 5 | 48.2 MiB | 41.4 MiB | -14.0% | -14.0% … -12.7% | ok |
| runtime RSS | dev | — | raytrace-main | 5 | 2.2 MiB | 2.2 MiB | +1.1% | +0.9% … +1.2% | ok |
| runtime RSS | dev | — | nbody-main | 5 | 2.2 MiB | 2.2 MiB | +0.5% | +0.4% … +0.5% | ok |
| runtime RSS | dev | — | spectralnorm-main | 5 | 2.2 MiB | 2.3 MiB | +0.5% | +0.3% … +0.7% | ok |
| runtime RSS | dev | — | mandelbrot-main | 5 | 2.2 MiB | 2.2 MiB | +0.0% | +0.0% … +0.2% | ok |
| runtime RSS | dev | — | lox/binary_trees/smoke | 5 | 4.8 MiB | 6.6 MiB | +38.7% | +38.6% … +38.7% | over |
| runtime RSS | dev | — | lox/equality/smoke | 5 | 4.6 MiB | 6.5 MiB | +39.6% | +39.6% … +39.7% | over |
| runtime RSS | dev | — | lox/fib/smoke | 5 | 4.8 MiB | 4.6 MiB | -3.4% | -3.5% … -3.4% | ok |
| runtime RSS | dev | — | lox/instantiation/smoke | 5 | 4.6 MiB | 6.5 MiB | +39.6% | +39.5% … +39.7% | over |
| runtime RSS | dev | — | lox/invocation/smoke | 5 | 4.6 MiB | 6.5 MiB | +39.7% | +39.7% … +39.8% | over |
| runtime RSS | dev | — | lox/method_call/smoke | 5 | 4.6 MiB | 6.5 MiB | +40.2% | +40.0% … +40.2% | over |
| runtime RSS | dev | — | lox/properties/smoke | 5 | 6.6 MiB | 6.5 MiB | -2.5% | -2.5% … -2.4% | ok |
| runtime RSS | dev | — | lox/string_equality/smoke | 5 | 6.6 MiB | 6.5 MiB | -2.5% | -2.5% … -2.4% | ok |
| runtime RSS | dev | — | lox/trees/smoke | 5 | 8.8 MiB | 8.6 MiB | -1.7% | -1.7% … -1.7% | ok |
| runtime RSS | dev | — | lox/zoo/smoke | 5 | 4.7 MiB | 6.5 MiB | +39.5% | +39.4% … +39.5% | over |
| runtime RSS | dev | — | lox/zoo_batch/smoke | 5 | 4.7 MiB | 6.5 MiB | +39.4% | +39.3% … +39.4% | over |
| runtime RSS | dev | — | build_scale/10k | 5 | 3.4 MiB | 3.1 MiB | -7.1% | -7.1% … -7.1% | ok |
| runtime RSS | dev | — | build_scale/100k | 5 | 13.1 MiB | 9.5 MiB | -27.2% | -27.2% … -27.2% | ok |
| runtime RSS | release | — | sort-main | 5 | 126.2 MiB | 126.2 MiB | -0.0% | -0.0% … +4.6% | ok |
| runtime RSS | release | — | map-main | 5 | 84.2 MiB | 86.0 MiB | +2.1% | +2.1% … +2.1% | ok |
| runtime RSS | release | — | lru-main | 5 | 12.2 MiB | 11.5 MiB | -6.0% | -6.0% … -6.0% | ok |
| runtime RSS | release | — | trees-main | 5 | 34.2 MiB | 34.2 MiB | -0.0% | -0.0% … -0.0% | ok |
| runtime RSS | release | — | sieve-main | 5 | 48.2 MiB | 48.2 MiB | -0.0% | -0.0% … -0.0% | ok |
| runtime RSS | release | — | set-main | 5 | 50.2 MiB | 41.4 MiB | -17.4% | -17.5% … +2.5% | ok |
| runtime RSS | release | — | raytrace-main | 5 | 2.2 MiB | 2.2 MiB | +0.7% | +0.7% … +0.9% | ok |
| runtime RSS | release | — | nbody-main | 5 | 2.2 MiB | 2.2 MiB | -0.4% | -0.5% … -0.2% | ok |
| runtime RSS | release | — | spectralnorm-main | 5 | 2.3 MiB | 2.3 MiB | -0.7% | -0.9% … -0.5% | ok |
| runtime RSS | release | — | mandelbrot-main | 5 | 2.2 MiB | 2.2 MiB | +0.2% | +0.0% … +0.2% | ok |
| runtime RSS | release | — | lox/binary_trees/smoke | 5 | 4.5 MiB | 6.4 MiB | +42.2% | +42.1% … +42.2% | over |
| runtime RSS | release | — | lox/equality/smoke | 5 | 4.5 MiB | 6.3 MiB | +41.0% | +40.9% … +41.1% | over |
| runtime RSS | release | — | lox/fib/smoke | 5 | 4.5 MiB | 4.4 MiB | -2.7% | -2.8% … -2.6% | ok |
| runtime RSS | release | — | lox/instantiation/smoke | 5 | 4.5 MiB | 6.3 MiB | +41.0% | +40.9% … +41.0% | over |
| runtime RSS | release | — | lox/invocation/smoke | 5 | 4.5 MiB | 6.3 MiB | +41.1% | +41.0% … +41.1% | over |
| runtime RSS | release | — | lox/method_call/smoke | 5 | 4.5 MiB | 6.3 MiB | +41.2% | +41.1% … +41.3% | over |
| runtime RSS | release | — | lox/properties/smoke | 5 | 6.5 MiB | 6.3 MiB | -2.4% | -2.5% … -2.4% | ok |
| runtime RSS | release | — | lox/string_equality/smoke | 5 | 6.5 MiB | 6.3 MiB | -2.4% | -2.5% … -2.4% | ok |
| runtime RSS | release | — | lox/trees/smoke | 5 | 8.5 MiB | 8.4 MiB | -1.4% | -1.5% … -1.4% | ok |
| runtime RSS | release | — | lox/zoo/smoke | 5 | 4.5 MiB | 6.3 MiB | +41.1% | +41.1% … +41.2% | over |
| runtime RSS | release | — | lox/zoo_batch/smoke | 5 | 4.5 MiB | 6.3 MiB | +41.2% | +41.2% … +41.3% | over |
| runtime RSS | release | — | build_scale/10k | 5 | 4.2 MiB | 3.1 MiB | -25.8% | -25.8% … -25.7% | ok |
| runtime RSS | release | — | build_scale/100k | 5 | 22.0 MiB | 10.4 MiB | -52.8% | -52.8% … -52.7% | ok |

## Counters (separate runs)

Base → new medians and paired Δ from separate perf runs, not part of the verdict. [u] marks user-space fallback; different event scopes are not compared.

| Kind | Tier | Cache | Row | Pairs | instructions:u | cycles:u | branch-misses | cache-misses | Status |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| build | dev | cold | 10k | 1 | 656,071,563 → 654,706,491 (-0.2%) | 320,711,481 → 323,003,562 (+0.7%) | 902,726 → 1,026,649 (+13.7%) [u] | 1,775,719 → 2,951,203 (+66.2%) [u] | ok |
| build | dev | edit | 10k | 1 | 560,857,587 → 576,007,726 (+2.7%) | 276,174,547 → 289,170,388 (+4.7%) | 864,534 → 924,912 (+7.0%) [u] | 1,778,502 → 2,631,178 (+47.9%) [u] | ok |
| build | release | cold | 10k | 1 | 2,479,530,682 → 1,632,850,359 (-34.1%) | 1,381,974,976 → 765,027,697 (-44.6%) | 11,854,613 → 5,645,603 (-52.4%) [u] | 11,812,318 → 7,034,486 (-40.4%) [u] | ok |
| build | release | edit | 10k | 1 | 2,384,277,620 → 1,554,579,754 (-34.8%) | 1,337,193,832 → 730,946,126 (-45.3%) | 11,829,779 → 5,497,211 (-53.5%) [u] | 11,517,716 → 7,008,342 (-39.2%) [u] | ok |
| build | dev | cold | 30k | 1 | 1,793,284,774 → 1,803,378,424 (+0.6%) | 871,643,632 → 883,207,924 (+1.3%) | 1,713,103 → 2,070,924 (+20.9%) [u] | 4,673,990 → 7,318,526 (+56.6%) [u] | ok |
| build | dev | edit | 30k | 1 | 1,512,197,960 → 1,604,069,310 (+6.1%) | 736,547,561 → 814,737,665 (+10.6%) | 1,632,830 → 1,954,387 (+19.7%) [u] | 4,128,090 → 6,809,656 (+65.0%) [u] | ok |
| build | release | cold | 30k | 1 | 7,212,409,101 → 4,722,388,633 (-34.5%) | 4,019,276,292 → 2,173,980,457 (-45.9%) | 34,106,912 → 15,441,469 (-54.7%) [u] | 33,854,106 → 19,744,164 (-41.7%) [u] | ok |
| build | release | edit | 30k | 1 | 6,931,530,468 → 4,523,398,440 (-34.7%) | 3,877,297,007 → 2,099,699,688 (-45.8%) | 33,974,537 → 15,227,148 (-55.2%) [u] | 33,650,542 → 19,800,475 (-41.2%) [u] | ok |
| build | dev | cold | 100k | 1 | 5,799,952,345 → 5,830,478,810 (+0.5%) | 2,743,311,170 → 2,839,651,205 (+3.5%) | 4,497,089 → 5,731,085 (+27.4%) [u] | 13,246,081 → 22,259,287 (+68.0%) [u] | ok |
| build | dev | edit | 100k | 1 | 4,868,233,264 → 5,210,887,306 (+7.0%) | 2,366,572,503 → 2,623,043,375 (+10.8%) | 4,356,813 → 5,400,988 (+24.0%) [u] | 11,853,322 → 22,782,370 (+92.2%) [u] | ok |
| build | release | cold | 100k | 1 | 23,809,125,253 → 15,544,028,909 (-34.7%) | 13,250,857,751 → 7,413,703,340 (-44.1%) | 112,787,086 → 55,446,760 (-50.8%) [u] | 110,844,138 → 68,377,595 (-38.3%) [u] | ok |
| build | release | edit | 100k | 1 | 22,876,623,389 → 14,922,207,483 (-34.8%) | 12,782,029,591 → 7,323,245,746 (-42.7%) | 111,275,594 → 57,854,104 (-48.0%) [u] | 111,412,582 → 69,335,486 (-37.8%) [u] | ok |
| build | dev | cold | sort | 1 | 88,855,140 → 82,373,448 (-7.3%) | 49,559,533 → 47,843,082 (-3.5%) | 415,371 → 413,880 (-0.4%) [u] | 399,090 → 523,213 (+31.1%) [u] | ok |
| build | dev | edit | sort | 1 | 85,997,854 → 64,382,607 (-25.1%) | 47,930,438 → 37,803,825 (-21.1%) | 394,145 → 344,923 (-12.5%) [u] | 385,471 → 448,896 (+16.5%) [u] | ok |
| build | release | cold | sort | 1 | 114,424,308 → 108,625,525 (-5.1%) | 65,919,902 → 65,096,342 (-1.2%) | 611,456 → 734,930 (+20.2%) [u] | 583,340 → 660,088 (+13.2%) [u] | ok |
| build | release | edit | sort | 1 | 111,568,651 → 90,863,381 (-18.6%) | 63,903,881 → 55,201,204 (-13.6%) | 590,217 → 663,845 (+12.5%) [u] | 573,741 → 594,043 (+3.5%) [u] | ok |
| build | dev | cold | map | 1 | 93,723,530 → 84,677,083 (-9.7%) | 53,181,640 → 50,379,873 (-5.3%) | 451,754 → 445,435 (-1.4%) [u] | 439,910 → 594,911 (+35.2%) [u] | ok |
| build | dev | edit | map | 1 | 91,096,870 → 66,819,441 (-26.7%) | 51,612,633 → 40,373,622 (-21.8%) | 433,361 → 376,982 (-13.0%) [u] | 431,190 → 515,189 (+19.5%) [u] | ok |
| build | release | cold | map | 1 | 143,079,277 → 104,735,077 (-26.8%) | 89,930,855 → 64,325,848 (-28.5%) | 806,368 → 699,469 (-13.3%) [u] | 761,430 → 726,094 (-4.6%) [u] | ok |
| build | release | edit | map | 1 | 140,448,090 → 87,102,788 (-38.0%) | 82,516,225 → 54,592,044 (-33.8%) | 783,247 → 632,792 (-19.2%) [u] | 709,709 → 651,311 (-8.2%) [u] | ok |
| build | dev | cold | lru | 1 | 101,456,085 → 94,057,030 (-7.3%) | 57,895,420 → 56,221,686 (-2.9%) | 491,027 → 504,256 (+2.7%) [u] | 506,018 → 675,623 (+33.5%) [u] | ok |
| build | dev | edit | lru | 1 | 98,257,742 → 75,816,475 (-22.8%) | 55,999,480 → 45,939,428 (-18.0%) | 471,895 → 435,135 (-7.8%) [u] | 495,165 → 602,761 (+21.7%) [u] | ok |
| build | release | cold | lru | 1 | 158,618,335 → 119,277,825 (-24.8%) | 93,718,799 → 74,387,170 (-20.6%) | 925,937 → 843,345 (-8.9%) [u] | 843,819 → 850,696 (+0.8%) [u] | ok |
| build | release | edit | lru | 1 | 155,382,878 → 101,273,463 (-34.8%) | 92,075,796 → 64,446,408 (-30.0%) | 904,864 → 775,213 (-14.3%) [u] | 840,036 → 792,083 (-5.7%) [u] | ok |
| build | dev | cold | trees | 1 | 77,477,979 → 67,247,360 (-13.2%) | 42,759,349 → 39,252,175 (-8.2%) | 354,122 → 311,761 (-12.0%) [u] | 313,300 → 381,547 (+21.8%) [u] | ok |
| build | dev | edit | trees | 1 | 74,607,729 → 49,252,831 (-34.0%) | 41,049,606 → 28,323,901 (-31.0%) | 331,163 → 241,602 (-27.0%) [u] | 303,438 → 290,979 (-4.1%) [u] | ok |
| build | release | cold | trees | 1 | 79,319,234 → 68,145,141 (-14.1%) | 44,286,275 → 39,388,140 (-11.1%) | 369,639 → 336,510 (-9.0%) [u] | 330,645 → 378,493 (+14.5%) [u] | ok |
| build | release | edit | trees | 1 | 76,449,568 → 50,376,801 (-34.1%) | 42,582,074 → 32,035,275 (-24.8%) | 350,601 → 269,755 (-23.1%) [u] | 315,859 → 327,109 (+3.6%) [u] | ok |
| build | dev | cold | sieve | 1 | 78,524,817 → 68,832,992 (-12.3%) | 47,819,277 → 39,277,128 (-17.9%) | 358,750 → 322,034 (-10.2%) [u] | 340,646 → 378,378 (+11.1%) [u] | ok |
| build | dev | edit | sieve | 1 | 75,893,047 → 50,994,211 (-32.8%) | 41,966,311 → 29,334,325 (-30.1%) | 339,291 → 254,343 (-25.0%) [u] | 310,977 → 305,984 (-1.6%) [u] | ok |
| build | release | cold | sieve | 1 | 83,958,785 → 70,362,213 (-16.2%) | 47,265,078 → 41,209,061 (-12.8%) | 408,931 → 370,701 (-9.3%) [u] | 336,466 → 403,794 (+20.0%) [u] | ok |
| build | release | edit | sieve | 1 | 81,326,430 → 52,753,023 (-35.1%) | 45,927,946 → 31,599,337 (-31.2%) | 391,293 → 303,238 (-22.5%) [u] | 329,981 → 332,919 (+0.9%) [u] | ok |
| build | dev | cold | set | 1 | 90,708,263 → 81,973,613 (-9.6%) | 51,300,523 → 48,508,890 (-5.4%) | 431,475 → 423,344 (-1.9%) [u] | 423,496 → 567,361 (+34.0%) [u] | ok |
| build | dev | edit | set | 1 | 88,081,862 → 64,119,419 (-27.2%) | 49,667,703 → 38,757,909 (-22.0%) | 411,457 → 355,569 (-13.6%) [u] | 408,425 → 498,439 (+22.0%) [u] | ok |
| build | release | cold | set | 1 | 128,118,599 → 98,239,303 (-23.3%) | 74,604,685 → 60,161,102 (-19.4%) | 705,427 → 638,103 (-9.5%) [u] | 634,718 → 682,839 (+7.6%) [u] | ok |
| build | release | edit | set | 1 | 125,484,402 → 80,610,476 (-35.8%) | 72,927,897 → 53,128,715 (-27.1%) | 690,319 → 572,887 (-17.0%) [u] | 623,760 → 632,765 (+1.4%) [u] | ok |
| build | dev | cold | raytrace | 1 | 94,733,758 → 98,626,927 (+4.1%) | 54,467,241 → 55,822,390 (+2.5%) | 460,729 → 496,869 (+7.8%) [u] | 433,232 → 551,621 (+27.3%) [u] | ok |
| build | dev | edit | raytrace | 1 | 89,287,300 → 78,481,031 (-12.1%) | 51,202,590 → 44,768,466 (-12.6%) | 435,419 → 420,203 (-3.5%) [u] | 412,476 → 467,528 (+13.3%) [u] | ok |
| build | release | cold | raytrace | 1 | 154,388,047 → 116,303,720 (-24.7%) | 89,524,112 → 67,776,354 (-24.3%) | 826,629 → 679,366 (-17.8%) [u] | 701,192 → 660,308 (-5.8%) [u] | ok |
| build | release | edit | raytrace | 1 | 148,926,296 → 96,425,245 (-35.3%) | 86,582,290 → 56,272,949 (-35.0%) | 798,902 → 605,895 (-24.2%) [u] | 694,515 → 586,413 (-15.6%) [u] | ok |
| build | dev | cold | nbody | 1 | 78,489,455 → 73,171,740 (-6.8%) | 44,304,653 → 41,224,663 (-7.0%) | 374,065 → 328,448 (-12.2%) [u] | 350,481 → 362,547 (+3.4%) [u] | ok |
| build | dev | edit | nbody | 1 | 75,851,187 → 54,423,698 (-28.2%) | 42,737,471 → 30,395,029 (-28.9%) | 355,099 → 255,441 (-28.1%) [u] | 333,597 → 282,702 (-15.3%) [u] | ok |
| build | release | cold | nbody | 1 | 96,578,963 → 80,817,387 (-16.3%) | 54,058,774 → 45,367,362 (-16.1%) | 476,268 → 399,546 (-16.1%) [u] | 445,482 → 404,096 (-9.3%) [u] | ok |
| build | release | edit | nbody | 1 | 93,943,462 → 62,339,314 (-33.6%) | 53,052,467 → 35,194,185 (-33.7%) | 461,150 → 328,600 (-28.7%) [u] | 439,639 → 321,733 (-26.8%) [u] | ok |
| build | dev | cold | spectralnorm | 1 | 74,980,260 → 69,716,196 (-7.0%) | 42,222,685 → 39,188,403 (-7.2%) | 357,425 → 309,632 (-13.4%) [u] | 328,659 → 340,616 (+3.6%) [u] | ok |
| build | dev | edit | spectralnorm | 1 | 72,332,884 → 50,971,424 (-29.5%) | 40,875,236 → 28,492,927 (-30.3%) | 338,840 → 238,307 (-29.7%) [u] | 316,951 → 263,404 (-16.9%) [u] | ok |
| build | release | cold | spectralnorm | 1 | 88,017,438 → 75,318,885 (-14.4%) | 49,253,414 → 42,438,914 (-13.8%) | 426,864 → 363,069 (-14.9%) [u] | 397,641 → 374,557 (-5.8%) [u] | ok |
| build | release | edit | spectralnorm | 1 | 85,365,784 → 56,845,878 (-33.4%) | 47,773,820 → 32,131,236 (-32.7%) | 408,158 → 293,344 (-28.1%) [u] | 395,021 → 297,783 (-24.6%) [u] | ok |
| build | dev | cold | mandelbrot | 1 | 81,251,257 → 78,568,917 (-3.3%) | 46,041,947 → 44,449,624 (-3.5%) | 389,153 → 367,814 (-5.5%) [u] | 362,857 → 426,827 (+17.6%) [u] | ok |
| build | dev | edit | mandelbrot | 1 | 78,615,912 → 59,839,146 (-23.9%) | 48,374,295 → 33,996,804 (-29.7%) | 374,879 → 295,854 (-21.1%) [u] | 390,217 → 353,335 (-9.5%) [u] | ok |
| build | release | cold | mandelbrot | 1 | 97,273,194 → 86,018,522 (-11.6%) | 55,862,980 → 49,806,609 (-10.8%) | 510,145 → 463,426 (-9.2%) [u] | 454,240 → 475,388 (+4.7%) [u] | ok |
| build | release | edit | mandelbrot | 1 | 94,632,282 → 67,560,747 (-28.6%) | 54,350,969 → 39,373,776 (-27.6%) | 489,716 → 394,705 (-19.4%) [u] | 443,376 → 399,082 (-10.0%) [u] | ok |
| build | dev | cold | lox | 1 | 205,031,518 → 212,117,473 (+3.5%) | 118,666,786 → 123,157,296 (+3.8%) | 1,001,471 → 1,134,791 (+13.3%) [u] | 1,055,115 → 1,359,117 (+28.8%) [u] | ok |
| build | dev | edit | lox | 1 | 192,014,368 → 186,412,090 (-2.9%) | 112,435,739 → 109,078,002 (-3.0%) | 962,502 → 1,042,990 (+8.4%) [u] | 1,026,054 → 1,277,399 (+24.5%) [u] | ok |
| build | release | cold | lox | 1 | 473,798,094 → 330,484,040 (-30.2%) | 287,701,678 → 202,868,608 (-29.5%) | 3,025,745 → 2,533,083 (-16.3%) [u] | 2,556,399 → 2,033,900 (-20.4%) [u] | ok |
| build | release | edit | lox | 1 | 460,773,515 → 304,954,375 (-33.8%) | 282,424,619 → 193,986,306 (-31.3%) | 2,983,461 → 2,445,223 (-18.0%) [u] | 2,537,184 → 1,991,952 (-21.5%) [u] | ok |
| build | dev | cold | http_tls | 1 | 569,000,041 → 508,916,963 (-10.6%) | 295,284,180 → 291,483,214 (-1.3%) | 2,366,220 → 2,705,694 (+14.3%) [u] | 2,601,195 → 3,558,611 (+36.8%) [u] | ok |
| build | dev | edit | http_tls | 1 | 535,038,631 → 454,407,874 (-15.1%) | 293,601,922 → 264,107,998 (-10.0%) | 2,196,699 → 2,467,100 (+12.3%) [u] | 2,682,637 → 3,419,607 (+27.5%) [u] | ok |
| build | release | cold | http_tls | 1 | 1,289,612,040 → 961,205,391 (-25.5%) | 745,559,207 → 562,747,416 (-24.5%) | 7,656,306 → 7,016,943 (-8.4%) [u] | 6,689,554 → 5,747,130 (-14.1%) [u] | ok |
| build | release | edit | http_tls | 1 | 1,255,581,303 → 906,787,922 (-27.8%) | 733,557,850 → 537,337,671 (-26.7%) | 7,502,765 → 6,768,418 (-9.8%) [u] | 6,764,520 → 5,476,100 (-19.0%) [u] | ok |
| run | dev | — | sort-main | 1 | 61,570,545,666 → 27,810,606,775 (-54.8%) | 15,262,884,532 → 11,292,406,123 (-26.0%) | 107,883,116 → 108,064,138 (+0.2%) [u] | 491,549 → 457,534 (-6.9%) [u] | ok |
| run | release | — | sort-main | 1 | 15,907,085,424 → 8,915,234,206 (-44.0%) | 3,320,067,464 → 2,372,920,921 (-28.5%) | 17,795,578 → 17,740,075 (-0.3%) [u] | 403,323 → 390,491 (-3.2%) [u] | ok |
| run | dev | — | map-main | 1 | 14,788,141,482 → 6,946,064,413 (-53.0%) | 5,785,692,164 → 4,996,923,402 (-13.6%) | 1,338,022 → 3,233,556 (+141.7%) [u] | 21,869,337 → 21,821,436 (-0.2%) [u] | ok |
| run | release | — | map-main | 1 | 3,526,213,145 → 1,766,712,486 (-49.9%) | 2,315,674,950 → 1,412,600,329 (-39.0%) | 1,326,715 → 1,323,236 (-0.3%) [u] | 21,781,484 → 21,829,125 (+0.2%) [u] | ok |
| run | dev | — | lru-main | 1 | 30,636,816,596 → 15,004,600,391 (-51.0%) | 8,921,621,346 → 7,471,381,138 (-16.3%) | 10,194,601 → 16,115,542 (+58.1%) [u] | 42,272,876 → 40,753,626 (-3.6%) [u] | ok |
| run | release | — | lru-main | 1 | 7,237,669,327 → 3,984,599,489 (-44.9%) | 2,602,195,517 → 2,241,117,601 (-13.9%) | 10,136,560 → 10,153,965 (+0.2%) [u] | 40,313,654 → 40,010,984 (-0.8%) [u] | ok |
| run | dev | — | trees-main | 1 | 33,709,061,029 → 17,824,455,238 (-47.1%) | 10,795,550,964 → 5,364,285,800 (-50.3%) | 2,636,405 → 1,667,919 (-36.7%) [u] | 6,239,741 → 5,379,944 (-13.8%) [u] | ok |
| run | release | — | trees-main | 1 | 20,286,146,189 → 12,052,300,445 (-40.6%) | 4,782,349,223 → 2,986,745,404 (-37.5%) | 1,351,467 → 757,983 (-43.9%) [u] | 5,699,677 → 5,036,166 (-11.6%) [u] | ok |
| run | dev | — | sieve-main | 1 | 43,673,690,951 → 15,088,543,477 (-65.5%) | 12,220,907,032 → 6,962,072,529 (-43.0%) | 12,388,883 → 12,518,410 (+1.0%) [u] | 38,553,731 → 68,225,378 (+77.0%) [u] | ok |
| run | release | — | sieve-main | 1 | 12,048,050,065 → 4,317,860,717 (-64.2%) | 5,330,831,725 → 4,440,392,144 (-16.7%) | 12,411,699 → 12,757,552 (+2.8%) [u] | 110,770,242 → 111,722,273 (+0.9%) [u] | ok |
| run | dev | — | set-main | 1 | 12,515,937,825 → 6,073,779,388 (-51.5%) | 5,107,155,933 → 4,378,758,482 (-14.3%) | 1,335,718 → 2,930,725 (+119.4%) [u] | 21,344,282 → 21,340,201 (-0.0%) [u] | ok |
| run | release | — | set-main | 1 | 2,881,711,761 → 1,500,765,985 (-47.9%) | 1,635,721,518 → 1,137,896,908 (-30.4%) | 1,329,208 → 1,329,864 (+0.0%) [u] | 21,335,847 → 21,563,782 (+1.1%) [u] | ok |
| run | dev | — | raytrace-main | 1 | 83,471,685,766 → 46,647,133,644 (-44.1%) | 23,350,578,911 → 17,873,234,241 (-23.5%) | 824,482 → 6,351,899 (+670.4%) [u] | 10,108 → 11,787 (+16.6%) [u] | ok |
| run | release | — | raytrace-main | 1 | 27,992,766,590 → 19,303,864,546 (-31.0%) | 8,191,652,100 → 4,811,817,861 (-41.3%) | 769,435 → 812,523 (+5.6%) [u] | 8,654 → 8,694 (+0.5%) [u] | ok |
| run | dev | — | nbody-main | 1 | 80,610,354,687 → 42,380,351,911 (-47.4%) | 23,349,767,878 → 18,668,609,474 (-20.0%) | 123,466 → 1,260,401 (+920.8%) [u] | 9,164 → 9,031 (-1.5%) [u] | ok |
| run | release | — | nbody-main | 1 | 14,340,337,116 → 5,110,336,397 (-64.4%) | 5,020,692,687 → 1,195,147,689 (-76.2%) | 10,689 → 5,021 (-53.0%) [u] | 8,409 → 8,242 (-2.0%) [u] | ok |
| run | dev | — | spectralnorm-main | 1 | 61,039,723,018 → 27,448,390,497 (-55.0%) | 20,506,173,570 → 8,647,777,211 (-57.8%) | 142,675 → 136,028 (-4.7%) [u] | 9,046 → 8,474 (-6.3%) [u] | ok |
| run | release | — | spectralnorm-main | 1 | 21,301,741,610 → 7,784,100,439 (-63.5%) | 10,653,153,221 → 1,914,225,054 (-82.0%) | 135,936 → 133,001 (-2.2%) [u] | 8,453 → 7,884 (-6.7%) [u] | ok |
| run | dev | — | mandelbrot-main | 1 | 25,341,879,124 → 8,634,295,773 (-65.9%) | 8,616,857,368 → 3,925,254,862 (-54.4%) | 610,857 → 599,356 (-1.9%) [u] | 9,392 → 8,923 (-5.0%) [u] | ok |
| run | release | — | mandelbrot-main | 1 | 7,920,632,727 → 4,461,259,773 (-43.7%) | 3,156,935,013 → 2,026,740,922 (-35.8%) | 617,480 → 623,482 (+1.0%) [u] | 8,407 → 8,385 (-0.3%) [u] | ok |
| run | dev | — | lox/binary_trees/smoke | 1 | 790,194,664 → 400,802,407 (-49.3%) | 241,046,887 → 164,641,975 (-31.7%) | 132,701 → 367,869 (+177.2%) [u] | 60,652 → 45,490 (-25.0%) [u] | ok |
| run | release | — | lox/binary_trees/smoke | 1 | 273,372,367 → 120,282,752 (-56.0%) | 68,569,955 → 37,762,526 (-44.9%) | 70,669 → 102,229 (+44.7%) [u] | 24,483 → 19,946 (-18.5%) [u] | ok |
| run | dev | — | lox/equality/smoke | 1 | 806,837,680 → 456,331,359 (-43.4%) | 228,806,717 → 177,362,293 (-22.5%) | 11,638 → 93,268 (+701.4%) [u] | 17,482 → 15,874 (-9.2%) [u] | ok |
| run | release | — | lox/equality/smoke | 1 | 399,726,939 → 202,360,367 (-49.4%) | 100,360,140 → 63,875,695 (-36.4%) | 16,366 → 9,222 (-43.7%) [u] | 14,543 → 13,229 (-9.0%) [u] | ok |
| run | dev | — | lox/fib/smoke | 1 | 935,191,884 → 455,278,088 (-51.3%) | 311,702,866 → 191,551,597 (-38.5%) | 159,932 → 437,644 (+173.6%) [u] | 56,483 → 34,254 (-39.4%) [u] | ok |
| run | release | — | lox/fib/smoke | 1 | 365,776,228 → 162,004,303 (-55.7%) | 88,120,398 → 50,708,350 (-42.5%) | 41,235 → 122,896 (+198.0%) [u] | 23,398 → 17,446 (-25.4%) [u] | ok |
| run | dev | — | lox/instantiation/smoke | 1 | 1,528,091,082 → 839,505,019 (-45.1%) | 466,601,644 → 285,745,408 (-38.8%) | 23,350 → 280,595 (+1101.7%) [u] | 23,008 → 16,485 (-28.4%) [u] | ok |
| run | release | — | lox/instantiation/smoke | 1 | 428,110,411 → 183,556,569 (-57.1%) | 100,571,409 → 46,732,858 (-53.5%) | 13,673 → 18,153 (+32.8%) [u] | 15,829 → 13,513 (-14.6%) [u] | ok |
| run | dev | — | lox/invocation/smoke | 1 | 1,368,635,504 → 728,496,673 (-46.8%) | 423,131,805 → 256,104,029 (-39.5%) | 22,652 → 344,970 (+1422.9%) [u] | 26,803 → 18,930 (-29.4%) [u] | ok |
| run | release | — | lox/invocation/smoke | 1 | 417,622,153 → 179,543,322 (-57.0%) | 100,265,350 → 48,001,111 (-52.1%) | 14,728 → 23,128 (+57.0%) [u] | 16,187 → 14,628 (-9.6%) [u] | ok |
| run | dev | — | lox/method_call/smoke | 1 | 2,319,824,434 → 1,231,083,650 (-46.9%) | 715,752,971 → 486,995,560 (-32.0%) | 216,161 → 1,068,177 (+394.2%) [u] | 30,710 → 34,067 (+10.9%) [u] | ok |
| run | release | — | lox/method_call/smoke | 1 | 787,401,122 → 350,776,474 (-55.5%) | 198,001,687 → 100,216,767 (-49.4%) | 36,598 → 135,182 (+269.4%) [u] | 20,759 → 15,779 (-24.0%) [u] | ok |
| run | dev | — | lox/properties/smoke | 1 | 1,618,233,233 → 857,932,333 (-47.0%) | 493,046,567 → 317,453,382 (-35.6%) | 38,851 → 570,082 (+1367.4%) [u] | 25,449 → 19,474 (-23.5%) [u] | ok |
| run | release | — | lox/properties/smoke | 1 | 524,688,195 → 228,912,390 (-56.4%) | 127,918,615 → 62,905,434 (-50.8%) | 21,667 → 51,555 (+137.9%) [u] | 17,297 → 15,109 (-12.6%) [u] | ok |
| run | dev | — | lox/string_equality/smoke | 1 | 15,967,131,603 → 8,769,036,225 (-45.1%) | 4,165,248,837 → 3,494,860,004 (-16.1%) | 200,401 → 3,038,055 (+1416.0%) [u] | 25,300 → 23,666 (-6.5%) [u] | ok |
| run | release | — | lox/string_equality/smoke | 1 | 6,757,771,557 → 3,478,964,520 (-48.5%) | 1,569,520,251 → 1,036,843,589 (-33.9%) | 18,795 → 62,093 (+230.4%) [u] | 21,021 → 17,283 (-17.8%) [u] | ok |
| run | dev | — | lox/trees/smoke | 1 | 1,320,796,268 → 691,792,501 (-47.6%) | 401,781,908 → 273,820,966 (-31.8%) | 127,898 → 558,574 (+336.7%) [u] | 731,343 → 619,397 (-15.3%) [u] | ok |
| run | release | — | lox/trees/smoke | 1 | 475,817,008 → 201,953,618 (-57.6%) | 125,970,734 → 65,020,226 (-48.4%) | 82,524 → 98,429 (+19.3%) [u] | 688,172 → 606,607 (-11.9%) [u] | ok |
| run | dev | — | lox/zoo/smoke | 1 | 689,772,802 → 367,970,900 (-46.7%) | 214,378,628 → 140,845,229 (-34.3%) | 44,120 → 254,349 (+476.5%) [u] | 20,663 → 19,628 (-5.0%) [u] | ok |
| run | release | — | lox/zoo/smoke | 1 | 228,119,886 → 100,232,215 (-56.1%) | 55,552,991 → 28,314,020 (-49.0%) | 9,287 → 26,432 (+184.6%) [u] | 15,955 → 15,426 (-3.3%) [u] | ok |
| run | dev | — | lox/zoo_batch/smoke | 1 | 1,309,606,247 → 1,091,587,072 (-16.6%) | 407,781,875 → 422,787,384 (+3.7%) | 100,721 → 776,397 (+670.8%) [u] | 24,733 → 22,422 (-9.3%) [u] | ok |
| run | release | — | lox/zoo_batch/smoke | 1 | 1,636,634,218 → 1,396,205,126 (-14.7%) | 397,721,765 → 399,229,121 (+0.4%) | 44,425 → 388,703 (+775.0%) [u] | 19,315 → 16,474 (-14.7%) [u] | ok |
| run | dev | — | build_scale/10k | 1 | 17,968,110 → 8,922,057 (-50.3%) | 5,325,572 → 4,011,573 (-24.7%) | 9,229 → 14,039 (+52.1%) [u] | 26,406 → 20,307 (-23.1%) [u] | ok |
| run | release | — | build_scale/10k | 1 | 5,483,551 → 2,600,557 (-52.6%) | 2,904,663 → 1,617,747 (-44.3%) | 17,723 → 19,406 (+9.5%) [u] | 40,786 → 21,192 (-48.0%) [u] | ok |
| run | dev | — | build_scale/100k | 1 | 176,004,552 → 85,983,065 (-51.1%) | 48,444,948 → 35,460,966 (-26.8%) | 48,832 → 79,383 (+62.6%) [u] | 182,882 → 123,359 (-32.5%) [u] | ok |
| run | release | — | build_scale/100k | 1 | 51,623,391 → 22,914,891 (-55.6%) | 24,913,251 → 12,251,163 (-50.8%) | 137,992 → 153,552 (+11.3%) [u] | 330,524 → 138,576 (-58.1%) [u] | ok |

## Failures

| Row or chunk | Reason |
| --- | --- |
| json-main | sources differ beyond spelling: src/main.kova, src/parse.kova, src/write.kova |
| loc/5000 | sources differ beyond spelling: src/count.kova, src/main.kova |
| text_walks/lines | sources differ beyond spelling: src/main.kova |
| text_walks/split | sources differ beyond spelling: src/main.kova |
| text_walks/words | sources differ beyond spelling: src/main.kova |
| json | sources differ beyond spelling: src/main.kova, src/parse.kova, src/write.kova |
| loc | sources differ beyond spelling: src/count.kova, src/main.kova |
| text_walks | sources differ beyond spelling: src/main.kova |
| llm_server | sources differ beyond spelling: src/server.kova |
