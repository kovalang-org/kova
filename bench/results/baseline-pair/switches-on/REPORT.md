# Baseline pair

2026-12-06 22:50 +0800. Base `4f6f273d7` (ReleaseFast, Zig 0.17.1) and new `808039904` (ReleaseFast, Zig 0.17.1), each building its own revision's sources. 5 pairs per row on CPU 5, one measure-quiet session; the order alternates per pair. CPU is user plus system; compile RSS is the largest process RSS, runtime RSS the program's peak RSS. Δ is the median of per-pair new/base − 1. Verdict: ok ≤ +5%, over above; close: within 2 points of +5% on either side. Bar: no row over +5% and no median increase across rows.

Switches on: release runtime only; `KOVA_INTERNAL_OPT` unset for both compilers. Thresholds below are for context, not a parity verdict.

Load average (1 min): 1.08 at start, 1.78 at end, 1.1–1.8 across chunks.

## Summary

| Stat | Tier | Cache | Rows | Over | Close | Median Δ across rows | Bar |
| --- | --- | --- | --- | --- | --- | --- | --- |
| runtime CPU | release | — | 24 | 0 | 1 | -9.6% | met |
| runtime RSS | release | — | 24 | 0 | 0 | -1.6% | met |

## Rows

| Stat | Tier | Cache | Row | Pairs | Base median | New median | Median Δ | Δ range | Verdict |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| runtime CPU | release | — | sort-main | 5 | 975.8 ms | 911.2 ms | -6.6% | -7.8% … +2.2% | ok |
| runtime CPU | release | — | map-main | 5 | 603.5 ms | 446.7 ms | -26.5% | -26.8% … -25.7% | ok |
| runtime CPU | release | — | lru-main | 5 | 693.4 ms | 649.3 ms | -5.6% | -10.9% … -4.8% | ok |
| runtime CPU | release | — | trees-main | 5 | 1,368.6 ms | 967.1 ms | -29.3% | -31.5% … -28.0% | ok |
| runtime CPU | release | — | json-main | 5 | 637.3 ms | 441.1 ms | -30.7% | -34.2% … -28.8% | ok |
| runtime CPU | release | — | sieve-main | 5 | 1,426.2 ms | 1,355.2 ms | -4.5% | -6.0% … -1.1% | ok |
| runtime CPU | release | — | set-main | 5 | 428.5 ms | 352.9 ms | -17.7% | -19.8% … -15.4% | ok |
| runtime CPU | release | — | lox/binary_trees/smoke | 5 | 21.1 ms | 19.2 ms | -8.7% | -9.9% … -7.9% | ok |
| runtime CPU | release | — | lox/equality/smoke | 5 | 30.4 ms | 24.0 ms | -14.5% | -26.6% … -9.7% | ok |
| runtime CPU | release | — | lox/fib/smoke | 5 | 26.7 ms | 25.8 ms | +3.3% | -6.4% … +12.1% | ok, close |
| runtime CPU | release | — | lox/instantiation/smoke | 5 | 30.3 ms | 29.9 ms | -1.2% | -1.9% … +6.2% | ok |
| runtime CPU | release | — | lox/invocation/smoke | 5 | 26.2 ms | 25.7 ms | -8.8% | -15.0% … -2.1% | ok |
| runtime CPU | release | — | lox/method_call/smoke | 5 | 58.6 ms | 53.4 ms | -8.9% | -9.4% … -8.2% | ok |
| runtime CPU | release | — | lox/properties/smoke | 5 | 34.1 ms | 32.5 ms | -7.4% | -15.8% … +8.0% | ok |
| runtime CPU | release | — | lox/string_equality/smoke | 5 | 443.6 ms | 419.1 ms | -5.2% | -11.1% … +0.7% | ok |
| runtime CPU | release | — | lox/trees/smoke | 5 | 37.7 ms | 32.0 ms | -15.2% | -15.5% … -14.4% | ok |
| runtime CPU | release | — | lox/zoo/smoke | 5 | 17.2 ms | 16.4 ms | -4.3% | -16.0% … -3.1% | ok |
| runtime CPU | release | — | lox/zoo_batch/smoke | 5 | 101.9 ms | 102.3 ms | +0.8% | -2.1% … +2.5% | ok |
| runtime CPU | release | — | loc/5000 | 5 | 523.7 ms | 475.6 ms | -10.3% | -10.7% … -6.7% | ok |
| runtime CPU | release | — | text_walks/lines | 5 | 341.7 ms | 294.9 ms | -12.9% | -22.5% … -9.6% | ok |
| runtime CPU | release | — | text_walks/split | 5 | 512.8 ms | 397.9 ms | -21.9% | -25.4% … -15.3% | ok |
| runtime CPU | release | — | text_walks/words | 5 | 641.6 ms | 525.3 ms | -18.2% | -19.6% … -17.4% | ok |
| runtime CPU | release | — | build_scale/10k | 5 | 0.9 ms | 0.7 ms | -21.8% | -26.1% … -15.9% | ok |
| runtime CPU | release | — | build_scale/100k | 5 | 7.3 ms | 4.8 ms | -34.4% | -35.7% … -34.1% | ok |
| runtime RSS | release | — | sort-main | 5 | 126.2 MiB | 126.1 MiB | -0.0% | -0.0% … -0.0% | ok |
| runtime RSS | release | — | map-main | 5 | 84.2 MiB | 84.2 MiB | -0.0% | -0.0% … -0.0% | ok |
| runtime RSS | release | — | lru-main | 5 | 12.2 MiB | 12.2 MiB | -0.0% | -0.1% … -0.0% | ok |
| runtime RSS | release | — | trees-main | 5 | 34.2 MiB | 34.2 MiB | -0.0% | -0.0% … -0.0% | ok |
| runtime RSS | release | — | json-main | 5 | 180.0 MiB | 176.1 MiB | -2.2% | -2.3% … +0.0% | ok |
| runtime RSS | release | — | sieve-main | 5 | 48.2 MiB | 48.2 MiB | +0.0% | -0.0% … +0.0% | ok |
| runtime RSS | release | — | set-main | 5 | 50.2 MiB | 50.2 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | release | — | lox/binary_trees/smoke | 5 | 4.5 MiB | 4.4 MiB | -2.9% | -3.0% … -2.9% | ok |
| runtime RSS | release | — | lox/equality/smoke | 5 | 4.5 MiB | 4.4 MiB | -3.0% | -3.0% … -3.0% | ok |
| runtime RSS | release | — | lox/fib/smoke | 5 | 4.5 MiB | 4.5 MiB | -1.1% | -1.2% … -1.0% | ok |
| runtime RSS | release | — | lox/instantiation/smoke | 5 | 4.5 MiB | 4.3 MiB | -3.0% | -3.1% … -3.0% | ok |
| runtime RSS | release | — | lox/invocation/smoke | 5 | 4.5 MiB | 4.4 MiB | -3.0% | -3.0% … -3.0% | ok |
| runtime RSS | release | — | lox/method_call/smoke | 5 | 4.5 MiB | 4.4 MiB | -2.9% | -3.0% … -2.9% | ok |
| runtime RSS | release | — | lox/properties/smoke | 5 | 6.5 MiB | 6.4 MiB | -2.0% | -2.2% … -2.0% | ok |
| runtime RSS | release | — | lox/string_equality/smoke | 5 | 6.5 MiB | 6.4 MiB | -2.1% | -2.1% … -2.0% | ok |
| runtime RSS | release | — | lox/trees/smoke | 5 | 8.5 MiB | 8.4 MiB | -0.7% | -0.7% … -0.7% | ok |
| runtime RSS | release | — | lox/zoo/smoke | 5 | 4.5 MiB | 4.4 MiB | -2.6% | -2.7% … -2.6% | ok |
| runtime RSS | release | — | lox/zoo_batch/smoke | 5 | 4.5 MiB | 4.4 MiB | -2.5% | -2.6% … -2.5% | ok |
| runtime RSS | release | — | loc/5000 | 5 | 4.4 MiB | 4.4 MiB | +0.1% | +0.1% … +0.1% | ok |
| runtime RSS | release | — | text_walks/lines | 5 | 54.4 MiB | 54.4 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | release | — | text_walks/split | 5 | 54.4 MiB | 54.4 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | release | — | text_walks/words | 5 | 54.4 MiB | 54.5 MiB | +0.0% | +0.0% … +0.0% | ok |
| runtime RSS | release | — | build_scale/10k | 5 | 4.2 MiB | 3.2 MiB | -23.1% | -23.1% … -23.0% | ok |
| runtime RSS | release | — | build_scale/100k | 5 | 22.0 MiB | 10.9 MiB | -50.4% | -50.4% … -50.4% | ok |

## Counters (separate runs)

Base → new medians and paired Δ from separate perf runs, not part of the verdict. [u] marks user-space fallback; different event scopes are not compared.

| Kind | Tier | Cache | Row | Pairs | instructions:u | cycles:u | branch-misses | cache-misses | Status |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| run | release | — | sort-main | 1 | 15,907,084,199 → 11,868,081,482 (-25.4%) | 3,316,063,120 → 3,095,185,127 (-6.7%) | 17,808,511 → 17,280,159 (-3.0%) [u] | 437,445 → 446,443 (+2.1%) [u] | ok |
| run | release | — | map-main | 1 | 3,526,211,758 → 2,230,365,197 (-36.7%) | 2,284,329,471 → 1,640,568,560 (-28.2%) | 1,325,297 → 1,324,637 (-0.0%) [u] | 21,746,402 → 21,746,093 (-0.0%) [u] | ok |
| run | release | — | lru-main | 1 | 7,237,667,999 → 5,109,930,465 (-29.4%) | 2,609,791,962 → 2,352,996,895 (-9.8%) | 10,141,285 → 10,169,274 (+0.3%) [u] | 40,492,548 → 40,691,911 (+0.5%) [u] | ok |
| run | release | — | trees-main | 1 | 20,286,145,844 → 14,741,744,458 (-27.3%) | 4,846,549,214 → 3,367,417,871 (-30.5%) | 1,561,668 → 1,264,723 (-19.0%) [u] | 5,871,070 → 4,828,304 (-17.8%) [u] | ok |
| run | release | — | json-main | 1 | 9,928,875,821 → 5,812,067,727 (-41.5%) | 2,161,646,739 → 1,458,580,303 (-32.5%) | 3,976,305 → 3,834,616 (-3.6%) [u] | 1,252,723 → 1,153,591 (-7.9%) [u] | ok |
| run | release | — | sieve-main | 1 | 12,048,049,168 → 8,961,694,414 (-25.6%) | 5,256,015,167 → 5,054,884,541 (-3.8%) | 12,413,536 → 12,510,126 (+0.8%) [u] | 109,783,296 → 110,487,613 (+0.6%) [u] | ok |
| run | release | — | set-main | 1 | 2,881,710,230 → 1,942,450,988 (-32.6%) | 1,649,493,565 → 1,330,940,250 (-19.3%) | 1,330,225 → 1,325,261 (-0.4%) [u] | 21,315,591 → 21,478,717 (+0.8%) [u] | ok |
| run | release | — | lox/binary_trees/smoke | 1 | 273,370,552 → 180,866,600 (-33.8%) | 68,736,136 → 63,033,935 (-8.3%) | 71,866 → 98,152 (+36.6%) [u] | 22,071 → 22,540 (+2.1%) [u] | ok |
| run | release | — | lox/equality/smoke | 1 | 399,725,152 → 240,439,806 (-39.8%) | 101,886,840 → 85,794,125 (-15.8%) | 15,965 → 18,313 (+14.7%) [u] | 14,586 → 12,505 (-14.3%) [u] | ok |
| run | release | — | lox/fib/smoke | 1 | 365,776,896 → 239,608,623 (-34.5%) | 88,607,749 → 89,851,736 (+1.4%) | 36,657 → 119,719 (+226.6%) [u] | 18,193 → 19,458 (+7.0%) [u] | ok |
| run | release | — | lox/instantiation/smoke | 1 | 428,108,607 → 327,251,361 (-23.6%) | 100,535,019 → 99,245,637 (-1.3%) | 14,008 → 13,385 (-4.4%) [u] | 15,371 → 13,406 (-12.8%) [u] | ok |
| run | release | — | lox/invocation/smoke | 1 | 417,620,345 → 304,752,347 (-27.0%) | 100,448,086 → 92,347,304 (-8.1%) | 14,770 → 14,222 (-3.7%) [u] | 16,150 → 13,818 (-14.4%) [u] | ok |
| run | release | — | lox/method_call/smoke | 1 | 787,399,327 → 521,750,511 (-33.7%) | 196,033,420 → 184,893,528 (-5.7%) | 38,075 → 96,843 (+154.3%) [u] | 18,495 → 16,999 (-8.1%) [u] | ok |
| run | release | — | lox/properties/smoke | 1 | 524,686,352 → 361,427,338 (-31.1%) | 128,513,651 → 117,027,949 (-8.9%) | 21,670 → 19,586 (-9.6%) [u] | 17,912 → 15,258 (-14.8%) [u] | ok |
| run | release | — | lox/string_equality/smoke | 1 | 6,757,769,538 → 4,062,829,678 (-39.9%) | 1,569,084,960 → 1,485,393,786 (-5.3%) | 20,013 → 20,280 (+1.3%) [u] | 20,978 → 18,770 (-10.5%) [u] | ok |
| run | release | — | lox/trees/smoke | 1 | 475,815,375 → 297,948,650 (-37.4%) | 126,523,660 → 108,017,920 (-14.6%) | 83,046 → 81,042 (-2.4%) [u] | 699,209 → 739,845 (+5.8%) [u] | ok |
| run | release | — | lox/zoo/smoke | 1 | 228,120,978 → 156,258,954 (-31.5%) | 56,661,784 → 53,555,924 (-5.5%) | 11,824 → 8,408 (-28.9%) [u] | 23,903 → 14,225 (-40.5%) [u] | ok |
| run | release | — | lox/zoo_batch/smoke | 1 | 1,636,632,458 → 1,148,914,664 (-29.8%) | 402,759,133 → 398,123,899 (-1.2%) | 41,432 → 88,767 (+114.2%) [u] | 19,467 → 21,463 (+10.3%) [u] | ok |
| run | release | — | loc/5000 | 1 | 7,920,630,214 → 6,925,184,026 (-12.6%) | 1,501,188,067 → 1,330,484,157 (-11.4%) | 430,570 → 422,809 (-1.8%) [u] | 109,090 → 93,358 (-14.4%) [u] | ok |
| run | release | — | text_walks/lines | 1 | 5,265,184,746 → 4,492,224,749 (-14.7%) | 1,214,527,557 → 1,197,407,627 (-1.4%) | 2,342,086 → 2,196,008 (-6.2%) [u] | 61,984 → 53,404 (-13.8%) [u] | ok |
| run | release | — | text_walks/split | 1 | 8,394,442,252 → 6,213,701,117 (-26.0%) | 1,773,015,499 → 1,465,659,501 (-17.3%) | 3,158,654 → 3,053,052 (-3.3%) [u] | 56,180 → 53,149 (-5.4%) [u] | ok |
| run | release | — | text_walks/words | 1 | 10,088,841,776 → 6,754,290,446 (-33.1%) | 2,473,508,685 → 2,048,827,651 (-17.2%) | 7,575,540 → 7,519,260 (-0.7%) [u] | 56,113 → 49,803 (-11.2%) [u] | ok |
| run | release | — | build_scale/10k | 1 | 5,481,645 → 3,232,595 (-41.0%) | 2,978,415 → 2,103,467 (-29.4%) | 17,655 → 19,693 (+11.5%) [u] | 40,680 → 22,709 (-44.2%) [u] | ok |
| run | release | — | build_scale/100k | 1 | 51,621,582 → 29,249,003 (-43.3%) | 24,858,876 → 15,645,983 (-37.1%) | 138,172 → 156,702 (+13.4%) [u] | 330,320 → 149,784 (-54.7%) [u] | ok |
