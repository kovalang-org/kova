# Cost of a log line

From the repository root on x86-64 Linux:

```sh
python3 bench/log/run.py
```

This standalone comparison needs a release `kova` on PATH (or set `KOVA` to its absolute path), permission to count user cycles and instructions with Linux perf, Python 3.11+, `strace` with `-y` and `-xx`, `/dev/shm` on tmpfs, `chrt`, `taskset`, `curl`, `tar`, `sha256sum`, Clang with libstdc++, Go and Rust with Cargo. The first build downloads the libraries. [build.sh](build.sh) checks the C++ release archives by SHA-256; Go and Cargo use [go.sum](go/go.sum) and [Cargo.lock](rust/Cargo.lock). Build products, `syscalls.txt` and all readings (`results.txt`) go in the generated directory bench/out/log. The downloaded sources and binaries are not distributed here. The Rust executable links tracing-microjson (GPL-3.0-or-later), including when running the tracing-subscriber comparison. As in the [other benchmarks](../README.md), use ordinary release builds and one CPU for timing.

## Work and checks

`json` logs info `served` with `path="/items"`, integer `id` from 0 to N−1 and double `ms=id+0.25`. `shared` adds `service="api"` and `shard=7` once on the logger or span. `text` logs the original event in the library's console format. `skip` calls debug at an info threshold, same arguments, no explicit guard. Rust and Quill use their ordinary macros; the other loggers use methods. A separate Kova `guard` control checks `enabled` before building the fields, as in the [logging guide](../../docs/logging.md). `many` splits the JSON IDs into eight contiguous ranges on eight tasks, threads or goroutines sharing the logger. They take turns on one CPU: this tests interleaving, not multicore throughput.

The executable interface is `PROGRAM LANE ROW N`. Each kept call reads the clock. `TZ=UTC`, three decimal places, literal `Z`; caching the formatted calendar prefix is fine, reusing a clock reading is not. Before timing, the driver checks 256 calls per combination. `strace -ff -y -xx` follows each thread and identifies the destination even through duplicate descriptors. The check decodes the bytes each successful `write`, `writev` or `pwritev2` transferred and requires one complete line per call, not just matching totals. Skipped calls must not write. Buffered Quill must batch. Failed attempts and `poll`/`ppoll` are counted separately. The clock can use the vDSO, so its reads are checked by implementation, not counted by `strace`.

The destinations are `/dev/null`, a fresh or truncated tmpfs file and a blocking pipe drained by `cat`. The check parses **all** records (from the trace for `/dev/null`, from the captured output otherwise), compares values including the complete ID sequence (unordered for `many`) and requires each UTC timestamp to fall within the run at millisecond precision. JSON uses the native field layout, including Kova’s `fields` object and Rust’s `fields` object and shared span. The text check accepts the different level spellings, quoting, key order and zap's JSON suffix. The pipe reader copies to tmpfs for checks and to `/dev/null` for timing; its CPU time and memory aren't charged to the logger. For timing, the driver pins the reader to a different CPU when available. To reproduce the single-CPU setup below, run `taskset -c 5 python3 bench/log/run.py` with an available CPU number. With one CPU it runs `cat` at idle priority, so the reader does not routinely preempt a runnable writer. For each kept row `pipe-normal` repeats the first pass for Kova, phuslu and spdlog with a normal-priority reader on the writer's CPU. The last output column counts involuntary context switches per process. Pipe wall time includes stalls, not a guarantee of a continuously runnable reader.

`overrides.kova` is separate from the round: it replaces every shared field on each line, to check that such lines keep their cost. Its header gives the commands.

## Libraries and differences

- Kova `--release`: `std::log` with typed fields, a nested `fields` object, `with` for shared fields and an I/O task group for `many`. It escapes strings and resolves duplicate keys. It caches the calendar prefix, not the time. On a slow pipe the logger can time out and lose a line; this is not a durability test.
- Go 1.27.5: `log/slog` with `LogAttrs`, phuslu/log 1.0.140, zerolog 1.35.1 and zap 1.28.0 (typed, not sugared). [phuslu's comparison](https://github.com/phuslu/log/blob/v1.0.140/README.md) reports simple calls at 214 ns vs zerolog's 338 on `io.Discard`; [zap's ten-field comparison](https://github.com/uber-go/zap/blob/v1.28.0/README.md) also puts zerolog ahead of zap. Neither establishes a winner with a syscall. phuslu uses its native millisecond format with `TimeLocation: time.UTC`, **without** `EnableTimeCache`: `logger.go` reads `walltime()` for each event. zerolog and zap use a fixed layout, slog JSON needs `ReplaceAttr` instead of its variable precision. slog text already writes milliseconds. phuslu and zerolog console writers parse JSON back into text, unlike their normal fast JSON path.
- Rust 1.98.0: tracing 0.1.45, tracing-subscriber 0.3.24 (`tracing`), tracing-microjson 0.3.0 (`microjson`, JSON only). Both use `UtcTime` with time 0.3.55. The [microjson comparison](https://github.com/JacobMillward/tracing-microjson/tree/v0.3.0) reports 425 vs 1,045 ns for an event with fields; [its benchmark](https://github.com/JacobMillward/tracing-microjson/blob/v0.3.0/benches/json_formatting.rs) uses a locked in-memory vector, not stderr. Its handwritten encoder includes both `span` and `spans` when a span is active; tracing-subscriber can omit the redundant list. [eden_logger 0.2.0](https://docs.rs/crate/eden_logger/0.2.0/source/src/schema.rs) quotes ad hoc values and has no numeric float field writer, so it cannot match this JSON.
- Clang 21.1.8, C++20: [spdlog 1.17.0](https://github.com/gabime/spdlog/blob/v1.17.0/bench/bench.cpp) uses the multithreaded stderr sink, unbuffered stdio and UTC pattern time, not a file or null sink. Both C++ loggers use format strings with a known JSON-safe path and fixed shared fields in the pattern. They do **not** pay for general JSON escaping or field merging. The other libraries get typed fields.
- [Quill 14.1.0](https://github.com/odygrd/quill/tree/v14.1.0) has no in-thread synchronous mode. `quill` is a **simulation**: `set_immediate_flush()` makes the caller wait for the backend thread, with unbuffered stderr. `async` uses the normal asynchronous backend and explicitly buffered stderr for batching. Both switch from TSC to the system clock and use UTC. Unlike a [producer latency benchmark](https://github.com/odygrd/quill/tree/v14.1.0/benchmarks/hot_path_latency), the measurement includes draining the queue and stopping the backend. Neither is a synchronous contender.

## Measurements

Kova `f360c0a869` with this tree’s standard library, Ryzen 5 8600G, Linux 7.2.13 x86-64. The writer and reader share CPU 5. One-minute load 2.79 → 1.93. Three passes through the lanes per row and destination. Wall runs from resuming the child before exec through exit. `wait4` counts total CPU across threads. Each process makes 200,000 calls except 10 million skipped calls and 1,024 kept calls for Quill immediate flush.

All 153 checks passed. Each synchronous logger and immediate flush made 256 successful writes for 256 kept lines, none on skip. Kova used `pwritev2` on null and pipes. On tmpfs each kept Kova check also made one unsuccessful `pwritev2` probe (`EOPNOTSUPP`), then used `write`. The first retry uses a duplicate of stderr. No other write failures. One startup poll per Rust process, no other polls. Buffered Quill used 5–9 writes. The bare write is a 110-byte preformatted buffer without a clock read; its CPU is not a component to subtract from another row.

### Kova against the fastest synchronous peer

**Wall ns/call**, Kova / fastest peer by wall time. spdlog formats a known-safe template; Kova and phuslu escape typed fields. `many` measures interleaving, not parallel scaling.

| Row | `/dev/null` | tmpfs | Pipe |
| --- | ---: | ---: | ---: |
| json | 762 / 704 spdlog | 1047 / 1025 spdlog | 954 / 862 spdlog |
| shared | 783 / 699 spdlog | 1076 / 1048 spdlog | 1040 / 917 spdlog |
| text | 795 / 679 spdlog | 1047 / 979 spdlog | 949 / 821 spdlog |
| skip | 79.49 / 0.91 tracing | 82.40 / 0.93 tracing | 82.41 / 0.94 microjson |
| many | 798 / 756 phuslu | 1044 / 1086 spdlog | 1020 / 923 phuslu |

By CPU, **0 wins, 3 ties and 12 losses**. Kova has the lowest median peak RSS throughout, 540–676 KiB. Each cell below names the fastest synchronous peer by CPU and gives **Kova / peer CPU**. Lower is better. Ties use the unrounded ratio from 0.95 through 1.05.

| Row | `/dev/null` | tmpfs | Pipe |
| --- | ---: | ---: | ---: |
| json | spdlog 1.08 (loss) | spdlog 1.02 (tie) | spdlog 1.11 (loss) |
| shared | spdlog 1.12 (loss) | spdlog 1.03 (tie) | spdlog 1.13 (loss) |
| text | spdlog 1.17 (loss) | spdlog 1.07 (loss) | spdlog 1.16 (loss) |
| skip | tracing 87.54 (loss) | tracing 88.49 (loss) | microjson 88.01 (loss) |
| many | phuslu 1.06 (loss) | spdlog 0.96 (tie) | phuslu 1.10 (loss) |

For the two leading kept-line loggers: CPU ratios **Kova / phuslu** (typed fields and escaping), then **Kova / spdlog** (no general escaping or merging). On text, phuslu parses JSON back into console output.

| Row | `/dev/null` | tmpfs | Pipe |
| --- | ---: | ---: | ---: |
| json | 1.026 / 1.083 | 0.960 / 1.022 | 1.050 / 1.107 |
| shared | 1.046 / 1.122 | 0.956 / 1.027 | 1.070 / 1.134 |
| text | 0.613 / 1.169 | 0.606 / 1.068 | 0.637 / 1.158 |
| skip | 10.939 / 18.001 | 11.073 / 17.653 | 11.118 / 17.890 |
| many | 1.060 / 1.017 | 0.956 / 0.962 | 1.096 / 1.046 |

### Where the CPU goes

* **Kept lines:** on null Kova uses 3,224 user instructions per JSON line vs phuslu's 2,737 and spdlog's 3,633. Shared fields add 315 instructions. Text takes 3,526 vs spdlog's 3,179. On a separate release build with `--internal-symbols`, `perf record -e cycles:u` on null puts 13% of kept samples in `Logger.emit`, 8% of JSON samples in float conversion (`kova_shortest`) and 5% of shared samples in map iteration.
* **Skipped calls:** on null Kova takes 88× the fastest Rust macro and 11× phuslu. The three fields are built before `debug` checks the level and dropped afterwards. `field` and `Encoder.write_text` account for 36% of samples. Kova executes 1,038 instructions vs Rust's 20. With `if logger.enabled(log::Level.Debug)` around field construction and the call, Kova takes **0.28 vs 79.26 CPU ns/call** (6 instructions). The threshold is fixed; the compiler can simplify the loop. This separate `guard` control is not ranked.
* **Pipe:** Kova uses `pwritev2(RWF_NOWAIT)` for bounded waiting. The counters do not isolate the syscall cost. With an idle reader Kova takes 3,226 user instructions per JSON line vs 3,224 on null.

### Pipe scheduling control

The main results use `chrt -i 0 cat` for every lane. Here is the first pass paired with a normal-priority `cat`, **normal → idle**, each as CPU ns/call / involuntary context switches over the run. These single pairs illustrate scheduling, not a separate ranking.

| Row | Kova | phuslu | spdlog |
| --- | ---: | ---: | ---: |
| json | 1965 / 50,985 → 940 / 4 | 1804 / 44,624 → 888 / 573 | 1831 / 47,431 → 833 / 3 |
| shared | 2132 / 52,081 → 996 / 4 | 1963 / 46,115 → 954 / 384 | 1887 / 46,869 → 891 / 3 |
| text | 1966 / 50,898 → 934 / 5 | 2806 / 63,818 → 1461 / 456 | 1758 / 45,373 → 807 / 5 |
| many | 1956 / 51,477 → 949 / 2 | 1800 / 44,355 → 877 / 595 | 1324 / 14,917 → 942 / 400 |

### All lanes

Cells show **wall ns/call / CPU ns/call (min–max) / peak RSS KiB**; each metric uses its own median. The last column gives `cycles:u` / `instructions:u` per call on `/dev/null`; the driver reports both on all destinations. These count user space, not kernel work.

### Synchronous and bare write

spdlog uses a known-safe format string. Kova and the other synchronous loggers take typed fields.

| Row | Lane | `/dev/null` | tmpfs | Pipe | Null cycles / instructions |
| --- | ---: | ---: | ---: | ---: | ---: |
| raw | write | 388 / 387 (385–387) / 1396 | 681 / 679 (677–689) / 1396 | 546 / 527 (520–528) / 1456 | 166 / 46.58 |
| json | kova | 762 / 760 (750–761) / 596 | 1047 / 1043 (1033–1051) / 596 | 954 / 932 (930–940) / 648 | 1187 / 3224 |
| json | phuslu | 746 / 740 (735–745) / 9976 | 1095 / 1087 (1075–1112) / 9976 | 913 / 888 (874–888) / 9952 | 1247 / 2737 |
| json | zerolog | 926 / 919 (917–923) / 6392 | 1333 / 1324 (1318–1333) / 6456 | 1110 / 1084 (1077–1112) / 6496 | 1962 / 5375 |
| json | zap | 1280 / 1273 (1243–1283) / 11820 | 1688 / 1678 (1674–1678) / 11704 | 1475 / 1446 (1435–1457) / 11560 | 3176 / 8332 |
| json | slog | 2166 / 2157 (2152–2171) / 11888 | 2594 / 2579 (2566–2583) / 12216 | 2358 / 2326 (2325–2344) / 11832 | 6561 / 18089 |
| json | tracing | 1549 / 1544 (1541–1555) / 2688 | 1913 / 1906 (1895–1923) / 2668 | 1748 / 1721 (1716–1751) / 2764 | 4522 / 15145 |
| json | microjson | 927 / 923 (916–926) / 2552 | 1293 / 1289 (1274–1293) / 2644 | 1138 / 1114 (1111–1125) / 2612 | 2156 / 6639 |
| json | spdlog | 704 / 701 (694–704) / 4324 | 1025 / 1021 (1020–1046) / 4452 | 862 / 842 (833–843) / 4408 | 1292 / 3633 |
| shared | kova | 783 / 781 (773–805) / 664 | 1076 / 1072 (1072–1097) / 664 | 1040 / 1011 (996–1023) / 648 | 1266 / 3539 |
| shared | phuslu | 753 / 746 (740–750) / 10024 | 1131 / 1121 (1118–1129) / 10036 | 975 / 945 (934–954) / 9952 | 1262 / 2782 |
| shared | zerolog | 936 / 929 (925–936) / 6568 | 1383 / 1373 (1368–1402) / 6580 | 1180 / 1150 (1142–1157) / 6444 | 2000 / 5431 |
| shared | zap | 1284 / 1275 (1275–1281) / 11560 | 1730 / 1718 (1699–1797) / 11564 | 1567 / 1533 (1509–1536) / 11752 | 3220 / 8411 |
| shared | slog | 2197 / 2188 (2168–2207) / 11696 | 2622 / 2608 (2606–2695) / 12088 | 2506 / 2469 (2441–2477) / 11764 | 6659 / 18267 |
| shared | tracing | 2171 / 2165 (2157–2178) / 2524 | 2678 / 2670 (2640–2737) / 2552 | 2567 / 2528 (2519–2572) / 2604 | 6892 / 22575 |
| shared | microjson | 1108 / 1104 (1101–1105) / 2608 | 1586 / 1579 (1535–1595) / 2516 | 1442 / 1399 (1394–1410) / 2616 | 2825 / 8327 |
| shared | spdlog | 699 / 696 (691–703) / 4400 | 1048 / 1044 (1038–1088) / 4524 | 917 / 891 (891–895) / 4540 | 1268 / 3657 |
| text | kova | 795 / 792 (777–811) / 600 | 1047 / 1042 (1034–1042) / 648 | 949 / 934 (932–934) / 544 | 1241 / 3526 |
| text | phuslu | 1298 / 1291 (1281–1333) / 11760 | 1738 / 1719 (1713–1730) / 11960 | 1490 / 1467 (1461–1479) / 11904 | 3188 / 9037 |
| text | zerolog | 5700 / 5676 (5620–5777) / 12548 | 6042 / 6015 (5997–6069) / 12472 | 5868 / 5825 (5795–5834) / 12332 | 20004 / 63932 |
| text | zap | 1480 / 1471 (1454–1486) / 11828 | 1905 / 1893 (1873–1936) / 11704 | 1671 / 1644 (1625–1704) / 11640 | 3905 / 9667 |
| text | slog | 1285 / 1277 (1277–1315) / 6648 | 1678 / 1667 (1660–1683) / 6580 | 1488 / 1466 (1447–1472) / 6520 | 3275 / 9191 |
| text | tracing | 1085 / 1082 (1070–1095) / 2600 | 1454 / 1449 (1439–1457) / 2560 | 1270 / 1253 (1244–1282) / 2564 | 2750 / 9053 |
| text | spdlog | 679 / 677 (675–681) / 4364 | 979 / 975 (975–985) / 4536 | 821 / 807 (806–808) / 4544 | 1186 / 3179 |
| skip | kova | 79.49 / 79.26 (79.07–79.41) / 660 | 82.40 / 82.15 (81.68–83.27) / 676 | 82.41 / 82.20 (79.13–82.24) / 660 | 310 / 1038 |
| skip | phuslu | 7.29 / 7.25 (7.12–7.28) / 6264 | 7.45 / 7.42 (7.40–7.44) / 6200 | 7.43 / 7.39 (7.35–7.47) / 6184 | 27.18 / 101 |
| skip | zerolog | 7.22 / 7.17 (7.11–7.38) / 6200 | 7.45 / 7.41 (7.38–7.42) / 6264 | 7.49 / 7.45 (7.44–7.47) / 6324 | 27.17 / 114 |
| skip | zap | 56.15 / 55.90 (55.13–56.33) / 11532 | 57.98 / 57.67 (57.66–57.84) / 11684 | 57.95 / 57.68 (57.61–57.77) / 11240 | 216 / 891 |
| skip | slog | 17.61 / 17.54 (17.29–17.63) / 6456 | 18.10 / 18.04 (17.96–18.11) / 6456 | 18.05 / 17.95 (17.93–18.06) / 6392 | 67.21 / 147 |
| skip | tracing | 0.91 / 0.91 (0.89–0.97) / 2564 | 0.93 / 0.93 (0.92–0.94) / 2604 | 1.00 / 1.00 (0.94–1.02) / 2596 | 3.29 / 20.03 |
| skip | microjson | 0.91 / 0.91 (0.89–0.93) / 2560 | 0.94 / 0.93 (0.93–0.98) / 2540 | 0.94 / 0.93 (0.93–0.94) / 2568 | 3.29 / 20.03 |
| skip | spdlog | 4.42 / 4.40 (4.36–4.51) / 4300 | 4.67 / 4.65 (4.48–4.69) / 4196 | 4.62 / 4.59 (4.59–4.63) / 4256 | 16.92 / 58.27 |
| many | kova | 798 / 796 (795–798) / 544 | 1044 / 1040 (1033–1043) / 596 | 1020 / 985 (949–989) / 540 | 1188 / 3224 |
| many | phuslu | 756 / 751 (746–753) / 9824 | 1096 / 1088 (1086–1103) / 9848 | 923 / 898 (877–908) / 9844 | 1193 / 2737 |
| many | zerolog | 962 / 955 (952–966) / 6432 | 1342 / 1333 (1314–1337) / 6452 | 1156 / 1131 (1084–1131) / 6316 | 1972 / 5376 |
| many | zap | 1324 / 1318 (1316–1342) / 11880 | 1732 / 1720 (1699–1726) / 11700 | 1538 / 1510 (1477–1534) / 11768 | 3175 / 8343 |
| many | slog | 2308 / 2297 (2287–2314) / 11960 | 2602 / 2587 (2582–2593) / 11960 | 2493 / 2462 (2461–2465) / 12212 | 6732 / 18277 |
| many | tracing | 1694 / 1687 (1640–1698) / 3900 | 2003 / 1994 (1962–2003) / 3916 | 1882 / 1854 (1832–1884) / 3856 | 4626 / 15281 |
| many | microjson | 1035 / 1031 (1026–1034) / 2960 | 1360 / 1355 (1343–1357) / 2852 | 1260 / 1234 (1232–1257) / 2848 | 2251 / 6674 |
| many | spdlog | 785 / 782 (775–813) / 4628 | 1086 / 1081 (1079–1096) / 4696 | 963 / 942 (941–957) / 4628 | 1347 / 3681 |
| guard | kova | 0.28 / 0.28 (0.28–0.30) / 676 | 0.28 / 0.28 (0.28–0.28) / 520 | 0.28 / 0.28 (0.28–0.28) / 716 | 1.00 / 6.00 |

### Quill with immediate flush

| Row | Lane | `/dev/null` | tmpfs | Pipe | Null cycles / instructions |
| --- | ---: | ---: | ---: | ---: | ---: |
| json | quill | 532681 / 75743 (74895–76365) / 4964 | 532346 / 76031 (74385–76067) / 5016 | 533431 / 75226 (75115–79104) / 5048 | 15811 / 11633 |
| shared | quill | 533140 / 75779 (74226–77911) / 5024 | 532616 / 74275 (73993–80090) / 5056 | 533701 / 78535 (75735–79509) / 5080 | 15969 / 11587 |
| text | quill | 532103 / 74477 (72134–75221) / 5056 | 533580 / 76494 (76288–77641) / 4964 | 532861 / 77949 (76416–78024) / 5028 | 15579 / 10812 |
| skip | quill | 1.42 / 1.40 (1.35–1.46) / 4776 | 1.47 / 1.45 (1.43–1.50) / 4692 | 1.50 / 1.48 (1.45–1.52) / 4692 | 5.18 / 23.27 |
| many | quill | 72951 / 71936 (71197–72385) / 5924 | 73078 / 72395 (72378–73184) / 5924 | 72926 / 71835 (71628–71908) / 5908 | 8383 / 10319 |

### Quill asynchronous and buffered

| Row | Lane | `/dev/null` | tmpfs | Pipe | Null cycles / instructions |
| --- | ---: | ---: | ---: | ---: | ---: |
| json | async | 265 / 263 (259–264) / 15596 | 315 / 312 (311–317) / 16520 | 299 / 279 (275–286) / 16700 | 826 / 3349 |
| shared | async | 263 / 261 (258–268) / 15492 | 328 / 326 (320–340) / 16596 | 321 / 296 (294–301) / 17132 | 830 / 3356 |
| text | async | 217 / 216 (212–217) / 15120 | 246 / 244 (240–246) / 15332 | 242 / 228 (227–232) / 16284 | 671 / 2601 |
| skip | async | 1.44 / 1.42 (1.38–1.50) / 4628 | 1.46 / 1.44 (1.37–1.48) / 4756 | 1.46 / 1.44 (1.43–1.44) / 4768 | 5.11 / 23.27 |
| many | async | 330 / 326 (314–328) / 24948 | 363 / 360 (360–361) / 24964 | 360 / 338 (338–339) / 24964 | 874 / 3412 |
