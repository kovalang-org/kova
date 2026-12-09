# Baseline pair

2026-12-06 00:03 +0800. Base `4f6f273d7` (ReleaseFast, Zig 0.17.1) and new `7617f50ab` (ReleaseFast, Zig 0.17.1), each building its own revision's sources. 3 pairs per row on CPU 5, one measure call per row and tier; the order alternates per pair. CPU is user plus system; compile RSS is the largest process RSS, runtime RSS the program's peak RSS. Δ is the median of per-pair new/base − 1. Verdict: ok ≤ +5%, over above; close: within 2 points of +5% on either side. Bar: no row over +5% and no median increase across rows.

Load average (1 min): 16.97 at start, 21.24 at end, 11.7–22.1 across chunks.

## Summary

| Stat | Tier | Cache | Rows | Over | Close | Median Δ across rows | Bar |
| --- | --- | --- | --- | --- | --- | --- | --- |
| compile CPU | dev | cold | 15 | 1 | 4 | +1.0% | not met |
| compile CPU | dev | edit | 15 | 3 | 3 | +2.0% | not met |
| compile CPU | release | cold | 15 | 3 | 2 | -0.9% | not met |
| compile CPU | release | edit | 15 | 2 | 3 | -1.0% | not met |
| compile RSS | dev | cold | 15 | 0 | 0 | +1.8% | not met |
| compile RSS | dev | edit | 15 | 0 | 0 | +1.9% | not met |
| compile RSS | release | cold | 15 | 3 | 1 | +1.6% | not met |
| compile RSS | release | edit | 15 | 3 | 1 | +1.8% | not met |
| runtime CPU | dev | — | 24 | 2 | 1 | -0.3% | not met |
| runtime CPU | release | — | 24 | 3 | 3 | +0.1% | not met |
| runtime RSS | dev | — | 24 | 1 | 0 | +0.0% | not met |
| runtime RSS | release | — | 24 | 0 | 0 | -0.5% | met |

## Rows

| Stat | Tier | Cache | Row | Pairs | Base median | New median | Median Δ | Δ range | Verdict |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| compile CPU | dev | cold | 10k | 3 | 126.0 ms | 128.5 ms | +3.1% | -5.0% … +5.0% | ok, close |
| compile CPU | dev | cold | 30k | 3 | 318.7 ms | 329.3 ms | +3.3% | -0.6% … +5.8% | ok, close |
| compile CPU | dev | cold | 100k | 3 | 937.7 ms | 996.7 ms | +2.6% | +1.3% … +8.4% | ok |
| compile CPU | dev | cold | sort | 3 | 38.1 ms | 35.5 ms | -7.5% | -7.6% … -5.8% | ok |
| compile CPU | dev | cold | map | 3 | 39.5 ms | 40.9 ms | +3.5% | -5.6% … +9.8% | ok, close |
| compile CPU | dev | cold | lru | 3 | 38.8 ms | 42.4 ms | +2.3% | -3.7% … +17.5% | ok |
| compile CPU | dev | cold | trees | 3 | 33.8 ms | 33.6 ms | -0.4% | -9.6% … +12.3% | ok |
| compile CPU | dev | cold | json | 3 | 39.7 ms | 40.6 ms | +6.6% | +2.3% … +19.1% | over, close |
| compile CPU | dev | cold | sieve | 3 | 31.1 ms | 33.7 ms | +1.2% | +0.5% … +8.7% | ok |
| compile CPU | dev | cold | set | 3 | 37.6 ms | 37.1 ms | -2.0% | -4.0% … +7.4% | ok |
| compile CPU | dev | cold | lox | 3 | 69.0 ms | 66.6 ms | -0.9% | -8.7% … +2.3% | ok |
| compile CPU | dev | cold | loc | 3 | 58.0 ms | 54.8 ms | +0.0% | -8.6% … +8.7% | ok |
| compile CPU | dev | cold | text_walks | 3 | 34.9 ms | 34.3 ms | -6.1% | -7.4% … +2.9% | ok |
| compile CPU | dev | cold | http_tls | 3 | 150.5 ms | 141.3 ms | -0.4% | -6.1% … +1.1% | ok |
| compile CPU | dev | cold | llm_server | 3 | 198.6 ms | 201.7 ms | +1.0% | -0.6% … +1.6% | ok |
| compile CPU | dev | edit | 10k | 3 | 116.7 ms | 123.2 ms | +3.0% | -13.2% … +13.6% | ok, close |
| compile CPU | dev | edit | 30k | 3 | 295.9 ms | 295.3 ms | -0.2% | -11.6% … +2.7% | ok |
| compile CPU | dev | edit | 100k | 3 | 814.8 ms | 912.6 ms | +3.8% | -2.0% … +19.7% | ok, close |
| compile CPU | dev | edit | sort | 3 | 37.6 ms | 37.6 ms | -0.2% | -3.0% … +6.4% | ok |
| compile CPU | dev | edit | map | 3 | 39.8 ms | 39.5 ms | -2.2% | -11.4% … +3.2% | ok |
| compile CPU | dev | edit | lru | 3 | 40.1 ms | 39.4 ms | -1.7% | -6.3% … -1.2% | ok |
| compile CPU | dev | edit | trees | 3 | 31.1 ms | 30.4 ms | -2.2% | -15.0% … +51.7% | ok |
| compile CPU | dev | edit | json | 3 | 38.5 ms | 40.5 ms | +8.9% | -4.3% … +30.3% | over |
| compile CPU | dev | edit | sieve | 3 | 33.0 ms | 32.0 ms | -3.2% | -19.4% … +8.9% | ok |
| compile CPU | dev | edit | set | 3 | 32.9 ms | 35.9 ms | +7.6% | -1.4% … +17.3% | over |
| compile CPU | dev | edit | lox | 3 | 63.2 ms | 65.4 ms | +3.5% | -6.8% … +7.3% | ok, close |
| compile CPU | dev | edit | loc | 3 | 55.7 ms | 52.8 ms | +2.4% | -8.9% … +2.9% | ok |
| compile CPU | dev | edit | text_walks | 3 | 30.0 ms | 35.6 ms | +18.6% | +3.4% … +22.1% | over |
| compile CPU | dev | edit | http_tls | 3 | 143.1 ms | 140.0 ms | -3.4% | -6.7% … +8.2% | ok |
| compile CPU | dev | edit | llm_server | 3 | 188.8 ms | 197.0 ms | +2.0% | +0.6% … +6.5% | ok |
| compile CPU | release | cold | 10k | 3 | 429.9 ms | 385.9 ms | -11.2% | -14.8% … +2.4% | ok |
| compile CPU | release | cold | 30k | 3 | 1,203.5 ms | 1,058.1 ms | -11.3% | -19.4% … -8.6% | ok |
| compile CPU | release | cold | 100k | 3 | 3,382.4 ms | 3,138.0 ms | -7.0% | -7.7% … +30.7% | ok |
| compile CPU | release | cold | sort | 3 | 43.8 ms | 43.4 ms | -1.5% | -2.9% … -0.4% | ok |
| compile CPU | release | cold | map | 3 | 49.8 ms | 52.4 ms | +1.8% | -1.6% … +5.3% | ok |
| compile CPU | release | cold | lru | 3 | 56.0 ms | 52.6 ms | -6.1% | -9.2% … +3.7% | ok |
| compile CPU | release | cold | trees | 3 | 33.5 ms | 31.7 ms | -5.3% | -6.3% … +1.9% | ok |
| compile CPU | release | cold | json | 3 | 56.7 ms | 60.6 ms | +6.9% | +4.1% … +7.7% | over, close |
| compile CPU | release | cold | sieve | 3 | 34.8 ms | 35.3 ms | -0.9% | -2.3% … +2.0% | ok |
| compile CPU | release | cold | set | 3 | 44.6 ms | 42.0 ms | -2.0% | -7.4% … +4.5% | ok |
| compile CPU | release | cold | lox | 3 | 132.5 ms | 131.9 ms | -0.4% | -4.1% … +2.4% | ok |
| compile CPU | release | cold | loc | 3 | 81.6 ms | 86.6 ms | +6.2% | -15.1% … +16.8% | over, close |
| compile CPU | release | cold | text_walks | 3 | 34.7 ms | 36.4 ms | +7.3% | -6.2% … +8.2% | over |
| compile CPU | release | cold | http_tls | 3 | 303.5 ms | 304.7 ms | +1.0% | -4.3% … +1.3% | ok |
| compile CPU | release | cold | llm_server | 3 | 488.3 ms | 507.7 ms | +2.8% | +0.4% … +5.1% | ok |
| compile CPU | release | edit | 10k | 3 | 411.9 ms | 376.2 ms | -11.9% | -11.9% … -6.7% | ok |
| compile CPU | release | edit | 30k | 3 | 1,175.9 ms | 1,056.9 ms | -11.4% | -13.7% … -8.4% | ok |
| compile CPU | release | edit | 100k | 3 | 3,310.2 ms | 3,064.4 ms | -6.1% | -8.3% … +27.7% | ok |
| compile CPU | release | edit | sort | 3 | 42.1 ms | 43.8 ms | +4.2% | +0.7% … +8.6% | ok, close |
| compile CPU | release | edit | map | 3 | 49.3 ms | 46.8 ms | -5.1% | -16.4% … +0.3% | ok |
| compile CPU | release | edit | lru | 3 | 55.5 ms | 48.8 ms | -10.8% | -14.5% … -3.3% | ok |
| compile CPU | release | edit | trees | 3 | 32.2 ms | 33.4 ms | +4.5% | -21.2% … +8.3% | ok, close |
| compile CPU | release | edit | json | 3 | 54.1 ms | 58.1 ms | +7.3% | -6.7% … +8.4% | over |
| compile CPU | release | edit | sieve | 3 | 34.3 ms | 34.2 ms | +0.6% | -3.1% … +9.1% | ok |
| compile CPU | release | edit | set | 3 | 41.1 ms | 44.0 ms | +6.9% | +1.7% … +15.3% | over, close |
| compile CPU | release | edit | lox | 3 | 125.6 ms | 125.4 ms | -0.5% | -0.8% … -0.2% | ok |
| compile CPU | release | edit | loc | 3 | 82.7 ms | 81.9 ms | -1.2% | -3.1% … +2.9% | ok |
| compile CPU | release | edit | text_walks | 3 | 35.3 ms | 32.9 ms | -9.3% | -10.2% … +5.4% | ok |
| compile CPU | release | edit | http_tls | 3 | 300.1 ms | 297.1 ms | -1.0% | -6.0% … +5.9% | ok |
| compile CPU | release | edit | llm_server | 3 | 493.9 ms | 497.3 ms | -0.4% | -1.8% … +0.9% | ok |
| compile RSS | dev | cold | 10k | 3 | 84.0 MiB | 85.9 MiB | +2.4% | +2.2% … +2.4% | ok |
| compile RSS | dev | cold | 30k | 3 | 162.9 MiB | 163.6 MiB | +0.5% | +0.4% … +0.5% | ok |
| compile RSS | dev | cold | 100k | 3 | 444.2 MiB | 445.9 MiB | +0.4% | +0.4% … +0.4% | ok |
| compile RSS | dev | cold | sort | 3 | 43.8 MiB | 44.7 MiB | +2.1% | +1.5% … +2.2% | ok |
| compile RSS | dev | cold | map | 3 | 45.1 MiB | 46.0 MiB | +2.1% | +1.8% … +2.1% | ok |
| compile RSS | dev | cold | lru | 3 | 45.5 MiB | 46.7 MiB | +2.5% | +2.3% … +2.7% | ok |
| compile RSS | dev | cold | trees | 3 | 42.7 MiB | 43.5 MiB | +1.7% | +1.7% … +1.9% | ok |
| compile RSS | dev | cold | json | 3 | 46.6 MiB | 47.0 MiB | +0.9% | +0.7% … +1.0% | ok |
| compile RSS | dev | cold | sieve | 3 | 42.8 MiB | 43.5 MiB | +1.7% | +1.6% … +2.4% | ok |
| compile RSS | dev | cold | set | 3 | 44.2 MiB | 45.1 MiB | +1.9% | +1.8% … +2.2% | ok |
| compile RSS | dev | cold | lox | 3 | 55.7 MiB | 56.7 MiB | +1.8% | +1.8% … +1.9% | ok |
| compile RSS | dev | cold | loc | 3 | 51.5 MiB | 52.7 MiB | +2.5% | +2.4% … +2.5% | ok |
| compile RSS | dev | cold | text_walks | 3 | 43.4 MiB | 44.3 MiB | +2.3% | +2.2% … +2.8% | ok |
| compile RSS | dev | cold | http_tls | 3 | 81.2 MiB | 82.4 MiB | +1.5% | +1.3% … +1.5% | ok |
| compile RSS | dev | cold | llm_server | 3 | 101.4 MiB | 102.9 MiB | +1.4% | +1.3% … +1.5% | ok |
| compile RSS | dev | edit | 10k | 3 | 83.0 MiB | 85.0 MiB | +2.2% | +2.2% … +2.6% | ok |
| compile RSS | dev | edit | 30k | 3 | 161.9 MiB | 162.7 MiB | +0.4% | +0.4% … +0.5% | ok |
| compile RSS | dev | edit | 100k | 3 | 443.2 MiB | 445.0 MiB | +0.4% | +0.4% … +0.4% | ok |
| compile RSS | dev | edit | sort | 3 | 42.9 MiB | 43.9 MiB | +2.2% | +1.9% … +2.5% | ok |
| compile RSS | dev | edit | map | 3 | 44.1 MiB | 44.9 MiB | +1.8% | +1.8% … +1.9% | ok |
| compile RSS | dev | edit | lru | 3 | 44.6 MiB | 45.8 MiB | +2.6% | +2.5% … +2.8% | ok |
| compile RSS | dev | edit | trees | 3 | 41.8 MiB | 42.5 MiB | +2.0% | +1.8% … +2.0% | ok |
| compile RSS | dev | edit | json | 3 | 45.6 MiB | 46.0 MiB | +0.9% | +0.9% … +1.0% | ok |
| compile RSS | dev | edit | sieve | 3 | 41.7 MiB | 42.5 MiB | +2.0% | +2.0% … +2.1% | ok |
| compile RSS | dev | edit | set | 3 | 43.4 MiB | 44.2 MiB | +1.9% | +1.7% … +2.0% | ok |
| compile RSS | dev | edit | lox | 3 | 54.8 MiB | 55.7 MiB | +1.7% | +1.5% … +1.9% | ok |
| compile RSS | dev | edit | loc | 3 | 50.4 MiB | 51.8 MiB | +2.9% | +2.8% … +2.9% | ok |
| compile RSS | dev | edit | text_walks | 3 | 42.4 MiB | 43.4 MiB | +2.4% | +2.3% … +2.6% | ok |
| compile RSS | dev | edit | http_tls | 3 | 80.2 MiB | 81.2 MiB | +1.2% | +1.2% … +1.3% | ok |
| compile RSS | dev | edit | llm_server | 3 | 100.3 MiB | 102.0 MiB | +1.7% | +1.5% … +1.7% | ok |
| compile RSS | release | cold | 10k | 3 | 92.5 MiB | 97.5 MiB | +5.3% | +5.3% … +5.3% | over, close |
| compile RSS | release | cold | 30k | 3 | 180.7 MiB | 193.4 MiB | +7.0% | +7.0% … +7.1% | over |
| compile RSS | release | cold | 100k | 3 | 494.5 MiB | 534.8 MiB | +8.1% | +8.1% … +8.2% | over |
| compile RSS | release | cold | sort | 3 | 45.7 MiB | 46.5 MiB | +1.8% | +1.6% … +1.9% | ok |
| compile RSS | release | cold | map | 3 | 47.3 MiB | 47.7 MiB | +0.9% | +0.8% … +1.0% | ok |
| compile RSS | release | cold | lru | 3 | 48.9 MiB | 49.2 MiB | +0.7% | +0.6% … +0.8% | ok |
| compile RSS | release | cold | trees | 3 | 43.7 MiB | 44.3 MiB | +1.5% | +1.4% … +1.7% | ok |
| compile RSS | release | cold | json | 3 | 48.8 MiB | 49.6 MiB | +1.6% | +1.0% … +1.7% | ok |
| compile RSS | release | cold | sieve | 3 | 44.5 MiB | 45.5 MiB | +2.4% | +2.2% … +2.4% | ok |
| compile RSS | release | cold | set | 3 | 46.8 MiB | 48.0 MiB | +2.7% | +2.5% … +2.7% | ok |
| compile RSS | release | cold | lox | 3 | 63.7 MiB | 62.7 MiB | -1.6% | -1.7% … -1.5% | ok |
| compile RSS | release | cold | loc | 3 | 54.8 MiB | 55.2 MiB | +0.7% | +0.6% … +0.8% | ok |
| compile RSS | release | cold | text_walks | 3 | 45.2 MiB | 46.3 MiB | +2.4% | +2.2% … +2.5% | ok |
| compile RSS | release | cold | http_tls | 3 | 92.9 MiB | 92.9 MiB | -0.0% | -0.1% … +0.0% | ok |
| compile RSS | release | cold | llm_server | 3 | 121.7 MiB | 120.6 MiB | -0.9% | -0.9% … -0.9% | ok |
| compile RSS | release | edit | 10k | 3 | 91.5 MiB | 96.4 MiB | +5.4% | +5.3% … +5.5% | over, close |
| compile RSS | release | edit | 30k | 3 | 179.8 MiB | 192.4 MiB | +7.0% | +7.0% … +7.0% | over |
| compile RSS | release | edit | 100k | 3 | 493.6 MiB | 533.9 MiB | +8.2% | +8.2% … +8.2% | over |
| compile RSS | release | edit | sort | 3 | 44.7 MiB | 45.6 MiB | +2.1% | +2.0% … +2.2% | ok |
| compile RSS | release | edit | map | 3 | 46.3 MiB | 46.8 MiB | +1.2% | +1.1% … +1.2% | ok |
| compile RSS | release | edit | lru | 3 | 47.8 MiB | 48.3 MiB | +0.8% | +0.5% … +1.0% | ok |
| compile RSS | release | edit | trees | 3 | 42.6 MiB | 43.4 MiB | +1.8% | +1.6% … +2.0% | ok |
| compile RSS | release | edit | json | 3 | 47.9 MiB | 48.5 MiB | +1.2% | +1.0% … +1.2% | ok |
| compile RSS | release | edit | sieve | 3 | 43.5 MiB | 44.4 MiB | +2.0% | +1.9% … +2.3% | ok |
| compile RSS | release | edit | set | 3 | 45.8 MiB | 47.0 MiB | +2.5% | +2.5% … +2.7% | ok |
| compile RSS | release | edit | lox | 3 | 62.8 MiB | 61.9 MiB | -1.4% | -1.5% … -1.3% | ok |
| compile RSS | release | edit | loc | 3 | 53.6 MiB | 54.2 MiB | +0.9% | +0.9% … +1.0% | ok |
| compile RSS | release | edit | text_walks | 3 | 44.3 MiB | 45.5 MiB | +2.7% | +2.6% … +2.8% | ok |
| compile RSS | release | edit | http_tls | 3 | 93.0 MiB | 91.8 MiB | -1.3% | -1.3% … -1.1% | ok |
| compile RSS | release | edit | llm_server | 3 | 120.5 MiB | 119.6 MiB | -0.7% | -0.8% … -0.7% | ok |
| runtime CPU | dev | — | sort-main | 3 | 5,229.2 ms | 4,954.7 ms | +1.8% | -8.3% … +2.3% | ok |
| runtime CPU | dev | — | map-main | 3 | 3,949.8 ms | 3,917.2 ms | +0.3% | -6.8% … +3.7% | ok |
| runtime CPU | dev | — | lru-main | 3 | 4,808.2 ms | 4,629.1 ms | -4.2% | -8.1% … +5.3% | ok |
| runtime CPU | dev | — | trees-main | 3 | 3,036.2 ms | 2,990.9 ms | +2.0% | -4.1% … +3.7% | ok |
| runtime CPU | dev | — | json-main | 3 | 1,708.6 ms | 1,807.9 ms | -0.1% | -6.2% … +5.9% | ok |
| runtime CPU | dev | — | sieve-main | 3 | 3,319.0 ms | 3,254.0 ms | -0.4% | -2.2% … +3.9% | ok |
| runtime CPU | dev | — | set-main | 3 | 2,905.2 ms | 2,973.2 ms | +0.9% | -0.9% … +4.2% | ok |
| runtime CPU | dev | — | lox/binary_trees/smoke | 3 | 58.8 ms | 55.5 ms | -0.8% | -5.7% … -0.1% | ok |
| runtime CPU | dev | — | lox/equality/smoke | 3 | 52.2 ms | 49.8 ms | -4.1% | -6.2% … -1.7% | ok |
| runtime CPU | dev | — | lox/fib/smoke | 3 | 70.5 ms | 67.7 ms | -3.3% | -5.4% … -3.1% | ok |
| runtime CPU | dev | — | lox/instantiation/smoke | 3 | 107.8 ms | 107.6 ms | +1.1% | -4.4% … +1.3% | ok |
| runtime CPU | dev | — | lox/invocation/smoke | 3 | 98.2 ms | 100.8 ms | +2.0% | +0.7% … +6.7% | ok |
| runtime CPU | dev | — | lox/method_call/smoke | 3 | 166.2 ms | 162.8 ms | -2.0% | -3.7% … -0.2% | ok |
| runtime CPU | dev | — | lox/properties/smoke | 3 | 120.0 ms | 114.5 ms | -3.1% | -28.7% … -2.0% | ok |
| runtime CPU | dev | — | lox/string_equality/smoke | 3 | 925.1 ms | 923.3 ms | -0.2% | -0.4% … -0.1% | ok |
| runtime CPU | dev | — | lox/trees/smoke | 3 | 119.9 ms | 122.3 ms | +2.0% | -5.4% … +3.8% | ok |
| runtime CPU | dev | — | lox/zoo/smoke | 3 | 49.3 ms | 48.7 ms | -1.7% | -9.6% … -1.2% | ok |
| runtime CPU | dev | — | lox/zoo_batch/smoke | 3 | 104.7 ms | 105.0 ms | -0.7% | -1.9% … +4.1% | ok |
| runtime CPU | dev | — | loc/5000 | 3 | 1,436.0 ms | 1,439.5 ms | +0.2% | -2.5% … +1.0% | ok |
| runtime CPU | dev | — | text_walks/lines | 3 | 823.0 ms | 929.7 ms | +9.5% | +5.8% … +15.9% | over |
| runtime CPU | dev | — | text_walks/split | 3 | 1,450.1 ms | 1,534.3 ms | +5.0% | +4.5% … +5.8% | over, close |
| runtime CPU | dev | — | text_walks/words | 3 | 1,540.3 ms | 1,430.0 ms | -7.2% | -13.8% … -0.4% | ok |
| runtime CPU | dev | — | build_scale/10k | 3 | 4.1 ms | 3.1 ms | -23.0% | -24.2% … +67.9% | ok |
| runtime CPU | dev | — | build_scale/100k | 3 | 13.2 ms | 13.5 ms | -0.7% | -13.2% … +1.8% | ok |
| runtime CPU | release | — | sort-main | 3 | 1,473.7 ms | 1,538.1 ms | +4.4% | -2.5% … +26.4% | ok, close |
| runtime CPU | release | — | map-main | 3 | 1,935.5 ms | 1,982.7 ms | -5.2% | -10.6% … +4.7% | ok |
| runtime CPU | release | — | lru-main | 3 | 2,434.5 ms | 2,477.1 ms | +1.8% | -1.5% … +3.5% | ok |
| runtime CPU | release | — | trees-main | 3 | 1,610.0 ms | 1,546.0 ms | -1.7% | -8.1% … +2.9% | ok |
| runtime CPU | release | — | json-main | 3 | 795.8 ms | 984.5 ms | +27.1% | -7.9% … +38.5% | over |
| runtime CPU | release | — | sieve-main | 3 | 1,518.0 ms | 1,506.6 ms | +0.2% | -1.2% … +3.2% | ok |
| runtime CPU | release | — | set-main | 3 | 993.2 ms | 1,011.7 ms | +1.9% | -5.3% … +2.8% | ok |
| runtime CPU | release | — | lox/binary_trees/smoke | 3 | 16.2 ms | 16.9 ms | +4.0% | -5.9% … +9.0% | ok, close |
| runtime CPU | release | — | lox/equality/smoke | 3 | 22.9 ms | 22.0 ms | -4.9% | -14.7% … +8.2% | ok |
| runtime CPU | release | — | lox/fib/smoke | 3 | 20.6 ms | 21.6 ms | +4.9% | +3.4% … +18.3% | ok, close |
| runtime CPU | release | — | lox/instantiation/smoke | 3 | 27.6 ms | 27.3 ms | -2.0% | -9.3% … +0.3% | ok |
| runtime CPU | release | — | lox/invocation/smoke | 3 | 27.0 ms | 26.7 ms | -3.9% | -10.2% … +0.9% | ok |
| runtime CPU | release | — | lox/method_call/smoke | 3 | 47.8 ms | 48.1 ms | +0.1% | -5.2% … +3.6% | ok |
| runtime CPU | release | — | lox/properties/smoke | 3 | 33.6 ms | 34.1 ms | +1.6% | -8.6% … +5.7% | ok |
| runtime CPU | release | — | lox/string_equality/smoke | 3 | 355.7 ms | 334.6 ms | -5.0% | -6.5% … -4.8% | ok |
| runtime CPU | release | — | lox/trees/smoke | 3 | 47.8 ms | 37.7 ms | -21.2% | -32.6% … -10.0% | ok |
| runtime CPU | release | — | lox/zoo/smoke | 3 | 13.2 ms | 13.0 ms | -5.0% | -20.5% … +3.0% | ok |
| runtime CPU | release | — | lox/zoo_batch/smoke | 3 | 104.7 ms | 105.7 ms | +2.0% | -2.6% … +4.0% | ok |
| runtime CPU | release | — | loc/5000 | 3 | 430.8 ms | 436.3 ms | +1.3% | +1.3% … +2.5% | ok |
| runtime CPU | release | — | text_walks/lines | 3 | 482.1 ms | 430.3 ms | -3.9% | -12.7% … -3.0% | ok |
| runtime CPU | release | — | text_walks/split | 3 | 607.5 ms | 582.0 ms | -4.3% | -6.8% … -3.6% | ok |
| runtime CPU | release | — | text_walks/words | 3 | 698.8 ms | 728.6 ms | +10.4% | +1.6% … +14.0% | over |
| runtime CPU | release | — | build_scale/10k | 3 | 1.8 ms | 2.0 ms | +8.7% | -38.8% … +43.2% | over |
| runtime CPU | release | — | build_scale/100k | 3 | 7.3 ms | 7.2 ms | -0.5% | -13.9% … +17.4% | ok |
| runtime RSS | dev | — | sort-main | 3 | 116.8 MiB | 116.8 MiB | +0.0% | -0.0% … +0.0% | ok |
| runtime RSS | dev | — | map-main | 3 | 72.6 MiB | 72.6 MiB | +0.0% | +0.0% … +2.8% | ok |
| runtime RSS | dev | — | lru-main | 3 | 10.2 MiB | 10.2 MiB | +0.0% | +0.0% … +5.2% | ok |
| runtime RSS | dev | — | trees-main | 3 | 32.3 MiB | 32.3 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | dev | — | json-main | 3 | 177.8 MiB | 177.8 MiB | +0.0% | -0.0% … +0.0% | ok |
| runtime RSS | dev | — | sieve-main | 3 | 47.9 MiB | 47.9 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | dev | — | set-main | 3 | 46.1 MiB | 46.1 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | dev | — | lox/binary_trees/smoke | 3 | 4.8 MiB | 4.8 MiB | +0.0% | -34.5% … +0.0% | ok |
| runtime RSS | dev | — | lox/equality/smoke | 3 | 4.6 MiB | 4.6 MiB | +0.0% | +0.0% … +0.1% | ok |
| runtime RSS | dev | — | lox/fib/smoke | 3 | 4.8 MiB | 4.8 MiB | +0.0% | +0.0% … +0.1% | ok |
| runtime RSS | dev | — | lox/instantiation/smoke | 3 | 4.6 MiB | 4.6 MiB | +0.0% | +0.0% … +0.1% | ok |
| runtime RSS | dev | — | lox/invocation/smoke | 3 | 4.6 MiB | 4.6 MiB | +0.1% | -0.1% … +0.1% | ok |
| runtime RSS | dev | — | lox/method_call/smoke | 3 | 4.6 MiB | 4.6 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | dev | — | lox/properties/smoke | 3 | 4.6 MiB | 4.6 MiB | +0.0% | +0.0% … +0.1% | ok |
| runtime RSS | dev | — | lox/string_equality/smoke | 3 | 5.2 MiB | 5.2 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | dev | — | lox/trees/smoke | 3 | 7.8 MiB | 7.8 MiB | +0.0% | -0.0% … +0.0% | ok |
| runtime RSS | dev | — | lox/zoo/smoke | 3 | 4.7 MiB | 4.7 MiB | +0.0% | +0.0% … +0.1% | ok |
| runtime RSS | dev | — | lox/zoo_batch/smoke | 3 | 4.7 MiB | 4.7 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | dev | — | loc/5000 | 3 | 4.5 MiB | 4.5 MiB | +0.0% | -0.1% … +0.1% | ok |
| runtime RSS | dev | — | text_walks/lines | 3 | 50.9 MiB | 50.9 MiB | +0.0% | -0.0% … +0.0% | ok |
| runtime RSS | dev | — | text_walks/split | 3 | 50.9 MiB | 50.9 MiB | -0.0% | -0.0% … +0.0% | ok |
| runtime RSS | dev | — | text_walks/words | 3 | 50.9 MiB | 50.9 MiB | -0.1% | -0.1% … +0.0% | ok |
| runtime RSS | dev | — | build_scale/10k | 3 | 1.3 MiB | 1.3 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | dev | — | build_scale/100k | 3 | 10.9 MiB | 13.1 MiB | +19.4% | +0.6% … +19.4% | over |
| runtime RSS | release | — | sort-main | 3 | 116.8 MiB | 116.8 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | release | — | map-main | 3 | 78.1 MiB | 78.1 MiB | +0.0% | -0.0% … +0.7% | ok |
| runtime RSS | release | — | lru-main | 3 | 10.2 MiB | 10.2 MiB | -0.3% | -5.1% … -0.2% | ok |
| runtime RSS | release | — | trees-main | 3 | 32.3 MiB | 32.3 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | release | — | json-main | 3 | 177.7 MiB | 177.8 MiB | +0.1% | +0.0% … +0.1% | ok |
| runtime RSS | release | — | sieve-main | 3 | 47.9 MiB | 47.9 MiB | +0.0% | -0.0% … +0.0% | ok |
| runtime RSS | release | — | set-main | 3 | 46.1 MiB | 46.1 MiB | -0.0% | -2.6% … +0.0% | ok |
| runtime RSS | release | — | lox/binary_trees/smoke | 3 | 4.5 MiB | 4.5 MiB | -0.7% | -0.7% … -0.7% | ok |
| runtime RSS | release | — | lox/equality/smoke | 3 | 4.5 MiB | 4.5 MiB | -0.8% | -0.8% … -0.6% | ok |
| runtime RSS | release | — | lox/fib/smoke | 3 | 4.5 MiB | 4.5 MiB | -0.7% | -0.8% … -0.7% | ok |
| runtime RSS | release | — | lox/instantiation/smoke | 3 | 4.5 MiB | 4.5 MiB | -0.7% | -0.8% … -0.7% | ok |
| runtime RSS | release | — | lox/invocation/smoke | 3 | 4.5 MiB | 4.5 MiB | -0.7% | -0.7% … -0.7% | ok |
| runtime RSS | release | — | lox/method_call/smoke | 3 | 4.5 MiB | 4.5 MiB | -0.8% | -0.8% … -0.8% | ok |
| runtime RSS | release | — | lox/properties/smoke | 3 | 4.5 MiB | 4.4 MiB | -0.7% | -0.8% … -0.6% | ok |
| runtime RSS | release | — | lox/string_equality/smoke | 3 | 5.1 MiB | 5.1 MiB | -0.6% | -0.6% … -0.6% | ok |
| runtime RSS | release | — | lox/trees/smoke | 3 | 7.6 MiB | 7.6 MiB | -0.4% | -0.4% … +1.3% | ok |
| runtime RSS | release | — | lox/zoo/smoke | 3 | 4.5 MiB | 4.5 MiB | -0.6% | -0.7% … -0.6% | ok |
| runtime RSS | release | — | lox/zoo_batch/smoke | 3 | 4.5 MiB | 4.5 MiB | -0.7% | -0.7% … -0.7% | ok |
| runtime RSS | release | — | loc/5000 | 3 | 4.4 MiB | 4.4 MiB | -0.1% | -0.2% … -0.1% | ok |
| runtime RSS | release | — | text_walks/lines | 3 | 50.9 MiB | 50.9 MiB | +0.0% | -0.0% … +0.0% | ok |
| runtime RSS | release | — | text_walks/split | 3 | 50.9 MiB | 50.9 MiB | +0.0% | -0.0% … +0.0% | ok |
| runtime RSS | release | — | text_walks/words | 3 | 50.9 MiB | 50.9 MiB | -0.0% | -0.0% … +0.0% | ok |
| runtime RSS | release | — | build_scale/10k | 3 | 2.1 MiB | 1.8 MiB | -13.0% | -13.0% … -13.0% | ok |
| runtime RSS | release | — | build_scale/100k | 3 | 19.9 MiB | 19.3 MiB | -12.0% | -13.2% … -2.9% | ok |
