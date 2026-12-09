# Baseline pair

2026-12-06 22:40 +0800. Base `4f6f273d7` (ReleaseFast, Zig 0.17.1) and new `808039904` (ReleaseFast, Zig 0.17.1), each building its own revision's sources. 5 pairs per row on CPU 5, one measure-quiet session; the order alternates per pair. CPU is user plus system; compile RSS is the largest process RSS, runtime RSS the program's peak RSS. Δ is the median of per-pair new/base − 1. Verdict: ok ≤ +5%, over above; close: within 2 points of +5% on either side. Bar: no row over +5% and no median increase across rows.

Baseline parity: candidate release builds use `KOVA_INTERNAL_OPT=baseline`; `KOVA_INTERNAL_OPT` is unset for the frozen base and candidate dev builds.

Load average (1 min): 1.73 at start, 1.01 at end, 1.0–1.7 across chunks.

## Summary

| Stat | Tier | Cache | Rows | Over | Close | Median Δ across rows | Bar |
| --- | --- | --- | --- | --- | --- | --- | --- |
| compile CPU | dev | cold | 15 | 0 | 0 | -6.1% | met |
| compile CPU | dev | edit | 15 | 2 | 4 | -5.8% | not met |
| compile CPU | release | cold | 15 | 0 | 0 | -13.2% | met |
| compile CPU | release | edit | 15 | 0 | 0 | -12.0% | met |
| compile RSS | dev | cold | 15 | 0 | 0 | -9.6% | met |
| compile RSS | dev | edit | 15 | 0 | 0 | -10.2% | met |
| compile RSS | release | cold | 15 | 0 | 0 | -12.1% | met |
| compile RSS | release | edit | 15 | 0 | 0 | -11.9% | met |
| runtime CPU | dev | — | 24 | 1 | 2 | -16.9% | not met |
| runtime CPU | release | — | 24 | 0 | 0 | -9.5% | met |
| runtime RSS | dev | — | 24 | 0 | 0 | -2.4% | met |
| runtime RSS | release | — | 24 | 0 | 0 | -1.7% | met |

## Rows

| Stat | Tier | Cache | Row | Pairs | Base median | New median | Median Δ | Δ range | Verdict |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| compile CPU | dev | cold | 10k | 5 | 118.2 ms | 116.4 ms | -1.1% | -4.3% … +3.1% | ok |
| compile CPU | dev | cold | 30k | 5 | 294.3 ms | 296.5 ms | +1.1% | -0.4% … +1.7% | ok |
| compile CPU | dev | cold | 100k | 5 | 932.5 ms | 937.8 ms | +0.4% | -1.0% … +1.9% | ok |
| compile CPU | dev | cold | sort | 5 | 26.9 ms | 25.0 ms | -7.5% | -18.9% … -4.3% | ok |
| compile CPU | dev | cold | map | 5 | 28.4 ms | 26.8 ms | -6.1% | -10.8% … -3.6% | ok |
| compile CPU | dev | cold | lru | 5 | 30.1 ms | 28.0 ms | -6.8% | -15.9% … -4.3% | ok |
| compile CPU | dev | cold | trees | 5 | 24.4 ms | 22.3 ms | -8.6% | -9.1% … -5.2% | ok |
| compile CPU | dev | cold | json | 5 | 31.9 ms | 29.3 ms | -6.9% | -9.5% … -4.4% | ok |
| compile CPU | dev | cold | sieve | 5 | 24.7 ms | 23.1 ms | -6.4% | -10.1% … +4.6% | ok |
| compile CPU | dev | cold | set | 5 | 27.6 ms | 25.8 ms | -7.1% | -7.7% … -4.7% | ok |
| compile CPU | dev | cold | lox | 5 | 52.5 ms | 48.4 ms | -5.4% | -9.9% … -3.2% | ok |
| compile CPU | dev | cold | loc | 5 | 44.6 ms | 40.1 ms | -10.3% | -12.3% … +0.9% | ok |
| compile CPU | dev | cold | text_walks | 5 | 24.9 ms | 23.4 ms | -6.1% | -6.6% … -5.5% | ok |
| compile CPU | dev | cold | http_tls | 5 | 110.7 ms | 104.5 ms | -5.6% | -9.4% … -4.1% | ok |
| compile CPU | dev | cold | llm_server | 5 | 148.8 ms | 152.9 ms | +2.6% | +0.8% … +5.6% | ok |
| compile CPU | dev | edit | 10k | 5 | 105.1 ms | 109.3 ms | +3.8% | -3.7% … +5.4% | ok, close |
| compile CPU | dev | edit | 30k | 5 | 266.2 ms | 277.5 ms | +3.5% | +2.8% … +5.6% | ok, close |
| compile CPU | dev | edit | 100k | 5 | 830.2 ms | 872.1 ms | +5.3% | +5.0% … +6.4% | over, close |
| compile CPU | dev | edit | sort | 5 | 26.1 ms | 24.8 ms | -3.9% | -13.9% … +1.2% | ok |
| compile CPU | dev | edit | map | 5 | 27.0 ms | 25.2 ms | -7.1% | -9.0% … -4.6% | ok |
| compile CPU | dev | edit | lru | 5 | 28.8 ms | 26.9 ms | -7.8% | -10.7% … -2.8% | ok |
| compile CPU | dev | edit | trees | 5 | 23.7 ms | 21.3 ms | -10.4% | -13.3% … -9.6% | ok |
| compile CPU | dev | edit | json | 5 | 30.0 ms | 28.3 ms | -7.3% | -14.3% … +4.4% | ok |
| compile CPU | dev | edit | sieve | 5 | 23.6 ms | 21.5 ms | -9.2% | -12.8% … -7.3% | ok |
| compile CPU | dev | edit | set | 5 | 26.2 ms | 24.5 ms | -5.8% | -21.5% … -5.5% | ok |
| compile CPU | dev | edit | lox | 5 | 48.0 ms | 46.7 ms | -2.6% | -8.8% … -1.4% | ok |
| compile CPU | dev | edit | loc | 5 | 40.2 ms | 38.6 ms | -4.3% | -7.2% … -1.4% | ok |
| compile CPU | dev | edit | text_walks | 5 | 23.9 ms | 22.6 ms | -6.5% | -13.3% … +5.4% | ok |
| compile CPU | dev | edit | http_tls | 5 | 105.3 ms | 98.9 ms | -6.1% | -8.7% … -3.2% | ok |
| compile CPU | dev | edit | llm_server | 5 | 140.9 ms | 147.1 ms | +5.7% | +1.1% … +8.7% | over, close |
| compile CPU | release | cold | 10k | 5 | 394.2 ms | 213.5 ms | -45.8% | -46.4% … -45.8% | ok |
| compile CPU | release | cold | 30k | 5 | 1,108.0 ms | 572.3 ms | -48.2% | -48.8% … -47.6% | ok |
| compile CPU | release | cold | 100k | 5 | 3,644.9 ms | 1,835.2 ms | -49.6% | -49.9% … -49.4% | ok |
| compile CPU | release | cold | sort | 5 | 32.0 ms | 30.4 ms | -5.0% | -7.5% … -3.5% | ok |
| compile CPU | release | cold | map | 5 | 37.4 ms | 31.4 ms | -15.6% | -17.2% … -14.2% | ok |
| compile CPU | release | cold | lru | 5 | 40.0 ms | 34.6 ms | -12.9% | -15.3% … -10.5% | ok |
| compile CPU | release | cold | trees | 5 | 24.8 ms | 23.0 ms | -8.6% | -10.9% … +0.4% | ok |
| compile CPU | release | cold | json | 5 | 44.0 ms | 38.5 ms | -13.2% | -14.2% … -10.7% | ok |
| compile CPU | release | cold | sieve | 5 | 26.4 ms | 24.0 ms | -8.7% | -16.0% … -7.9% | ok |
| compile CPU | release | cold | set | 5 | 33.9 ms | 30.0 ms | -11.8% | -12.3% … -8.0% | ok |
| compile CPU | release | cold | lox | 5 | 99.8 ms | 75.5 ms | -24.6% | -25.5% … -19.4% | ok |
| compile CPU | release | cold | loc | 5 | 63.9 ms | 61.1 ms | -2.8% | -5.4% … +0.1% | ok |
| compile CPU | release | cold | text_walks | 5 | 28.4 ms | 27.0 ms | -4.4% | -10.8% … -1.6% | ok |
| compile CPU | release | cold | http_tls | 5 | 238.4 ms | 180.8 ms | -24.2% | -24.4% … -22.4% | ok |
| compile CPU | release | cold | llm_server | 5 | 391.7 ms | 273.9 ms | -29.4% | -31.6% … -27.1% | ok |
| compile CPU | release | edit | 10k | 5 | 383.9 ms | 203.9 ms | -47.1% | -49.0% … -46.3% | ok |
| compile CPU | release | edit | 30k | 5 | 1,078.1 ms | 554.7 ms | -48.8% | -49.3% … -47.7% | ok |
| compile CPU | release | edit | 100k | 5 | 3,520.1 ms | 1,784.0 ms | -49.3% | -50.3% … -49.2% | ok |
| compile CPU | release | edit | sort | 5 | 30.7 ms | 29.4 ms | -3.8% | -5.7% … -2.8% | ok |
| compile CPU | release | edit | map | 5 | 36.6 ms | 30.6 ms | -17.0% | -20.5% … -15.0% | ok |
| compile CPU | release | edit | lru | 5 | 39.4 ms | 35.2 ms | -12.0% | -20.0% … -5.2% | ok |
| compile CPU | release | edit | trees | 5 | 23.9 ms | 21.8 ms | -8.5% | -9.9% … -7.2% | ok |
| compile CPU | release | edit | json | 5 | 42.7 ms | 38.2 ms | -11.8% | -12.8% … -7.1% | ok |
| compile CPU | release | edit | sieve | 5 | 24.9 ms | 22.8 ms | -8.5% | -15.1% … -6.6% | ok |
| compile CPU | release | edit | set | 5 | 33.3 ms | 29.4 ms | -10.9% | -12.0% … -6.1% | ok |
| compile CPU | release | edit | lox | 5 | 97.7 ms | 74.6 ms | -23.6% | -25.2% … -19.3% | ok |
| compile CPU | release | edit | loc | 5 | 61.8 ms | 59.7 ms | -3.4% | -8.7% … +0.5% | ok |
| compile CPU | release | edit | text_walks | 5 | 26.1 ms | 26.2 ms | +0.3% | -0.6% … +0.8% | ok |
| compile CPU | release | edit | http_tls | 5 | 233.2 ms | 177.3 ms | -24.0% | -25.9% … -20.6% | ok |
| compile CPU | release | edit | llm_server | 5 | 382.1 ms | 268.0 ms | -29.7% | -30.3% … -28.5% | ok |
| compile RSS | dev | cold | 10k | 5 | 83.8 MiB | 76.7 MiB | -8.5% | -8.7% … -8.3% | ok |
| compile RSS | dev | cold | 30k | 5 | 162.6 MiB | 147.1 MiB | -9.6% | -9.6% … -9.5% | ok |
| compile RSS | dev | cold | 100k | 5 | 443.9 MiB | 405.8 MiB | -8.6% | -8.6% … -8.6% | ok |
| compile RSS | dev | cold | sort | 5 | 43.5 MiB | 39.6 MiB | -8.8% | -9.4% … -8.8% | ok |
| compile RSS | dev | cold | map | 5 | 44.8 MiB | 40.0 MiB | -10.7% | -10.8% … -10.6% | ok |
| compile RSS | dev | cold | lru | 5 | 45.2 MiB | 40.8 MiB | -9.9% | -10.1% … -9.8% | ok |
| compile RSS | dev | cold | trees | 5 | 42.4 MiB | 38.4 MiB | -9.3% | -9.4% … -9.2% | ok |
| compile RSS | dev | cold | json | 5 | 46.3 MiB | 40.9 MiB | -11.7% | -11.7% … -11.4% | ok |
| compile RSS | dev | cold | sieve | 5 | 42.3 MiB | 38.5 MiB | -9.2% | -9.4% … -8.8% | ok |
| compile RSS | dev | cold | set | 5 | 44.0 MiB | 39.9 MiB | -9.3% | -9.5% … -8.9% | ok |
| compile RSS | dev | cold | lox | 5 | 55.4 MiB | 48.6 MiB | -12.3% | -12.4% … -12.1% | ok |
| compile RSS | dev | cold | loc | 5 | 51.2 MiB | 45.4 MiB | -11.3% | -11.3% … -11.2% | ok |
| compile RSS | dev | cold | text_walks | 5 | 43.0 MiB | 39.0 MiB | -9.3% | -9.4% … -9.0% | ok |
| compile RSS | dev | cold | http_tls | 5 | 81.1 MiB | 71.2 MiB | -12.3% | -12.4% … -12.1% | ok |
| compile RSS | dev | cold | llm_server | 5 | 101.2 MiB | 88.3 MiB | -12.8% | -12.8% … -12.6% | ok |
| compile RSS | dev | edit | 10k | 5 | 82.6 MiB | 75.3 MiB | -8.7% | -9.0% … -8.7% | ok |
| compile RSS | dev | edit | 30k | 5 | 161.5 MiB | 145.8 MiB | -9.8% | -9.8% … -9.7% | ok |
| compile RSS | dev | edit | 100k | 5 | 442.8 MiB | 404.5 MiB | -8.6% | -8.7% … -8.6% | ok |
| compile RSS | dev | edit | sort | 5 | 42.6 MiB | 38.3 MiB | -10.2% | -10.4% … -10.0% | ok |
| compile RSS | dev | edit | map | 5 | 43.7 MiB | 38.8 MiB | -11.2% | -11.4% … -11.0% | ok |
| compile RSS | dev | edit | lru | 5 | 44.3 MiB | 39.5 MiB | -10.8% | -10.9% … -10.6% | ok |
| compile RSS | dev | edit | trees | 5 | 41.4 MiB | 37.2 MiB | -9.9% | -10.3% … -9.9% | ok |
| compile RSS | dev | edit | json | 5 | 45.2 MiB | 39.7 MiB | -12.2% | -12.2% … -12.1% | ok |
| compile RSS | dev | edit | sieve | 5 | 41.2 MiB | 37.2 MiB | -9.8% | -10.2% … -9.5% | ok |
| compile RSS | dev | edit | set | 5 | 42.9 MiB | 38.7 MiB | -9.8% | -9.9% … -9.6% | ok |
| compile RSS | dev | edit | lox | 5 | 54.4 MiB | 47.4 MiB | -12.9% | -13.0% … -12.8% | ok |
| compile RSS | dev | edit | loc | 5 | 50.0 MiB | 44.1 MiB | -11.9% | -12.0% … -11.9% | ok |
| compile RSS | dev | edit | text_walks | 5 | 42.0 MiB | 37.7 MiB | -10.1% | -10.4% … -10.0% | ok |
| compile RSS | dev | edit | http_tls | 5 | 80.0 MiB | 69.7 MiB | -12.8% | -13.0% … -12.7% | ok |
| compile RSS | dev | edit | llm_server | 5 | 100.0 MiB | 86.9 MiB | -13.1% | -13.2% … -12.9% | ok |
| compile RSS | release | cold | 10k | 5 | 92.3 MiB | 80.5 MiB | -12.8% | -12.9% … -12.8% | ok |
| compile RSS | release | cold | 30k | 5 | 180.4 MiB | 151.1 MiB | -16.2% | -16.3% … -16.2% | ok |
| compile RSS | release | cold | 100k | 5 | 494.3 MiB | 411.3 MiB | -16.8% | -16.8% … -16.8% | ok |
| compile RSS | release | cold | sort | 5 | 45.4 MiB | 39.9 MiB | -12.1% | -12.3% … -12.0% | ok |
| compile RSS | release | cold | map | 5 | 46.9 MiB | 41.2 MiB | -12.2% | -12.5% … -11.9% | ok |
| compile RSS | release | cold | lru | 5 | 48.6 MiB | 43.4 MiB | -10.7% | -10.8% … -10.6% | ok |
| compile RSS | release | cold | trees | 5 | 43.4 MiB | 39.2 MiB | -9.6% | -10.1% … -9.2% | ok |
| compile RSS | release | cold | json | 5 | 48.5 MiB | 43.5 MiB | -10.2% | -10.8% … -10.1% | ok |
| compile RSS | release | cold | sieve | 5 | 44.2 MiB | 39.5 MiB | -10.4% | -10.7% … -10.3% | ok |
| compile RSS | release | cold | set | 5 | 46.5 MiB | 41.5 MiB | -10.8% | -10.9% … -10.7% | ok |
| compile RSS | release | cold | lox | 5 | 63.4 MiB | 54.4 MiB | -14.3% | -14.3% … -14.0% | ok |
| compile RSS | release | cold | loc | 5 | 54.4 MiB | 50.4 MiB | -7.4% | -7.6% … -7.3% | ok |
| compile RSS | release | cold | text_walks | 5 | 44.9 MiB | 40.5 MiB | -9.9% | -10.0% … -9.8% | ok |
| compile RSS | release | cold | http_tls | 5 | 92.7 MiB | 78.5 MiB | -15.4% | -15.5% … -15.3% | ok |
| compile RSS | release | cold | llm_server | 5 | 121.5 MiB | 99.4 MiB | -18.2% | -18.3% … -18.2% | ok |
| compile RSS | release | edit | 10k | 5 | 91.2 MiB | 79.2 MiB | -13.1% | -13.3% … -13.1% | ok |
| compile RSS | release | edit | 30k | 5 | 179.3 MiB | 149.6 MiB | -16.6% | -16.6% … -16.6% | ok |
| compile RSS | release | edit | 100k | 5 | 493.2 MiB | 410.1 MiB | -16.9% | -16.9% … -16.8% | ok |
| compile RSS | release | edit | sort | 5 | 44.5 MiB | 38.7 MiB | -13.0% | -13.4% … -12.8% | ok |
| compile RSS | release | edit | map | 5 | 45.8 MiB | 41.2 MiB | -10.1% | -10.4% … -9.9% | ok |
| compile RSS | release | edit | lru | 5 | 47.5 MiB | 42.1 MiB | -11.4% | -11.5% … -11.2% | ok |
| compile RSS | release | edit | trees | 5 | 42.3 MiB | 37.9 MiB | -10.4% | -10.5% … -10.0% | ok |
| compile RSS | release | edit | json | 5 | 47.5 MiB | 41.9 MiB | -11.9% | -12.2% … -11.7% | ok |
| compile RSS | release | edit | sieve | 5 | 43.2 MiB | 38.3 MiB | -11.2% | -11.5% … -11.1% | ok |
| compile RSS | release | edit | set | 5 | 45.5 MiB | 40.3 MiB | -11.2% | -11.4% … -11.1% | ok |
| compile RSS | release | edit | lox | 5 | 62.4 MiB | 53.9 MiB | -13.7% | -13.8% … -13.6% | ok |
| compile RSS | release | edit | loc | 5 | 53.4 MiB | 49.1 MiB | -7.9% | -8.1% … -7.5% | ok |
| compile RSS | release | edit | text_walks | 5 | 44.0 MiB | 39.3 MiB | -10.8% | -10.8% … -10.6% | ok |
| compile RSS | release | edit | http_tls | 5 | 92.8 MiB | 81.0 MiB | -12.7% | -12.8% … -12.6% | ok |
| compile RSS | release | edit | llm_server | 5 | 120.3 MiB | 98.6 MiB | -18.1% | -18.1% … -18.0% | ok |
| runtime CPU | dev | — | sort-main | 5 | 3,907.2 ms | 3,023.8 ms | -22.6% | -23.1% … -19.4% | ok |
| runtime CPU | dev | — | map-main | 5 | 1,483.3 ms | 1,384.7 ms | -7.0% | -7.8% … -6.4% | ok |
| runtime CPU | dev | — | lru-main | 5 | 2,269.2 ms | 1,887.4 ms | -16.8% | -17.0% … -16.7% | ok |
| runtime CPU | dev | — | trees-main | 5 | 2,773.8 ms | 1,608.8 ms | -42.0% | -42.2% … -41.3% | ok |
| runtime CPU | dev | — | json-main | 5 | 1,416.0 ms | 1,097.3 ms | -22.9% | -23.2% … -22.1% | ok |
| runtime CPU | dev | — | sieve-main | 5 | 3,081.8 ms | 1,842.8 ms | -40.2% | -41.5% … -39.7% | ok |
| runtime CPU | dev | — | set-main | 5 | 1,289.2 ms | 1,252.8 ms | -3.0% | -4.4% … -2.2% | ok |
| runtime CPU | dev | — | lox/binary_trees/smoke | 5 | 61.6 ms | 51.7 ms | -16.0% | -17.5% … -15.7% | ok |
| runtime CPU | dev | — | lox/equality/smoke | 5 | 57.5 ms | 46.9 ms | -18.6% | -19.8% … -6.5% | ok |
| runtime CPU | dev | — | lox/fib/smoke | 5 | 78.6 ms | 64.0 ms | -18.5% | -19.8% … -17.8% | ok |
| runtime CPU | dev | — | lox/instantiation/smoke | 5 | 119.1 ms | 96.8 ms | -17.9% | -20.1% … -16.8% | ok |
| runtime CPU | dev | — | lox/invocation/smoke | 5 | 108.3 ms | 87.5 ms | -18.8% | -24.0% … -18.4% | ok |
| runtime CPU | dev | — | lox/method_call/smoke | 5 | 182.9 ms | 153.4 ms | -16.1% | -17.7% … -13.8% | ok |
| runtime CPU | dev | — | lox/properties/smoke | 5 | 125.3 ms | 105.3 ms | -15.9% | -18.2% … -15.6% | ok |
| runtime CPU | dev | — | lox/string_equality/smoke | 5 | 1,056.2 ms | 975.9 ms | -7.5% | -8.2% … -3.9% | ok |
| runtime CPU | dev | — | lox/trees/smoke | 5 | 104.0 ms | 85.7 ms | -17.6% | -19.3% … -16.3% | ok |
| runtime CPU | dev | — | lox/zoo/smoke | 5 | 55.0 ms | 45.3 ms | -17.1% | -21.0% … -16.7% | ok |
| runtime CPU | dev | — | lox/zoo_batch/smoke | 5 | 103.4 ms | 105.7 ms | +1.9% | -3.6% … +3.0% | ok |
| runtime CPU | dev | — | loc/5000 | 5 | 1,626.2 ms | 1,275.7 ms | -21.6% | -22.0% … -21.1% | ok |
| runtime CPU | dev | — | text_walks/lines | 5 | 745.1 ms | 782.7 ms | +5.6% | +4.5% … +59.3% | over, close |
| runtime CPU | dev | — | text_walks/split | 5 | 1,433.6 ms | 1,488.4 ms | +3.9% | +3.3% … +5.1% | ok, close |
| runtime CPU | dev | — | text_walks/words | 5 | 1,541.2 ms | 1,136.2 ms | -26.1% | -26.4% … -24.9% | ok |
| runtime CPU | dev | — | build_scale/10k | 5 | 1.7 ms | 1.5 ms | -10.6% | -13.1% … +53.0% | ok |
| runtime CPU | dev | — | build_scale/100k | 5 | 13.6 ms | 11.7 ms | -15.1% | -17.3% … -12.0% | ok |
| runtime CPU | release | — | sort-main | 5 | 866.5 ms | 810.2 ms | -6.5% | -6.8% … -4.4% | ok |
| runtime CPU | release | — | map-main | 5 | 591.2 ms | 435.4 ms | -26.6% | -28.2% … -23.1% | ok |
| runtime CPU | release | — | lru-main | 5 | 662.2 ms | 601.1 ms | -9.4% | -9.7% … -8.3% | ok |
| runtime CPU | release | — | trees-main | 5 | 1,231.0 ms | 860.4 ms | -30.2% | -31.4% … -28.2% | ok |
| runtime CPU | release | — | json-main | 5 | 559.4 ms | 388.3 ms | -31.0% | -31.9% … -28.2% | ok |
| runtime CPU | release | — | sieve-main | 5 | 1,348.8 ms | 1,240.3 ms | -8.0% | -9.7% … -7.1% | ok |
| runtime CPU | release | — | set-main | 5 | 423.8 ms | 342.6 ms | -18.1% | -20.7% … -16.9% | ok |
| runtime CPU | release | — | lox/binary_trees/smoke | 5 | 18.1 ms | 16.5 ms | -8.7% | -9.3% … +3.1% | ok |
| runtime CPU | release | — | lox/equality/smoke | 5 | 25.6 ms | 22.8 ms | -11.2% | -13.3% … -9.3% | ok |
| runtime CPU | release | — | lox/fib/smoke | 5 | 23.0 ms | 23.6 ms | +1.7% | +1.1% … +6.7% | ok |
| runtime CPU | release | — | lox/instantiation/smoke | 5 | 26.6 ms | 26.7 ms | -0.3% | -2.1% … +3.4% | ok |
| runtime CPU | release | — | lox/invocation/smoke | 5 | 26.0 ms | 24.4 ms | -6.6% | -7.4% … -5.3% | ok |
| runtime CPU | release | — | lox/method_call/smoke | 5 | 50.0 ms | 46.4 ms | -8.8% | -9.3% … -3.9% | ok |
| runtime CPU | release | — | lox/properties/smoke | 5 | 33.2 ms | 31.0 ms | -7.0% | -14.0% … -4.8% | ok |
| runtime CPU | release | — | lox/string_equality/smoke | 5 | 399.9 ms | 383.7 ms | -4.0% | -5.8% … -3.0% | ok |
| runtime CPU | release | — | lox/trees/smoke | 5 | 33.9 ms | 28.1 ms | -17.5% | -17.6% … -14.6% | ok |
| runtime CPU | release | — | lox/zoo/smoke | 5 | 14.7 ms | 14.3 ms | -2.7% | -7.7% … +0.4% | ok |
| runtime CPU | release | — | lox/zoo_batch/smoke | 5 | 102.3 ms | 102.3 ms | +0.0% | -2.1% … +0.8% | ok |
| runtime CPU | release | — | loc/5000 | 5 | 464.8 ms | 420.4 ms | -9.6% | -10.0% … -7.2% | ok |
| runtime CPU | release | — | text_walks/lines | 5 | 314.3 ms | 263.4 ms | -16.2% | -18.5% … -15.3% | ok |
| runtime CPU | release | — | text_walks/split | 5 | 457.9 ms | 380.5 ms | -16.5% | -18.5% … -15.9% | ok |
| runtime CPU | release | — | text_walks/words | 5 | 636.8 ms | 525.4 ms | -17.6% | -18.0% … -14.6% | ok |
| runtime CPU | release | — | build_scale/10k | 5 | 1.1 ms | 0.8 ms | -26.2% | -30.1% … -18.8% | ok |
| runtime CPU | release | — | build_scale/100k | 5 | 8.4 ms | 5.5 ms | -36.1% | -40.5% … -32.3% | ok |
| runtime RSS | dev | — | sort-main | 5 | 126.2 MiB | 126.2 MiB | +0.0% | -4.4% … +3.2% | ok |
| runtime RSS | dev | — | map-main | 5 | 83.8 MiB | 83.8 MiB | -0.0% | -0.0% … -0.0% | ok |
| runtime RSS | dev | — | lru-main | 5 | 12.2 MiB | 12.2 MiB | +0.2% | +0.2% … +0.2% | ok |
| runtime RSS | dev | — | trees-main | 5 | 34.2 MiB | 34.2 MiB | +0.0% | -0.0% … +0.0% | ok |
| runtime RSS | dev | — | json-main | 5 | 180.1 MiB | 174.2 MiB | -3.3% | -3.3% … -2.7% | ok |
| runtime RSS | dev | — | sieve-main | 5 | 48.2 MiB | 48.2 MiB | -0.0% | -0.0% … -0.0% | ok |
| runtime RSS | dev | — | set-main | 5 | 48.2 MiB | 48.2 MiB | -0.0% | -0.3% … -0.0% | ok |
| runtime RSS | dev | — | lox/binary_trees/smoke | 5 | 4.8 MiB | 4.6 MiB | -3.4% | -3.4% … -3.3% | ok |
| runtime RSS | dev | — | lox/equality/smoke | 5 | 4.6 MiB | 4.5 MiB | -3.5% | -3.5% … -3.4% | ok |
| runtime RSS | dev | — | lox/fib/smoke | 5 | 4.8 MiB | 4.7 MiB | -2.9% | -2.9% … -2.8% | ok |
| runtime RSS | dev | — | lox/instantiation/smoke | 5 | 4.6 MiB | 4.5 MiB | -3.5% | -3.5% … -3.4% | ok |
| runtime RSS | dev | — | lox/invocation/smoke | 5 | 4.6 MiB | 4.5 MiB | -3.5% | -3.5% … -3.4% | ok |
| runtime RSS | dev | — | lox/method_call/smoke | 5 | 4.6 MiB | 4.5 MiB | -3.4% | -3.5% … -3.4% | ok |
| runtime RSS | dev | — | lox/properties/smoke | 5 | 6.6 MiB | 6.5 MiB | -2.4% | -2.4% … -2.4% | ok |
| runtime RSS | dev | — | lox/string_equality/smoke | 5 | 6.6 MiB | 6.5 MiB | -2.4% | -2.5% … -2.4% | ok |
| runtime RSS | dev | — | lox/trees/smoke | 5 | 8.8 MiB | 8.6 MiB | -1.6% | -1.6% … -1.6% | ok |
| runtime RSS | dev | — | lox/zoo/smoke | 5 | 4.7 MiB | 4.5 MiB | -3.4% | -3.4% … -3.3% | ok |
| runtime RSS | dev | — | lox/zoo_batch/smoke | 5 | 4.7 MiB | 4.5 MiB | -3.3% | -3.3% … -3.3% | ok |
| runtime RSS | dev | — | loc/5000 | 5 | 4.5 MiB | 4.5 MiB | -0.3% | -0.4% … -0.3% | ok |
| runtime RSS | dev | — | text_walks/lines | 5 | 54.4 MiB | 54.4 MiB | +0.0% | -0.0% … +0.0% | ok |
| runtime RSS | dev | — | text_walks/split | 5 | 54.4 MiB | 54.4 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | dev | — | text_walks/words | 5 | 54.4 MiB | 54.4 MiB | +0.0% | -0.0% … +0.0% | ok |
| runtime RSS | dev | — | build_scale/10k | 5 | 3.4 MiB | 3.1 MiB | -8.9% | -8.9% … -8.8% | ok |
| runtime RSS | dev | — | build_scale/100k | 5 | 12.8 MiB | 9.9 MiB | -22.8% | -22.8% … -22.7% | ok |
| runtime RSS | release | — | sort-main | 5 | 126.2 MiB | 126.2 MiB | -0.0% | -0.0% … +4.6% | ok |
| runtime RSS | release | — | map-main | 5 | 84.2 MiB | 84.2 MiB | -0.0% | -0.0% … +0.0% | ok |
| runtime RSS | release | — | lru-main | 5 | 12.2 MiB | 12.2 MiB | -0.2% | -0.2% … -0.2% | ok |
| runtime RSS | release | — | trees-main | 5 | 34.2 MiB | 34.2 MiB | -0.0% | -0.0% … -0.0% | ok |
| runtime RSS | release | — | json-main | 5 | 180.1 MiB | 176.1 MiB | -2.2% | -2.3% … -2.2% | ok |
| runtime RSS | release | — | sieve-main | 5 | 48.2 MiB | 48.2 MiB | +0.0% | -0.0% … +0.0% | ok |
| runtime RSS | release | — | set-main | 5 | 50.2 MiB | 50.2 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | release | — | lox/binary_trees/smoke | 5 | 4.5 MiB | 4.4 MiB | -3.0% | -3.0% … -3.0% | ok |
| runtime RSS | release | — | lox/equality/smoke | 5 | 4.5 MiB | 4.4 MiB | -3.1% | -3.1% … -3.0% | ok |
| runtime RSS | release | — | lox/fib/smoke | 5 | 4.5 MiB | 4.5 MiB | -1.2% | -1.3% … -1.1% | ok |
| runtime RSS | release | — | lox/instantiation/smoke | 5 | 4.5 MiB | 4.4 MiB | -3.0% | -3.1% … -3.0% | ok |
| runtime RSS | release | — | lox/invocation/smoke | 5 | 4.5 MiB | 4.4 MiB | -3.0% | -3.2% … -3.0% | ok |
| runtime RSS | release | — | lox/method_call/smoke | 5 | 4.5 MiB | 4.4 MiB | -3.0% | -3.0% … -3.0% | ok |
| runtime RSS | release | — | lox/properties/smoke | 5 | 6.5 MiB | 6.4 MiB | -2.2% | -2.2% … -2.1% | ok |
| runtime RSS | release | — | lox/string_equality/smoke | 5 | 6.5 MiB | 6.4 MiB | -2.2% | -2.2% … -2.1% | ok |
| runtime RSS | release | — | lox/trees/smoke | 5 | 8.5 MiB | 8.4 MiB | -0.7% | -0.8% … -0.7% | ok |
| runtime RSS | release | — | lox/zoo/smoke | 5 | 4.5 MiB | 4.4 MiB | -2.7% | -2.8% … -2.7% | ok |
| runtime RSS | release | — | lox/zoo_batch/smoke | 5 | 4.5 MiB | 4.4 MiB | -2.6% | -2.8% … -2.6% | ok |
| runtime RSS | release | — | loc/5000 | 5 | 4.4 MiB | 4.4 MiB | +0.2% | +0.1% … +0.2% | ok |
| runtime RSS | release | — | text_walks/lines | 5 | 54.4 MiB | 54.4 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | release | — | text_walks/split | 5 | 54.4 MiB | 54.4 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | release | — | text_walks/words | 5 | 54.4 MiB | 54.5 MiB | +0.0% | +0.0% … +10.3% | ok |
| runtime RSS | release | — | build_scale/10k | 5 | 4.2 MiB | 3.3 MiB | -21.7% | -21.7% … -21.7% | ok |
| runtime RSS | release | — | build_scale/100k | 5 | 21.8 MiB | 11.4 MiB | -47.6% | -47.6% … -47.6% | ok |

## Counters (separate runs)

Base → new medians and paired Δ from separate perf runs, not part of the verdict. [u] marks user-space fallback; different event scopes are not compared.

| Kind | Tier | Cache | Row | Pairs | instructions:u | cycles:u | branch-misses | cache-misses | Status |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| build | dev | cold | 10k | 1 | 656,076,567 → 658,347,566 (+0.3%) | 324,679,636 → 325,605,405 (+0.3%) | 909,500 → 1,094,319 (+20.3%) [u] | 1,744,999 → 2,808,729 (+61.0%) [u] | ok |
| build | dev | edit | 10k | 1 | 560,840,364 → 597,097,550 (+6.5%) | 296,751,255 → 302,815,283 (+2.0%) | 875,466 → 1,052,471 (+20.2%) [u] | 1,823,901 → 2,785,410 (+52.7%) [u] | ok |
| build | release | cold | 10k | 1 | 2,479,530,412 → 1,568,412,345 (-36.7%) | 1,401,900,740 → 687,525,505 (-51.0%) | 11,788,167 → 4,272,926 (-63.8%) [u] | 11,863,800 → 5,743,760 (-51.6%) [u] | ok |
| build | release | edit | 10k | 1 | 2,384,297,678 → 1,507,183,852 (-36.8%) | 1,343,207,318 → 667,213,746 (-50.3%) | 11,827,411 → 4,253,711 (-64.0%) [u] | 11,711,781 → 5,666,966 (-51.6%) [u] | ok |
| build | dev | cold | 30k | 1 | 1,793,334,884 → 1,810,175,994 (+0.9%) | 865,247,504 → 886,775,677 (+2.5%) | 1,748,055 → 2,221,215 (+27.1%) [u] | 4,805,303 → 7,062,965 (+47.0%) [u] | ok |
| build | dev | edit | 30k | 1 | 1,512,140,392 → 1,631,249,919 (+7.9%) | 743,548,806 → 823,625,338 (+10.8%) | 1,648,504 → 2,139,458 (+29.8%) [u] | 4,120,081 → 7,196,924 (+74.7%) [u] | ok |
| build | release | cold | 30k | 1 | 7,212,426,124 → 4,510,688,846 (-37.5%) | 4,005,231,531 → 1,967,661,649 (-50.9%) | 34,396,429 → 11,732,706 (-65.9%) [u] | 34,227,986 → 16,099,248 (-53.0%) [u] | ok |
| build | release | edit | 30k | 1 | 6,931,491,482 → 4,331,808,602 (-37.5%) | 3,907,966,391 → 1,886,084,774 (-51.7%) | 33,882,013 → 11,313,498 (-66.6%) [u] | 33,677,137 → 15,964,114 (-52.6%) [u] | ok |
| build | dev | cold | 100k | 1 | 5,799,898,400 → 5,862,674,131 (+1.1%) | 2,773,346,718 → 2,831,503,939 (+2.1%) | 4,538,463 → 6,096,495 (+34.3%) [u] | 14,510,289 → 22,836,500 (+57.4%) [u] | ok |
| build | dev | edit | 100k | 1 | 4,868,316,066 → 5,272,476,125 (+8.3%) | 2,412,271,407 → 2,631,251,400 (+9.1%) | 4,410,116 → 5,847,530 (+32.6%) [u] | 11,546,533 → 21,848,952 (+89.2%) [u] | ok |
| build | release | cold | 100k | 1 | 23,809,232,321 → 14,825,752,067 (-37.7%) | 13,122,644,963 → 6,336,170,688 (-51.7%) | 111,188,907 → 35,673,029 (-67.9%) [u] | 113,181,072 → 51,763,461 (-54.3%) [u] | ok |
| build | release | edit | 100k | 1 | 22,876,633,244 → 14,235,713,001 (-37.8%) | 12,917,183,564 → 6,146,508,745 (-52.4%) | 111,819,572 → 35,595,864 (-68.2%) [u] | 112,904,144 → 51,924,694 (-54.0%) [u] | ok |
| build | dev | cold | sort | 1 | 88,855,990 → 82,876,945 (-6.7%) | 49,839,852 → 47,761,954 (-4.2%) | 416,041 → 439,561 (+5.7%) [u] | 394,210 → 435,447 (+10.5%) [u] | ok |
| build | dev | edit | sort | 1 | 86,002,257 → 80,099,328 (-6.9%) | 48,349,271 → 46,006,674 (-4.8%) | 394,510 → 416,723 (+5.6%) [u] | 387,752 → 423,453 (+9.2%) [u] | ok |
| build | release | cold | sort | 1 | 114,426,323 → 107,554,744 (-6.0%) | 66,197,532 → 63,139,967 (-4.6%) | 612,631 → 733,071 (+19.7%) [u] | 589,863 → 557,905 (-5.4%) [u] | ok |
| build | release | edit | sort | 1 | 111,570,314 → 104,774,394 (-6.1%) | 64,258,521 → 65,156,718 (+1.4%) | 591,890 → 710,823 (+20.1%) [u] | 575,082 → 582,826 (+1.3%) [u] | ok |
| build | dev | cold | map | 1 | 93,730,700 → 88,554,212 (-5.5%) | 53,455,704 → 51,560,546 (-3.5%) | 453,595 → 475,893 (+4.9%) [u] | 442,408 → 492,597 (+11.3%) [u] | ok |
| build | dev | edit | map | 1 | 91,096,792 → 85,916,553 (-5.7%) | 51,856,358 → 49,822,579 (-3.9%) | 433,537 → 457,828 (+5.6%) [u] | 421,363 → 483,754 (+14.8%) [u] | ok |
| build | release | cold | map | 1 | 143,081,060 → 111,583,464 (-22.0%) | 84,311,932 → 66,999,641 (-20.5%) | 805,265 → 767,843 (-4.6%) [u] | 725,243 → 630,541 (-13.1%) [u] | ok |
| build | release | edit | map | 1 | 140,451,374 → 108,942,093 (-22.4%) | 82,922,285 → 65,468,643 (-21.0%) | 787,245 → 749,868 (-4.7%) [u] | 719,060 → 618,730 (-14.0%) [u] | ok |
| build | dev | cold | lru | 1 | 101,455,745 → 97,298,666 (-4.1%) | 57,982,585 → 56,526,129 (-2.5%) | 493,481 → 525,032 (+6.4%) [u] | 496,638 → 562,009 (+13.2%) [u] | ok |
| build | dev | edit | lru | 1 | 98,253,765 → 94,306,862 (-4.0%) | 56,184,289 → 54,773,556 (-2.5%) | 473,895 → 504,023 (+6.4%) [u] | 493,959 → 552,479 (+11.8%) [u] | ok |
| build | release | cold | lru | 1 | 158,623,221 → 125,874,340 (-20.6%) | 95,873,545 → 76,460,851 (-20.2%) | 931,261 → 901,136 (-3.2%) [u] | 886,184 → 753,157 (-15.0%) [u] | ok |
| build | release | edit | lru | 1 | 155,383,359 → 122,883,266 (-20.9%) | 92,148,947 → 75,021,552 (-18.6%) | 910,295 → 881,336 (-3.2%) [u] | 867,909 → 741,411 (-14.6%) [u] | ok |
| build | dev | cold | trees | 1 | 77,478,588 → 70,186,059 (-9.4%) | 43,813,370 → 39,822,928 (-9.1%) | 355,070 → 354,755 (-0.1%) [u] | 319,938 → 337,136 (+5.4%) [u] | ok |
| build | dev | edit | trees | 1 | 74,608,901 → 67,383,479 (-9.7%) | 41,489,718 → 38,140,816 (-8.1%) | 331,773 → 335,752 (+1.2%) [u] | 305,308 → 319,674 (+4.7%) [u] | ok |
| build | release | cold | trees | 1 | 79,338,777 → 70,860,194 (-10.7%) | 44,249,426 → 40,589,690 (-8.3%) | 371,369 → 375,966 (+1.2%) [u] | 330,412 → 334,659 (+1.3%) [u] | ok |
| build | release | edit | trees | 1 | 76,451,335 → 68,063,617 (-11.0%) | 41,573,985 → 38,956,769 (-6.3%) | 350,912 → 355,702 (+1.4%) [u] | 317,624 → 323,419 (+1.8%) [u] | ok |
| build | dev | cold | json | 1 | 110,195,345 → 107,094,487 (-2.8%) | 62,330,826 → 59,952,366 (-3.8%) | 521,608 → 550,816 (+5.6%) [u] | 517,775 → 554,748 (+7.1%) [u] | ok |
| build | dev | edit | json | 1 | 104,396,295 → 102,484,731 (-1.8%) | 59,595,239 → 57,607,623 (-3.3%) | 494,307 → 525,084 (+6.2%) [u] | 499,496 → 539,704 (+8.0%) [u] | ok |
| build | release | cold | json | 1 | 182,573,432 → 156,382,304 (-14.3%) | 107,555,558 → 86,477,604 (-19.6%) | 1,037,124 → 953,081 (-8.1%) [u] | 889,633 → 768,439 (-13.6%) [u] | ok |
| build | release | edit | json | 1 | 176,782,646 → 151,756,428 (-14.2%) | 104,201,012 → 84,864,783 (-18.6%) | 1,008,465 → 930,136 (-7.8%) [u] | 870,169 → 766,684 (-11.9%) [u] | ok |
| build | dev | cold | sieve | 1 | 78,526,248 → 71,425,831 (-9.0%) | 43,521,083 → 40,453,855 (-7.0%) | 359,277 → 364,272 (+1.4%) [u] | 316,026 → 340,201 (+7.6%) [u] | ok |
| build | dev | edit | sieve | 1 | 75,890,672 → 68,797,140 (-9.3%) | 41,999,910 → 41,208,498 (-1.9%) | 342,224 → 346,078 (+1.1%) [u] | 310,081 → 349,311 (+12.7%) [u] | ok |
| build | release | cold | sieve | 1 | 83,974,541 → 73,234,600 (-12.8%) | 47,499,110 → 42,712,037 (-10.1%) | 410,062 → 407,634 (-0.6%) [u] | 343,427 → 353,622 (+3.0%) [u] | ok |
| build | release | edit | sieve | 1 | 81,329,650 → 70,600,666 (-13.2%) | 45,993,502 → 40,948,353 (-11.0%) | 391,415 → 389,493 (-0.5%) [u] | 329,340 → 348,327 (+5.8%) [u] | ok |
| build | dev | cold | set | 1 | 90,707,769 → 85,573,946 (-5.7%) | 51,467,290 → 49,582,962 (-3.7%) | 433,969 → 457,328 (+5.4%) [u] | 432,246 → 473,617 (+9.6%) [u] | ok |
| build | dev | edit | set | 1 | 88,079,127 → 82,936,743 (-5.8%) | 49,807,086 → 47,990,172 (-3.6%) | 413,873 → 436,524 (+5.5%) [u] | 410,221 → 461,812 (+12.6%) [u] | ok |
| build | release | cold | set | 1 | 128,121,813 → 104,957,305 (-18.1%) | 74,662,952 → 63,201,668 (-15.4%) | 708,320 → 713,136 (+0.7%) [u] | 642,579 → 611,424 (-4.8%) [u] | ok |
| build | release | edit | set | 1 | 125,488,737 → 102,318,111 (-18.5%) | 72,991,054 → 61,724,158 (-15.4%) | 689,771 → 695,451 (+0.8%) [u] | 634,361 → 583,597 (-8.0%) [u] | ok |
| build | dev | cold | lox | 1 | 205,031,505 → 211,435,168 (+3.1%) | 119,776,433 → 120,348,327 (+0.5%) | 1,010,962 → 1,108,179 (+9.6%) [u] | 1,095,181 → 1,149,501 (+5.0%) [u] | ok |
| build | dev | edit | lox | 1 | 192,014,520 → 202,390,782 (+5.4%) | 112,715,691 → 116,574,013 (+3.4%) | 962,922 → 1,075,993 (+11.7%) [u] | 1,032,924 → 1,134,259 (+9.8%) [u] | ok |
| build | release | cold | lox | 1 | 473,797,459 → 350,807,602 (-26.0%) | 297,869,929 → 210,507,846 (-29.3%) | 3,027,879 → 2,536,753 (-16.2%) [u] | 2,686,678 → 2,006,411 (-25.3%) [u] | ok |
| build | release | edit | lox | 1 | 460,770,215 → 341,744,426 (-25.8%) | 282,163,803 → 200,719,886 (-28.9%) | 2,984,374 → 2,507,654 (-16.0%) [u] | 2,570,629 → 1,848,314 (-28.1%) [u] | ok |
| build | dev | cold | loc | 1 | 155,621,822 → 159,897,369 (+2.7%) | 91,283,976 → 91,787,104 (+0.6%) | 775,220 → 852,652 (+10.0%) [u] | 858,125 → 908,534 (+5.9%) [u] | ok |
| build | dev | edit | loc | 1 | 149,103,137 → 154,843,701 (+3.9%) | 87,778,808 → 89,400,289 (+1.8%) | 749,264 → 829,491 (+10.7%) [u] | 845,918 → 898,104 (+6.2%) [u] | ok |
| build | release | cold | loc | 1 | 280,634,388 → 266,966,799 (-4.9%) | 169,799,374 → 155,022,642 (-8.7%) | 1,724,008 → 1,892,228 (+9.8%) [u] | 1,719,570 → 1,409,207 (-18.0%) [u] | ok |
| build | release | edit | loc | 1 | 274,110,611 → 261,917,439 (-4.4%) | 165,750,871 → 152,079,635 (-8.2%) | 1,694,027 → 1,859,921 (+9.8%) [u] | 1,699,666 → 1,395,201 (-17.9%) [u] | ok |
| build | dev | cold | text_walks | 1 | 77,159,072 → 74,930,890 (-2.9%) | 44,096,369 → 42,479,567 (-3.7%) | 375,119 → 382,047 (+1.8%) [u] | 359,708 → 371,118 (+3.2%) [u] | ok |
| build | dev | edit | text_walks | 1 | 74,510,919 → 72,287,308 (-3.0%) | 42,699,825 → 41,320,496 (-3.2%) | 355,828 → 364,903 (+2.6%) [u] | 349,782 → 366,846 (+4.9%) [u] | ok |
| build | release | cold | text_walks | 1 | 86,486,882 → 91,609,318 (+5.9%) | 50,544,353 → 52,569,686 (+4.0%) | 447,978 → 549,313 (+22.6%) [u] | 424,090 → 452,528 (+6.7%) [u] | ok |
| build | release | edit | text_walks | 1 | 83,837,959 → 88,966,186 (+6.1%) | 55,297,092 → 51,309,736 (-7.2%) | 431,680 → 530,553 (+22.9%) [u] | 471,942 → 440,013 (-6.8%) [u] | ok |
| build | dev | cold | http_tls | 1 | 569,034,914 → 503,868,778 (-11.5%) | 300,436,687 → 287,118,467 (-4.4%) | 2,382,502 → 2,600,011 (+9.1%) [u] | 2,668,155 → 2,811,746 (+5.4%) [u] | ok |
| build | dev | edit | http_tls | 1 | 535,035,714 → 469,860,737 (-12.2%) | 284,952,873 → 270,691,521 (-5.0%) | 2,210,182 → 2,431,991 (+10.0%) [u] | 2,638,515 → 2,690,538 (+2.0%) [u] | ok |
| build | release | cold | http_tls | 1 | 1,289,628,644 → 944,584,641 (-26.8%) | 765,101,721 → 534,126,542 (-30.2%) | 7,694,775 → 6,522,870 (-15.2%) [u] | 6,949,452 → 4,803,613 (-30.9%) [u] | ok |
| build | release | edit | http_tls | 1 | 1,255,577,546 → 910,545,705 (-27.5%) | 740,193,823 → 515,174,377 (-30.4%) | 7,527,044 → 6,349,415 (-15.6%) [u] | 6,891,011 → 4,680,447 (-32.1%) [u] | ok |
| build | dev | cold | llm_server | 1 | 642,606,186 → 740,024,799 (+15.2%) | 403,585,522 → 432,439,198 (+7.1%) | 3,503,154 → 3,965,850 (+13.2%) [u] | 4,208,896 → 4,468,429 (+6.2%) [u] | ok |
| build | dev | edit | llm_server | 1 | 604,268,076 → 703,035,977 (+16.3%) | 377,891,137 → 416,849,414 (+10.3%) | 3,323,967 → 3,774,716 (+13.6%) [u] | 4,119,585 → 4,464,934 (+8.4%) [u] | ok |
| build | release | cold | llm_server | 1 | 2,040,332,022 → 1,482,380,535 (-27.3%) | 1,268,615,738 → 843,233,827 (-33.5%) | 13,459,789 → 10,639,164 (-21.0%) [u] | 12,395,239 → 7,750,218 (-37.5%) [u] | ok |
| build | release | edit | llm_server | 1 | 2,001,954,829 → 1,445,357,398 (-27.8%) | 1,248,781,643 → 845,917,375 (-32.3%) | 13,293,810 → 10,481,457 (-21.2%) [u] | 12,230,791 → 7,879,709 (-35.6%) [u] | ok |
| run | dev | — | sort-main | 1 | 61,570,546,562 → 30,804,042,216 (-50.0%) | 15,253,637,885 → 11,797,722,333 (-22.7%) | 107,946,111 → 108,116,311 (+0.2%) [u] | 513,525 → 464,162 (-9.6%) [u] | ok |
| run | release | — | sort-main | 1 | 15,907,084,175 → 11,868,082,736 (-25.4%) | 3,308,143,828 → 3,101,438,709 (-6.2%) | 17,806,304 → 17,271,801 (-3.0%) [u] | 421,166 → 440,771 (+4.7%) [u] | ok |
| run | dev | — | map-main | 1 | 14,788,140,879 → 9,488,352,596 (-35.8%) | 5,821,050,899 → 5,388,725,333 (-7.4%) | 1,340,518 → 1,972,629 (+47.2%) [u] | 21,838,655 → 21,832,548 (-0.0%) [u] | ok |
| run | release | — | map-main | 1 | 3,526,211,726 → 2,231,365,296 (-36.7%) | 2,287,918,008 → 1,690,625,781 (-26.1%) | 1,326,246 → 1,327,338 (+0.1%) [u] | 21,756,202 → 21,749,513 (-0.0%) [u] | ok |
| run | dev | — | lru-main | 1 | 30,636,816,636 → 19,638,915,901 (-35.9%) | 8,926,454,638 → 7,425,893,416 (-16.8%) | 10,204,087 → 11,831,737 (+16.0%) [u] | 42,075,597 → 38,965,108 (-7.4%) [u] | ok |
| run | release | — | lru-main | 1 | 7,237,667,986 → 5,115,659,431 (-29.3%) | 2,588,281,936 → 2,370,809,683 (-8.4%) | 10,127,768 → 10,164,352 (+0.4%) [u] | 40,353,094 → 40,229,201 (-0.3%) [u] | ok |
| run | dev | — | trees-main | 1 | 33,709,061,043 → 22,865,940,283 (-32.2%) | 10,890,078,905 → 6,328,771,206 (-41.9%) | 2,585,202 → 1,600,306 (-38.1%) [u] | 6,232,812 → 5,215,770 (-16.3%) [u] | ok |
| run | release | — | trees-main | 1 | 20,286,146,155 → 14,741,744,705 (-27.3%) | 4,860,646,125 → 3,431,934,539 (-29.4%) | 1,277,890 → 1,272,590 (-0.4%) [u] | 6,024,353 → 5,105,183 (-15.3%) [u] | ok |
| run | dev | — | json-main | 1 | 23,068,507,706 → 14,139,157,205 (-38.7%) | 5,570,718,561 → 4,236,486,136 (-24.0%) | 4,330,435 → 4,197,615 (-3.1%) [u] | 1,366,558 → 1,079,973 (-21.0%) [u] | ok |
| run | release | — | json-main | 1 | 9,928,879,139 → 5,823,067,432 (-41.4%) | 2,175,670,996 → 1,454,734,925 (-33.1%) | 3,969,952 → 3,835,149 (-3.4%) [u] | 1,165,995 → 1,082,342 (-7.2%) [u] | ok |
| run | dev | — | sieve-main | 1 | 43,673,691,536 → 17,869,790,579 (-59.1%) | 12,133,799,960 → 7,309,415,053 (-39.8%) | 12,615,877 → 12,570,577 (-0.4%) [u] | 41,098,258 → 70,310,787 (+71.1%) [u] | ok |
| run | release | — | sieve-main | 1 | 12,048,049,096 → 8,961,694,268 (-25.6%) | 5,299,810,655 → 4,846,678,026 (-8.5%) | 12,413,973 → 12,513,199 (+0.8%) [u] | 109,778,254 → 110,456,320 (+0.6%) [u] | ok |
| run | dev | — | set-main | 1 | 12,515,937,055 → 8,453,166,964 (-32.5%) | 5,063,786,945 → 4,943,763,477 (-2.4%) | 1,342,110 → 2,146,936 (+60.0%) [u] | 21,332,266 → 21,329,294 (-0.0%) [u] | ok |
| run | release | — | set-main | 1 | 2,881,710,198 → 1,943,451,087 (-32.6%) | 1,628,126,164 → 1,336,804,772 (-17.9%) | 1,330,419 → 1,327,705 (-0.2%) [u] | 21,327,090 → 21,469,362 (+0.7%) [u] | ok |
| run | dev | — | lox/binary_trees/smoke | 1 | 790,192,811 → 576,973,529 (-27.0%) | 241,899,244 → 202,090,358 (-16.5%) | 139,052 → 231,139 (+66.2%) [u] | 62,700 → 52,402 (-16.4%) [u] | ok |
| run | release | — | lox/binary_trees/smoke | 1 | 273,370,441 → 181,904,475 (-33.5%) | 69,725,755 → 63,935,452 (-8.3%) | 75,157 → 107,608 (+43.2%) [u] | 25,381 → 27,336 (+7.7%) [u] | ok |
| run | dev | — | lox/equality/smoke | 1 | 806,835,835 → 537,242,990 (-33.4%) | 226,887,497 → 180,076,489 (-20.6%) | 11,132 → 39,737 (+257.0%) [u] | 17,595 → 15,827 (-10.0%) [u] | ok |
| run | release | — | lox/equality/smoke | 1 | 399,725,076 → 240,702,656 (-39.8%) | 100,303,256 → 88,997,417 (-11.3%) | 16,103 → 14,408 (-10.5%) [u] | 15,038 → 12,921 (-14.1%) [u] | ok |
| run | dev | — | lox/fib/smoke | 1 | 935,192,856 → 668,825,898 (-28.5%) | 309,282,095 → 247,709,574 (-19.9%) | 153,395 → 253,522 (+65.3%) [u] | 41,349 → 42,635 (+3.1%) [u] | ok |
| run | release | — | lox/fib/smoke | 1 | 365,776,793 → 240,531,883 (-34.2%) | 89,870,669 → 91,148,008 (+1.4%) | 36,680 → 148,808 (+305.7%) [u] | 18,775 → 24,414 (+30.0%) [u] | ok |
| run | dev | — | lox/instantiation/smoke | 1 | 1,528,089,234 → 1,227,340,616 (-19.7%) | 463,053,377 → 379,820,082 (-18.0%) | 24,117 → 126,740 (+425.5%) [u] | 20,916 → 24,775 (+18.4%) [u] | ok |
| run | release | — | lox/instantiation/smoke | 1 | 428,108,524 → 330,959,756 (-22.7%) | 100,802,145 → 100,164,320 (-0.6%) | 14,642 → 13,316 (-9.1%) [u] | 16,251 → 13,667 (-15.9%) [u] | ok |
| run | dev | — | lox/invocation/smoke | 1 | 1,368,633,704 → 1,075,036,915 (-21.5%) | 423,495,986 → 340,123,061 (-19.7%) | 23,605 → 68,281 (+189.3%) [u] | 27,433 → 21,141 (-22.9%) [u] | ok |
| run | release | — | lox/invocation/smoke | 1 | 417,620,278 → 307,649,380 (-26.3%) | 101,126,350 → 94,892,990 (-6.2%) | 15,215 → 84,523 (+455.5%) [u] | 16,284 → 14,413 (-11.5%) [u] | ok |
| run | dev | — | lox/method_call/smoke | 1 | 2,319,822,700 → 1,727,361,210 (-25.5%) | 718,909,863 → 605,519,934 (-15.8%) | 223,652 → 551,468 (+146.6%) [u] | 42,544 → 35,079 (-17.5%) [u] | ok |
| run | release | — | lox/method_call/smoke | 1 | 787,399,246 → 525,220,403 (-33.3%) | 196,174,411 → 181,716,614 (-7.4%) | 36,619 → 171,374 (+368.0%) [u] | 18,947 → 16,540 (-12.7%) [u] | ok |
| run | dev | — | lox/properties/smoke | 1 | 1,618,231,416 → 1,235,852,725 (-23.6%) | 494,877,731 → 406,297,635 (-17.9%) | 39,045 → 157,725 (+304.0%) [u] | 26,996 → 25,136 (-6.9%) [u] | ok |
| run | release | — | lox/properties/smoke | 1 | 524,686,242 → 364,336,737 (-30.6%) | 129,037,825 → 122,894,785 (-4.8%) | 21,852 → 90,465 (+314.0%) [u] | 18,385 → 15,706 (-14.6%) [u] | ok |
| run | dev | — | lox/string_equality/smoke | 1 | 15,967,130,487 → 10,782,793,625 (-32.5%) | 4,160,033,538 → 3,825,824,211 (-8.0%) | 256,821 → 231,158 (-10.0%) [u] | 28,862 → 26,663 (-7.6%) [u] | ok |
| run | release | — | lox/string_equality/smoke | 1 | 6,757,769,968 → 4,062,923,264 (-39.9%) | 1,579,801,359 → 1,499,792,191 (-5.1%) | 20,098 → 20,140 (+0.2%) [u] | 19,649 → 17,126 (-12.8%) [u] | ok |
| run | dev | — | lox/trees/smoke | 1 | 1,320,794,441 → 966,598,536 (-26.8%) | 405,193,386 → 337,962,659 (-16.6%) | 136,033 → 237,344 (+74.5%) [u] | 757,879 → 751,202 (-0.9%) [u] | ok |
| run | release | — | lox/trees/smoke | 1 | 475,815,140 → 300,035,989 (-36.9%) | 129,983,210 → 108,682,247 (-16.4%) | 81,015 → 94,191 (+16.3%) [u] | 691,443 → 730,463 (+5.6%) [u] | ok |
| run | dev | — | lox/zoo/smoke | 1 | 689,773,740 → 524,646,595 (-23.9%) | 214,098,888 → 179,085,542 (-16.4%) | 44,568 → 100,477 (+125.4%) [u] | 23,570 → 23,657 (+0.4%) [u] | ok |
| run | release | — | lox/zoo/smoke | 1 | 228,120,776 → 157,457,235 (-31.0%) | 56,124,536 → 55,123,954 (-1.8%) | 9,764 → 36,695 (+275.8%) [u] | 16,567 → 14,558 (-12.1%) [u] | ok |
| run | dev | — | lox/zoo_batch/smoke | 1 | 1,309,604,443 → 1,215,042,790 (-7.2%) | 406,786,147 → 413,910,882 (+1.8%) | 101,865 → 249,788 (+145.2%) [u] | 27,631 → 28,478 (+3.1%) [u] | ok |
| run | release | — | lox/zoo_batch/smoke | 1 | 1,636,632,365 → 1,157,708,066 (-29.3%) | 402,728,916 → 406,664,381 (+1.0%) | 28,007 → 302,748 (+981.0%) [u] | 20,377 → 15,034 (-26.2%) [u] | ok |
| run | dev | — | loc/5000 | 1 | 27,921,268,550 → 18,271,384,021 (-34.6%) | 6,040,758,647 → 4,657,971,752 (-22.9%) | 624,794 → 807,039 (+29.2%) [u] | 158,396 → 212,072 (+33.9%) [u] | ok |
| run | release | — | loc/5000 | 1 | 7,920,514,133 → 6,925,181,809 (-12.6%) | 1,500,490,478 → 1,330,128,038 (-11.4%) | 437,741 → 412,849 (-5.7%) [u] | 133,787 → 108,210 (-19.1%) [u] | ok |
| run | dev | — | text_walks/lines | 1 | 8,726,229,893 → 8,630,620,023 (-1.1%) | 2,905,988,067 → 3,062,362,130 (+5.4%) | 2,180,270 → 2,289,690 (+5.0%) [u] | 72,441 → 69,814 (-3.6%) [u] | ok |
| run | release | — | text_walks/lines | 1 | 5,265,184,687 → 4,492,224,628 (-14.7%) | 1,214,874,133 → 1,017,653,646 (-16.2%) | 2,363,519 → 2,194,168 (-7.2%) [u] | 57,334 → 52,892 (-7.7%) [u] | ok |
| run | dev | — | text_walks/split | 1 | 15,005,609,850 → 14,397,962,804 (-4.0%) | 5,598,481,143 → 5,836,818,359 (+4.3%) | 3,150,781 → 3,134,768 (-0.5%) [u] | 65,317 → 62,298 (-4.6%) [u] | ok |
| run | release | — | text_walks/split | 1 | 8,394,442,185 → 6,213,701,062 (-26.0%) | 1,774,210,372 → 1,469,392,993 (-17.2%) | 3,159,375 → 3,046,790 (-3.6%) [u] | 56,964 → 51,362 (-9.8%) [u] | ok |
| run | dev | — | text_walks/words | 1 | 27,600,468,081 → 15,127,484,646 (-45.2%) | 6,039,088,952 → 4,445,004,475 (-26.4%) | 7,566,233 → 7,595,852 (+0.4%) [u] | 60,056 → 58,149 (-3.2%) [u] | ok |
| run | release | — | text_walks/words | 1 | 10,088,841,726 → 6,754,290,393 (-33.1%) | 2,473,889,742 → 2,048,155,611 (-17.2%) | 7,574,846 → 7,524,640 (-0.7%) [u] | 56,269 → 47,887 (-14.9%) [u] | ok |
| run | dev | — | build_scale/10k | 1 | 17,966,192 → 12,260,033 (-31.8%) | 5,380,555 → 4,612,151 (-14.3%) | 9,212 → 11,458 (+24.4%) [u] | 26,457 → 21,195 (-19.9%) [u] | ok |
| run | release | — | build_scale/10k | 1 | 5,481,628 → 3,246,449 (-40.8%) | 2,941,229 → 1,967,784 (-33.1%) | 17,778 → 19,988 (+12.4%) [u] | 40,823 → 23,653 (-42.1%) [u] | ok |
| run | dev | — | build_scale/100k | 1 | 176,002,723 → 119,267,263 (-32.2%) | 49,079,816 → 42,476,776 (-13.5%) | 50,604 → 76,820 (+51.8%) [u] | 183,002 → 133,307 (-27.2%) [u] | ok |
| run | release | — | build_scale/100k | 1 | 51,621,667 → 29,387,699 (-43.1%) | 25,014,109 → 16,091,053 (-35.7%) | 138,521 → 157,165 (+13.5%) [u] | 330,594 → 158,798 (-52.0%) [u] | ok |
