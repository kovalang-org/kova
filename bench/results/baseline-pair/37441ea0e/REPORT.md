# Baseline pair

2026-12-06 00:36 +0800. Base `4f6f273d7` (ReleaseFast, Zig 0.17.1) and new `37441ea0e` (ReleaseFast, Zig 0.17.1), each building its own revision's sources. 3 pairs per row on CPU 5, one measure call per row and tier; the order alternates per pair. CPU is user plus system; compile RSS is the largest process RSS, runtime RSS the program's peak RSS. Δ is the median of per-pair new/base − 1. Verdict: ok ≤ +5%, over above; close: within 2 points of +5% on either side. Bar: no row over +5% and no median increase across rows.

Load average (1 min): 6.96 at start, 8.51 at end, 5.4–10.6 across chunks.

## Summary

| Stat | Tier | Cache | Rows | Over | Close | Median Δ across rows | Bar |
| --- | --- | --- | --- | --- | --- | --- | --- |
| compile CPU | dev | cold | 15 | 12 | 2 | +29.0% | not met |
| compile CPU | dev | edit | 15 | 13 | 3 | +25.1% | not met |
| compile CPU | release | cold | 15 | 3 | 0 | -1.4% | not met |
| compile CPU | release | edit | 15 | 3 | 2 | +0.0% | not met |
| compile RSS | dev | cold | 15 | 0 | 0 | -1.4% | met |
| compile RSS | dev | edit | 15 | 0 | 0 | -1.1% | met |
| compile RSS | release | cold | 15 | 2 | 2 | +0.8% | not met |
| compile RSS | release | edit | 15 | 3 | 2 | +0.9% | not met |
| runtime CPU | dev | — | 24 | 16 | 3 | +16.2% | not met |
| runtime CPU | release | — | 24 | 10 | 2 | +1.3% | not met |
| runtime RSS | dev | — | 24 | 0 | 0 | -1.3% | met |
| runtime RSS | release | — | 24 | 0 | 0 | -0.4% | met |

## Rows

| Stat | Tier | Cache | Row | Pairs | Base median | New median | Median Δ | Δ range | Verdict |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| compile CPU | dev | cold | 10k | 3 | 104.8 ms | 141.0 ms | +31.6% | +29.5% … +42.2% | over |
| compile CPU | dev | cold | 30k | 3 | 253.1 ms | 353.2 ms | +39.6% | +39.5% … +40.4% | over |
| compile CPU | dev | cold | 100k | 3 | 798.0 ms | 1,161.4 ms | +45.7% | +41.2% … +48.2% | over |
| compile CPU | dev | cold | sort | 3 | 35.1 ms | 37.2 ms | +4.6% | +0.5% … +29.5% | ok, close |
| compile CPU | dev | cold | map | 3 | 35.5 ms | 29.6 ms | +3.0% | -16.7% … +15.5% | ok, close |
| compile CPU | dev | cold | lru | 3 | 27.0 ms | 31.0 ms | +14.3% | +9.4% … +48.5% | over |
| compile CPU | dev | cold | trees | 3 | 23.8 ms | 23.5 ms | -1.6% | -22.8% … +36.9% | ok |
| compile CPU | dev | cold | json | 3 | 34.8 ms | 43.9 ms | +29.0% | -13.0% … +49.8% | over |
| compile CPU | dev | cold | sieve | 3 | 22.8 ms | 24.6 ms | +7.5% | +3.7% … +14.5% | over |
| compile CPU | dev | cold | set | 3 | 24.2 ms | 29.7 ms | +18.5% | +14.6% … +28.3% | over |
| compile CPU | dev | cold | lox | 3 | 45.4 ms | 62.8 ms | +37.8% | +33.5% … +40.6% | over |
| compile CPU | dev | cold | loc | 3 | 37.0 ms | 47.0 ms | +24.9% | +23.9% … +31.2% | over |
| compile CPU | dev | cold | text_walks | 3 | 22.8 ms | 29.7 ms | +30.6% | -19.4% … +37.3% | over |
| compile CPU | dev | cold | http_tls | 3 | 102.5 ms | 160.5 ms | +56.7% | +44.1% … +74.8% | over |
| compile CPU | dev | cold | llm_server | 3 | 129.4 ms | 201.1 ms | +56.2% | +50.0% … +57.3% | over |
| compile CPU | dev | edit | 10k | 3 | 89.7 ms | 130.1 ms | +46.2% | +33.1% … +46.3% | over |
| compile CPU | dev | edit | 30k | 3 | 222.5 ms | 333.6 ms | +49.9% | +46.9% … +50.9% | over |
| compile CPU | dev | edit | 100k | 3 | 719.8 ms | 1,083.7 ms | +50.6% | +44.4% … +55.9% | over |
| compile CPU | dev | edit | sort | 3 | 33.9 ms | 35.8 ms | +5.5% | +3.6% … +8.3% | over, close |
| compile CPU | dev | edit | map | 3 | 34.7 ms | 31.4 ms | +4.9% | -13.6% … +18.3% | ok, close |
| compile CPU | dev | edit | lru | 3 | 26.4 ms | 30.7 ms | +17.1% | +11.6% … +32.9% | over |
| compile CPU | dev | edit | trees | 3 | 27.9 ms | 29.4 ms | +5.4% | -20.6% … +24.8% | over, close |
| compile CPU | dev | edit | json | 3 | 28.3 ms | 39.9 ms | +31.0% | +28.8% … +45.8% | over |
| compile CPU | dev | edit | sieve | 3 | 22.3 ms | 22.6 ms | +2.7% | -10.0% … +6.7% | ok |
| compile CPU | dev | edit | set | 3 | 24.1 ms | 27.2 ms | +14.6% | +5.4% … +47.5% | over |
| compile CPU | dev | edit | lox | 3 | 43.5 ms | 61.4 ms | +41.0% | +38.0% … +96.6% | over |
| compile CPU | dev | edit | loc | 3 | 36.2 ms | 45.0 ms | +25.1% | +22.7% … +25.9% | over |
| compile CPU | dev | edit | text_walks | 3 | 21.7 ms | 24.2 ms | +14.1% | +2.9% … +62.4% | over |
| compile CPU | dev | edit | http_tls | 3 | 99.8 ms | 173.2 ms | +79.1% | +47.3% … +81.0% | over |
| compile CPU | dev | edit | llm_server | 3 | 122.5 ms | 195.7 ms | +58.6% | +54.5% … +61.1% | over |
| compile CPU | release | cold | 10k | 3 | 325.2 ms | 304.2 ms | -6.4% | -14.3% … -5.8% | ok |
| compile CPU | release | cold | 30k | 3 | 938.3 ms | 862.3 ms | -7.3% | -9.3% … -5.2% | ok |
| compile CPU | release | cold | 100k | 3 | 3,305.8 ms | 3,174.8 ms | -4.0% | -5.0% … -2.4% | ok |
| compile CPU | release | cold | sort | 3 | 37.0 ms | 39.8 ms | +11.9% | -9.0% … +29.3% | over |
| compile CPU | release | cold | map | 3 | 46.9 ms | 43.0 ms | -13.0% | -17.7% … +16.5% | ok |
| compile CPU | release | cold | lru | 3 | 37.0 ms | 35.5 ms | -0.3% | -16.7% … +0.3% | ok |
| compile CPU | release | cold | trees | 3 | 22.5 ms | 23.1 ms | +2.5% | -1.8% … +36.0% | ok |
| compile CPU | release | cold | json | 3 | 40.2 ms | 43.4 ms | +8.7% | +0.3% … +11.0% | over |
| compile CPU | release | cold | sieve | 3 | 24.1 ms | 24.3 ms | +0.8% | -1.1% … +3.6% | ok |
| compile CPU | release | cold | set | 3 | 31.3 ms | 31.4 ms | -1.8% | -13.9% … +3.4% | ok |
| compile CPU | release | cold | lox | 3 | 92.3 ms | 103.6 ms | -1.4% | -7.4% … +12.2% | ok |
| compile CPU | release | cold | loc | 3 | 58.8 ms | 58.5 ms | -0.6% | -1.1% … +1.6% | ok |
| compile CPU | release | cold | text_walks | 3 | 24.9 ms | 32.6 ms | +19.0% | +3.4% … +31.2% | over |
| compile CPU | release | cold | http_tls | 3 | 209.2 ms | 207.7 ms | -2.0% | -22.4% … +3.2% | ok |
| compile CPU | release | cold | llm_server | 3 | 402.4 ms | 346.3 ms | -8.0% | -24.7% … -2.5% | ok |
| compile CPU | release | edit | 10k | 3 | 324.0 ms | 298.9 ms | -7.7% | -9.2% … +3.0% | ok |
| compile CPU | release | edit | 30k | 3 | 899.9 ms | 832.8 ms | -7.6% | -8.2% … -7.5% | ok |
| compile CPU | release | edit | 100k | 3 | 3,180.1 ms | 2,905.7 ms | -2.0% | -23.7% … +26.0% | ok |
| compile CPU | release | edit | sort | 3 | 39.8 ms | 39.5 ms | -3.0% | -3.2% … +1.0% | ok |
| compile CPU | release | edit | map | 3 | 41.0 ms | 44.7 ms | +4.7% | -14.0% … +12.2% | ok, close |
| compile CPU | release | edit | lru | 3 | 36.0 ms | 35.7 ms | -0.8% | -1.1% … +2.7% | ok |
| compile CPU | release | edit | trees | 3 | 20.8 ms | 21.7 ms | +3.4% | +0.8% … +4.5% | ok, close |
| compile CPU | release | edit | json | 3 | 38.1 ms | 39.5 ms | +0.5% | -1.6% … +4.4% | ok |
| compile CPU | release | edit | sieve | 3 | 26.2 ms | 24.1 ms | -9.9% | -18.7% … -0.8% | ok |
| compile CPU | release | edit | set | 3 | 29.8 ms | 29.8 ms | +0.0% | -1.1% … +0.5% | ok |
| compile CPU | release | edit | lox | 3 | 85.6 ms | 90.8 ms | +7.1% | -0.7% … +17.9% | over |
| compile CPU | release | edit | loc | 3 | 59.1 ms | 66.5 ms | +16.6% | -15.2% … +19.0% | over |
| compile CPU | release | edit | text_walks | 3 | 23.4 ms | 30.1 ms | +20.4% | +16.9% … +50.5% | over |
| compile CPU | release | edit | http_tls | 3 | 207.1 ms | 206.4 ms | -0.3% | -2.4% … +15.0% | ok |
| compile CPU | release | edit | llm_server | 3 | 352.9 ms | 338.7 ms | +1.5% | -19.2% … +30.4% | ok |
| compile RSS | dev | cold | 10k | 3 | 85.0 MiB | 82.8 MiB | -2.7% | -3.0% … -2.6% | ok |
| compile RSS | dev | cold | 30k | 3 | 163.8 MiB | 155.5 MiB | -5.1% | -5.2% … -5.1% | ok |
| compile RSS | dev | cold | 100k | 3 | 444.8 MiB | 418.0 MiB | -6.0% | -6.1% … -6.0% | ok |
| compile RSS | dev | cold | sort | 3 | 44.5 MiB | 44.4 MiB | -0.2% | -0.5% … -0.2% | ok |
| compile RSS | dev | cold | map | 3 | 45.7 MiB | 45.1 MiB | -1.4% | -1.7% … -1.1% | ok |
| compile RSS | dev | cold | lru | 3 | 46.2 MiB | 46.7 MiB | +1.0% | +0.6% … +1.3% | ok |
| compile RSS | dev | cold | trees | 3 | 43.3 MiB | 43.0 MiB | -0.8% | -0.9% … -0.6% | ok |
| compile RSS | dev | cold | json | 3 | 47.2 MiB | 46.7 MiB | -1.0% | -1.3% … -0.9% | ok |
| compile RSS | dev | cold | sieve | 3 | 43.3 MiB | 43.3 MiB | +0.1% | -0.1% … +0.2% | ok |
| compile RSS | dev | cold | set | 3 | 44.9 MiB | 45.1 MiB | +0.3% | -0.1% … +0.6% | ok |
| compile RSS | dev | cold | lox | 3 | 56.2 MiB | 54.4 MiB | -3.3% | -3.5% … -3.2% | ok |
| compile RSS | dev | cold | loc | 3 | 52.1 MiB | 51.0 MiB | -2.2% | -2.4% … -2.2% | ok |
| compile RSS | dev | cold | text_walks | 3 | 44.0 MiB | 44.2 MiB | +0.6% | +0.6% … +1.0% | ok |
| compile RSS | dev | cold | http_tls | 3 | 81.8 MiB | 78.6 MiB | -3.9% | -3.9% … -3.8% | ok |
| compile RSS | dev | cold | llm_server | 3 | 101.8 MiB | 96.9 MiB | -4.8% | -4.9% … -4.7% | ok |
| compile RSS | dev | edit | 10k | 3 | 84.0 MiB | 81.7 MiB | -2.6% | -2.7% … -2.6% | ok |
| compile RSS | dev | edit | 30k | 3 | 162.9 MiB | 154.6 MiB | -5.1% | -5.1% … -5.1% | ok |
| compile RSS | dev | edit | 100k | 3 | 443.7 MiB | 417.1 MiB | -6.0% | -6.3% … -6.0% | ok |
| compile RSS | dev | edit | sort | 3 | 43.5 MiB | 43.5 MiB | -0.1% | -0.3% … -0.1% | ok |
| compile RSS | dev | edit | map | 3 | 44.7 MiB | 44.2 MiB | -1.1% | -1.2% … -0.7% | ok |
| compile RSS | dev | edit | lru | 3 | 45.2 MiB | 45.7 MiB | +1.3% | +1.2% … +1.3% | ok |
| compile RSS | dev | edit | trees | 3 | 42.3 MiB | 42.2 MiB | -0.3% | -0.3% … -0.1% | ok |
| compile RSS | dev | edit | json | 3 | 46.1 MiB | 45.9 MiB | -0.4% | -0.5% … -0.3% | ok |
| compile RSS | dev | edit | sieve | 3 | 42.2 MiB | 42.4 MiB | +0.5% | +0.3% … +0.6% | ok |
| compile RSS | dev | edit | set | 3 | 43.9 MiB | 44.2 MiB | +0.8% | +0.7% … +0.9% | ok |
| compile RSS | dev | edit | lox | 3 | 55.3 MiB | 53.6 MiB | -3.1% | -3.3% … -3.1% | ok |
| compile RSS | dev | edit | loc | 3 | 51.0 MiB | 50.0 MiB | -1.8% | -2.2% … -1.7% | ok |
| compile RSS | dev | edit | text_walks | 3 | 42.7 MiB | 43.3 MiB | +1.4% | +1.2% … +1.5% | ok |
| compile RSS | dev | edit | http_tls | 3 | 80.7 MiB | 77.3 MiB | -4.2% | -4.2% … -4.2% | ok |
| compile RSS | dev | edit | llm_server | 3 | 100.7 MiB | 95.7 MiB | -4.9% | -4.9% … -4.8% | ok |
| compile RSS | release | cold | 10k | 3 | 93.5 MiB | 98.2 MiB | +5.0% | +5.0% … +5.1% | ok, close |
| compile RSS | release | cold | 30k | 3 | 181.7 MiB | 194.1 MiB | +6.8% | +6.8% … +6.9% | over, close |
| compile RSS | release | cold | 100k | 3 | 495.2 MiB | 535.3 MiB | +8.1% | +8.1% … +8.1% | over |
| compile RSS | release | cold | sort | 3 | 46.4 MiB | 46.8 MiB | +0.8% | +0.7% … +0.8% | ok |
| compile RSS | release | cold | map | 3 | 47.9 MiB | 48.2 MiB | +0.7% | +0.6% … +0.9% | ok |
| compile RSS | release | cold | lru | 3 | 49.4 MiB | 49.6 MiB | +0.4% | +0.3% … +0.5% | ok |
| compile RSS | release | cold | trees | 3 | 44.2 MiB | 44.5 MiB | +0.6% | +0.3% … +1.0% | ok |
| compile RSS | release | cold | json | 3 | 49.5 MiB | 50.0 MiB | +1.0% | +0.7% … +1.0% | ok |
| compile RSS | release | cold | sieve | 3 | 45.0 MiB | 45.7 MiB | +1.5% | +1.2% … +1.5% | ok |
| compile RSS | release | cold | set | 3 | 47.3 MiB | 48.4 MiB | +2.3% | +2.3% … +2.4% | ok |
| compile RSS | release | cold | lox | 3 | 64.4 MiB | 63.1 MiB | -1.9% | -1.9% … -1.8% | ok |
| compile RSS | release | cold | loc | 3 | 55.5 MiB | 55.4 MiB | -0.2% | -0.2% … +0.1% | ok |
| compile RSS | release | cold | text_walks | 3 | 46.0 MiB | 46.6 MiB | +1.3% | +1.3% … +1.4% | ok |
| compile RSS | release | cold | http_tls | 3 | 93.4 MiB | 93.3 MiB | -0.0% | -0.1% … -0.0% | ok |
| compile RSS | release | cold | llm_server | 3 | 122.1 MiB | 121.0 MiB | -0.9% | -0.9% … -0.8% | ok |
| compile RSS | release | edit | 10k | 3 | 92.5 MiB | 97.3 MiB | +5.1% | +5.1% … +5.1% | over, close |
| compile RSS | release | edit | 30k | 3 | 180.6 MiB | 193.1 MiB | +6.9% | +6.9% … +7.0% | over, close |
| compile RSS | release | edit | 100k | 3 | 494.1 MiB | 534.4 MiB | +8.2% | +8.1% … +8.2% | over |
| compile RSS | release | edit | sort | 3 | 45.3 MiB | 45.9 MiB | +1.2% | +0.9% … +1.5% | ok |
| compile RSS | release | edit | map | 3 | 46.8 MiB | 47.2 MiB | +0.9% | +0.9% … +1.2% | ok |
| compile RSS | release | edit | lru | 3 | 48.5 MiB | 48.7 MiB | +0.4% | +0.4% … +0.4% | ok |
| compile RSS | release | edit | trees | 3 | 43.2 MiB | 43.5 MiB | +0.8% | +0.8% … +1.0% | ok |
| compile RSS | release | edit | json | 3 | 48.5 MiB | 48.9 MiB | +0.7% | +0.4% … +0.8% | ok |
| compile RSS | release | edit | sieve | 3 | 44.0 MiB | 44.5 MiB | +1.3% | +1.1% … +1.3% | ok |
| compile RSS | release | edit | set | 3 | 46.2 MiB | 47.5 MiB | +2.6% | +2.5% … +2.7% | ok |
| compile RSS | release | edit | lox | 3 | 63.4 MiB | 62.2 MiB | -1.9% | -2.0% … -1.7% | ok |
| compile RSS | release | edit | loc | 3 | 54.2 MiB | 54.4 MiB | +0.3% | +0.0% … +0.4% | ok |
| compile RSS | release | edit | text_walks | 3 | 44.9 MiB | 45.8 MiB | +2.0% | +1.8% … +2.2% | ok |
| compile RSS | release | edit | http_tls | 3 | 93.4 MiB | 92.2 MiB | -1.3% | -1.3% … -1.2% | ok |
| compile RSS | release | edit | llm_server | 3 | 120.9 MiB | 119.9 MiB | -0.8% | -0.9% … -0.8% | ok |
| runtime CPU | dev | — | sort-main | 3 | 3,621.1 ms | 3,122.7 ms | -13.8% | -19.5% … -10.8% | ok |
| runtime CPU | dev | — | map-main | 3 | 2,297.9 ms | 2,223.3 ms | -3.7% | -9.6% … -0.8% | ok |
| runtime CPU | dev | — | lru-main | 3 | 3,493.3 ms | 3,613.6 ms | +5.3% | -10.7% … +18.1% | over, close |
| runtime CPU | dev | — | trees-main | 3 | 2,580.2 ms | 2,159.3 ms | -16.3% | -28.2% … -9.1% | ok |
| runtime CPU | dev | — | json-main | 3 | 1,786.3 ms | 1,495.1 ms | -17.9% | -33.6% … -16.3% | ok |
| runtime CPU | dev | — | sieve-main | 3 | 3,009.9 ms | 1,874.8 ms | -37.7% | -38.7% … -36.7% | ok |
| runtime CPU | dev | — | set-main | 3 | 2,176.0 ms | 2,475.3 ms | -0.9% | -5.8% … +16.6% | ok |
| runtime CPU | dev | — | lox/binary_trees/smoke | 3 | 65.2 ms | 80.2 ms | +20.7% | +13.8% … +27.6% | over |
| runtime CPU | dev | — | lox/equality/smoke | 3 | 60.3 ms | 68.9 ms | +13.7% | +13.3% … +14.8% | over |
| runtime CPU | dev | — | lox/fib/smoke | 3 | 114.3 ms | 143.7 ms | +26.4% | +24.4% … +42.4% | over |
| runtime CPU | dev | — | lox/instantiation/smoke | 3 | 118.1 ms | 177.0 ms | +40.9% | +31.3% … +80.7% | over |
| runtime CPU | dev | — | lox/invocation/smoke | 3 | 103.2 ms | 133.9 ms | +34.4% | +15.6% … +34.8% | over |
| runtime CPU | dev | — | lox/method_call/smoke | 3 | 162.2 ms | 222.8 ms | +38.0% | +35.8% … +50.0% | over |
| runtime CPU | dev | — | lox/properties/smoke | 3 | 128.0 ms | 178.6 ms | +34.7% | +22.8% … +49.8% | over |
| runtime CPU | dev | — | lox/string_equality/smoke | 3 | 1,018.5 ms | 1,392.3 ms | +36.7% | +35.7% … +39.1% | over |
| runtime CPU | dev | — | lox/trees/smoke | 3 | 156.6 ms | 207.7 ms | +21.4% | +17.0% … +42.9% | over |
| runtime CPU | dev | — | lox/zoo/smoke | 3 | 83.8 ms | 96.6 ms | +18.6% | +11.8% … +43.2% | over |
| runtime CPU | dev | — | lox/zoo_batch/smoke | 3 | 103.1 ms | 108.9 ms | +5.7% | -2.3% … +15.1% | over, close |
| runtime CPU | dev | — | loc/5000 | 3 | 1,975.9 ms | 2,392.7 ms | +25.8% | -6.6% … +66.2% | over |
| runtime CPU | dev | — | text_walks/lines | 3 | 846.1 ms | 1,135.5 ms | +22.2% | +17.9% … +34.2% | over |
| runtime CPU | dev | — | text_walks/split | 3 | 1,344.9 ms | 1,852.6 ms | +34.5% | +32.5% … +41.7% | over |
| runtime CPU | dev | — | text_walks/words | 3 | 1,549.5 ms | 1,467.3 ms | -5.7% | -8.2% … +1.0% | ok |
| runtime CPU | dev | — | build_scale/10k | 3 | 1.6 ms | 1.6 ms | +0.3% | -17.3% … +3.3% | ok |
| runtime CPU | dev | — | build_scale/100k | 3 | 11.5 ms | 12.3 ms | +5.5% | -19.8% … +7.6% | over, close |
| runtime CPU | release | — | sort-main | 3 | 963.1 ms | 829.0 ms | -14.9% | -29.2% … -9.5% | ok |
| runtime CPU | release | — | map-main | 3 | 824.9 ms | 922.1 ms | +12.6% | +7.1% … +14.0% | over |
| runtime CPU | release | — | lru-main | 3 | 1,988.0 ms | 2,114.2 ms | -4.1% | -4.7% … +6.3% | ok |
| runtime CPU | release | — | trees-main | 3 | 1,344.7 ms | 1,287.1 ms | -6.1% | -13.6% … +2.0% | ok |
| runtime CPU | release | — | json-main | 3 | 804.7 ms | 785.5 ms | +7.6% | -25.5% … +8.4% | over |
| runtime CPU | release | — | sieve-main | 3 | 1,301.2 ms | 1,412.1 ms | +7.6% | -0.4% … +17.2% | over |
| runtime CPU | release | — | set-main | 3 | 789.2 ms | 887.6 ms | +15.1% | +9.6% … +21.8% | over |
| runtime CPU | release | — | lox/binary_trees/smoke | 3 | 21.3 ms | 18.0 ms | -11.6% | -21.5% … -10.3% | ok |
| runtime CPU | release | — | lox/equality/smoke | 3 | 27.0 ms | 23.8 ms | -0.8% | -17.0% … -0.3% | ok |
| runtime CPU | release | — | lox/fib/smoke | 3 | 22.7 ms | 23.0 ms | +1.3% | -37.7% … +4.5% | ok |
| runtime CPU | release | — | lox/instantiation/smoke | 3 | 27.6 ms | 25.4 ms | -1.6% | -18.0% … +12.0% | ok |
| runtime CPU | release | — | lox/invocation/smoke | 3 | 24.7 ms | 26.7 ms | +7.5% | -2.3% … +8.0% | over |
| runtime CPU | release | — | lox/method_call/smoke | 3 | 46.0 ms | 46.8 ms | +4.8% | -4.1% … +6.3% | ok, close |
| runtime CPU | release | — | lox/properties/smoke | 3 | 32.2 ms | 37.2 ms | +0.4% | -4.2% … +27.8% | ok |
| runtime CPU | release | — | lox/string_equality/smoke | 3 | 385.2 ms | 426.1 ms | +10.6% | -4.1% … +24.4% | over |
| runtime CPU | release | — | lox/trees/smoke | 3 | 59.9 ms | 55.2 ms | -12.2% | -14.5% … +23.1% | ok |
| runtime CPU | release | — | lox/zoo/smoke | 3 | 16.0 ms | 20.2 ms | +39.4% | -0.3% … +56.2% | over |
| runtime CPU | release | — | lox/zoo_batch/smoke | 3 | 102.2 ms | 102.8 ms | +1.2% | -2.1% … +2.1% | ok |
| runtime CPU | release | — | loc/5000 | 3 | 751.6 ms | 751.6 ms | +0.2% | -4.9% … +5.7% | ok |
| runtime CPU | release | — | text_walks/lines | 3 | 374.9 ms | 367.0 ms | -2.1% | -12.6% … +3.6% | ok |
| runtime CPU | release | — | text_walks/split | 3 | 477.4 ms | 503.4 ms | +7.4% | +0.6% … +10.6% | over |
| runtime CPU | release | — | text_walks/words | 3 | 633.4 ms | 697.5 ms | +8.0% | +2.4% … +13.8% | over |
| runtime CPU | release | — | build_scale/10k | 3 | 1.2 ms | 1.2 ms | -10.0% | -30.3% … +2.9% | ok |
| runtime CPU | release | — | build_scale/100k | 3 | 8.1 ms | 7.4 ms | +6.3% | -29.5% … +14.7% | over, close |
| runtime RSS | dev | — | sort-main | 3 | 122.7 MiB | 120.8 MiB | -0.0% | -1.6% … +0.0% | ok |
| runtime RSS | dev | — | map-main | 3 | 80.4 MiB | 80.4 MiB | +0.0% | +0.0% … +2.9% | ok |
| runtime RSS | dev | — | lru-main | 3 | 12.2 MiB | 12.2 MiB | +0.2% | +0.2% … +0.2% | ok |
| runtime RSS | dev | — | trees-main | 3 | 34.2 MiB | 34.2 MiB | -0.0% | -0.0% … +0.0% | ok |
| runtime RSS | dev | — | json-main | 3 | 177.8 MiB | 169.9 MiB | -4.5% | -4.5% … +0.5% | ok |
| runtime RSS | dev | — | sieve-main | 3 | 47.9 MiB | 47.9 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | dev | — | set-main | 3 | 48.2 MiB | 48.2 MiB | -0.0% | -0.0% … -0.0% | ok |
| runtime RSS | dev | — | lox/binary_trees/smoke | 3 | 4.8 MiB | 4.7 MiB | -2.5% | -2.5% … -2.4% | ok |
| runtime RSS | dev | — | lox/equality/smoke | 3 | 4.6 MiB | 4.5 MiB | -2.6% | -2.6% … -2.5% | ok |
| runtime RSS | dev | — | lox/fib/smoke | 3 | 4.8 MiB | 4.8 MiB | -0.8% | -0.8% … -0.7% | ok |
| runtime RSS | dev | — | lox/instantiation/smoke | 3 | 4.6 MiB | 4.5 MiB | -2.5% | -2.6% … -2.5% | ok |
| runtime RSS | dev | — | lox/invocation/smoke | 3 | 4.6 MiB | 4.5 MiB | -2.5% | -2.6% … -2.5% | ok |
| runtime RSS | dev | — | lox/method_call/smoke | 3 | 4.6 MiB | 4.5 MiB | -2.5% | -2.6% … -2.5% | ok |
| runtime RSS | dev | — | lox/properties/smoke | 3 | 6.6 MiB | 6.5 MiB | -1.8% | -1.8% … -1.7% | ok |
| runtime RSS | dev | — | lox/string_equality/smoke | 3 | 6.6 MiB | 6.5 MiB | -1.8% | -1.8% … -1.8% | ok |
| runtime RSS | dev | — | lox/trees/smoke | 3 | 8.8 MiB | 8.7 MiB | -0.4% | -0.5% … -0.4% | ok |
| runtime RSS | dev | — | lox/zoo/smoke | 3 | 4.7 MiB | 4.6 MiB | -2.2% | -2.2% … -2.2% | ok |
| runtime RSS | dev | — | lox/zoo_batch/smoke | 3 | 4.7 MiB | 4.6 MiB | -2.2% | -2.2% … -2.2% | ok |
| runtime RSS | dev | — | loc/5000 | 3 | 4.5 MiB | 4.5 MiB | +0.7% | +0.7% … +0.7% | ok |
| runtime RSS | dev | — | text_walks/lines | 3 | 50.9 MiB | 50.9 MiB | +0.0% | -0.0% … +0.0% | ok |
| runtime RSS | dev | — | text_walks/split | 3 | 51.0 MiB | 51.0 MiB | +0.0% | -0.0% … +0.1% | ok |
| runtime RSS | dev | — | text_walks/words | 3 | 51.0 MiB | 51.0 MiB | -0.0% | -0.0% … +0.0% | ok |
| runtime RSS | dev | — | build_scale/10k | 3 | 3.4 MiB | 3.0 MiB | -10.3% | -10.3% … -10.3% | ok |
| runtime RSS | dev | — | build_scale/100k | 3 | 12.8 MiB | 9.8 MiB | -23.4% | -23.4% … -23.4% | ok |
| runtime RSS | release | — | sort-main | 3 | 122.7 MiB | 122.7 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | release | — | map-main | 3 | 82.7 MiB | 82.7 MiB | -0.0% | -0.0% … -0.0% | ok |
| runtime RSS | release | — | lru-main | 3 | 12.2 MiB | 12.2 MiB | -0.2% | -0.2% … -0.2% | ok |
| runtime RSS | release | — | trees-main | 3 | 34.2 MiB | 34.2 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | release | — | json-main | 3 | 177.7 MiB | 177.7 MiB | -0.0% | -0.0% … +0.0% | ok |
| runtime RSS | release | — | sieve-main | 3 | 47.9 MiB | 47.9 MiB | +0.0% | -0.0% … +0.0% | ok |
| runtime RSS | release | — | set-main | 3 | 48.3 MiB | 48.2 MiB | -0.3% | -0.3% … -0.0% | ok |
| runtime RSS | release | — | lox/binary_trees/smoke | 3 | 4.5 MiB | 4.5 MiB | -0.7% | -0.8% … -0.7% | ok |
| runtime RSS | release | — | lox/equality/smoke | 3 | 4.5 MiB | 4.5 MiB | -0.7% | -0.7% … -0.6% | ok |
| runtime RSS | release | — | lox/fib/smoke | 3 | 4.5 MiB | 4.5 MiB | -0.7% | -0.8% … -0.7% | ok |
| runtime RSS | release | — | lox/instantiation/smoke | 3 | 4.5 MiB | 4.5 MiB | -0.7% | -0.7% … -0.7% | ok |
| runtime RSS | release | — | lox/invocation/smoke | 3 | 4.5 MiB | 4.5 MiB | -0.7% | -0.8% … -0.6% | ok |
| runtime RSS | release | — | lox/method_call/smoke | 3 | 4.5 MiB | 4.5 MiB | -0.6% | -0.8% … -0.6% | ok |
| runtime RSS | release | — | lox/properties/smoke | 3 | 6.5 MiB | 6.5 MiB | -0.5% | -0.5% … -0.5% | ok |
| runtime RSS | release | — | lox/string_equality/smoke | 3 | 6.5 MiB | 6.5 MiB | -0.4% | -0.5% … -0.4% | ok |
| runtime RSS | release | — | lox/trees/smoke | 3 | 8.5 MiB | 8.5 MiB | -0.4% | -0.4% … -0.4% | ok |
| runtime RSS | release | — | lox/zoo/smoke | 3 | 4.5 MiB | 4.5 MiB | -0.6% | -0.7% … -0.6% | ok |
| runtime RSS | release | — | lox/zoo_batch/smoke | 3 | 4.5 MiB | 4.5 MiB | -0.7% | -0.7% … -0.7% | ok |
| runtime RSS | release | — | loc/5000 | 3 | 4.4 MiB | 4.4 MiB | -0.1% | -0.1% … -0.1% | ok |
| runtime RSS | release | — | text_walks/lines | 3 | 50.9 MiB | 50.9 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | release | — | text_walks/split | 3 | 51.0 MiB | 51.0 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | release | — | text_walks/words | 3 | 51.0 MiB | 51.0 MiB | +0.0% | -0.0% … +0.0% | ok |
| runtime RSS | release | — | build_scale/10k | 3 | 4.2 MiB | 3.9 MiB | -6.6% | -6.6% … -6.5% | ok |
| runtime RSS | release | — | build_scale/100k | 3 | 21.8 MiB | 19.1 MiB | -12.6% | -12.6% … -12.6% | ok |
