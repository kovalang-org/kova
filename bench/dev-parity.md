# Development runtime: old and core routes

These are written development executables, built from the same sources and measured in alternating pairs on CPU 5 using `measure-quiet`. The checksum mains assert their expected values; the generated mains (seed 964) agree on their printed scores and pass the generated test roots. CPU is user plus system. These results describe the core fast selector with full-bank scalar allocation and local immediate, address and checked-arithmetic combinations. They do not qualify the core route as the development default.

| Row | Old median CPU | Core median CPU | Median paired change (7 pairs) |
| --- | ---: | ---: | ---: |
| sort | 3.537–3.797 s | 3.810–4.482 s | +8.21% to +11.26% |
| sieve | 2.791–3.050 s | 1.939–2.129 s | −30.65% to −29.99% |
| scale 10k | 1.390–1.578 ms | 1.705–1.891 ms | +19.84% to +21.75% |
| scale 100k | 11.391–11.811 ms | 14.483–14.842 ms | +24.89% to +26.52% |
| map | — | — | Not admitted: built-in iteration layout and part-cleanup coverage |

Ranges cover three sessions of the same executables, with load averages from 5 to 11 on the other CPUs. The median across timed rows was +14.02% to +16.51%. Only sieve met the per-row +3% CPU target. Both routes of a generated main read the same 8-byte hash seed, as the frozen Map rows do. A random seed per run changes the table probes that dominate these mains. These rows were measured with `dev_parity.py`, removed with the old route.

The 100k scale profile points to work inside the program, not just startup. Core retired 156.7 M instructions versus 175.9 M old, but took 62.3 M cycles versus 48.6 M. Frame moves accounted for 60.2% versus 36.7% of sampled instructions. The core Table probe shared by Map lookup and insertion alone accounted for 21.4% of cycle samples.

The scale rows use a selector that compares against an immediate and branches on the flags directly. It also falls through to the next block, links written development trace frames through local-exec thread-local storage, and forwards exact-width frame reads within a selected block. A literal shift amount below the width needs no machine check. With the argument snapshot reuse described under sort, three 21-pair sessions of the same executables measured −2.26% to +1.05% at 10k and +2.96% to +4.77% at 100k.

## Scale after removing discarded field snapshots

An addressed borrow of a binding or inline field uses the checked place where the projection can supply it. Map lookup no longer copies the table and list descriptors before passing their original addresses to the probe. The probe reads the group list's items pointer without first copying that descriptor. Required value snapshots and the entry ABI remain unchanged.

| Row | Old median CPU | Core median CPU | Median paired change (9 pairs) |
| --- | ---: | ---: | ---: |
| sort | 3.393 s | 2.511 s | −25.70% |
| sieve | 3.086 s | 1.951 s | −35.65% |
| scale 10k | 1.714 ms | 1.736 ms | −1.51% |
| scale 100k | 12.745 ms | 12.129 ms | −4.44% |

`dev_parity.py`, CPU 5 under `measure-quiet`, same seed and original workloads. All pairs pass the runtime oracles; the median of the paired row changes is −15.07%. The control in the same quiet session, before this change, measures +4.50% and +4.89% at 10k and 100k. Three more runs of the same scale executables, 41 pairs each, measure −3.13%/−1.78%, −1.94%/−0.81% and −2.96%/−1.94% (10k/100k). The deltas use the median of the per-pair CPU ratios, not the ratio of the lane medians.

## Where the sort time went

Separate Linux `perf` sessions pinned to the same timing CPU. Compare retired instructions within each session, rather than treating CPU times across different sessions as paired samples.

| Sort route | Instructions | Cycles | Task CPU |
| --- | ---: | ---: | ---: |
| Old (initial) | 61.57 B | 18.64 B | 4.63 s |
| Core (three registers and fixed selector operands) | 256.22 B | 67.57 B | 15.13 s |
| Old (allocator comparison) | 61.57 B | 17.39 B | 4.20 s |
| Core (full-bank fast allocation, before combinations) | 112.82 B | 33.14 B | 7.23 s |
| Old (final profile) | 61.57 B | 15.85 B | 3.83 s |
| Core (allocation and selection combinations) | 46.73 B | 18.08 B | 4.08 s |

Partition and the comparator accounted for about 63% and 13% of the initial extra sampled cycles. In the instruction samples, about 47% of the excess instructions were register or immediate moves, 23% address calculations, 15% direct frame moves, and 11% other memory moves. Those categories identify where instructions went, not a cycle cost for each individual instruction. Allocation removed about 74% of the initial excess instructions; local selection removed the rest.

A smaller instruction count is not parity: final core sort sampled 70.6% direct frame moves versus 40.8% on the old route. The exact allocation tags on the core route accounted for 1.8% stores, 11.5% reloads and 1.0% register moves in the instruction samples. Most frame traffic is not allocator spill traffic; partition alone accounts for about 64% of the remaining sampled cycle increase. The hot code reloads binding storage and moves records between object homes. Measure those separately before changing the call ABI.

For sieve, the original core route retired 57.99 B instructions to the old route's 43.67 B, but it already ran faster in the first profile (3.07 s vs 3.57 s). Sieve's crossing-out loop, count/sum and List fill together account for nearly all cycles on both routes. The old Map profile retired 14.79 B instructions; Table entry lookup, slot search, free, mark and hash combined for about half the sampled cycles. There is no force-new Map timing or profile until the unmodified row is admitted.

`--internal-spills=FILE` with a plain `build` records selected code and the locations of allocator spill slots. The core route also tags each emitted edit and its byte offset. [`spills.py`](spills.py) validates those locations against the selected bytes. Register moves count machine instructions, not allocator edits: one register `xchg` counts as one move; the three consecutive register `xorps` at an XMM swap edit count as three. These static counts are not dynamic measurements:

| Row and route | Spill stores | Reloads | Register moves |
| --- | ---: | ---: | ---: |
| sort old | 406 | 817 | 2,033 |
| sort core | 144 | 214 | 377 |
| sieve old | 95 | 196 | 358 |
| sieve core | 43 | 83 | 111 |
| map old | 411 | 878 | 2,196 |

## Sort after removing redundant snapshots

An eager plain-data snapshot can supply the private call's by-address operand without another copy. An immediate scalar field read takes only that field's value instead of copying a whole local record or descriptor. The private ABI, result destination rule and callee storage are unchanged.

| Row | Old median CPU | Core median CPU | Median paired change (9 pairs) |
| --- | ---: | ---: | ---: |
| sort | 3.586 s | 3.067 s | −19.38% |

`dev_parity.py --only sort-main --pairs 9`, development executables from the same compiler, paired on CPU 5 under `measure-quiet`. Both routes ran the original checksum. All nine pairs favored the core route (−11.75% to −36.78%); these are per-pair CPU ratios, not the ratio of the two medians. Other rows were not retimed in this experiment.

The core route went from 46.75 B to 36.09 B retired instructions in separate `perf stat` runs. Direct frame accesses fell from 67.0% to 55.7% of its instruction samples; after the change the same-run old route was at 37.9%. The comparator in particular reads fields directly from its local parameter cells. The remaining profile includes scalar binding traffic, allocator edits and the initial operand-to-parameter copies.
