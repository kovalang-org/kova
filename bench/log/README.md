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

## Libraries and differences

- Kova `--release`: `std::log` with typed fields, a nested `fields` object, `with` for shared fields and an I/O task group for `many`. It escapes strings and resolves duplicate keys. It caches the calendar prefix, not the time. On a slow pipe the logger can time out and lose a line; this is not a durability test.
- Go 1.27.5: `log/slog` with `LogAttrs`, phuslu/log 1.0.140, zerolog 1.35.1 and zap 1.28.0 (typed, not sugared). [phuslu's comparison](https://github.com/phuslu/log/blob/v1.0.140/README.md) reports simple calls at 214 ns vs zerolog's 338 on `io.Discard`; [zap's ten-field comparison](https://github.com/uber-go/zap/blob/v1.28.0/README.md) also puts zerolog ahead of zap. Neither establishes a winner with a syscall. phuslu uses its native millisecond format with `TimeLocation: time.UTC`, **without** `EnableTimeCache`: `logger.go` reads `walltime()` for each event. zerolog and zap use a fixed layout, slog JSON needs `ReplaceAttr` instead of its variable precision. slog text already writes milliseconds. phuslu and zerolog console writers parse JSON back into text, unlike their normal fast JSON path.
- Rust 1.98.0: tracing 0.1.45, tracing-subscriber 0.3.24 (`tracing`), tracing-microjson 0.3.0 (`microjson`, JSON only). Both use `UtcTime` with time 0.3.55. The [microjson comparison](https://github.com/JacobMillward/tracing-microjson/tree/v0.3.0) reports 425 vs 1,045 ns for an event with fields; [its benchmark](https://github.com/JacobMillward/tracing-microjson/blob/v0.3.0/benches/json_formatting.rs) uses a locked in-memory vector, not stderr. Its handwritten encoder includes both `span` and `spans` when a span is active; tracing-subscriber can omit the redundant list. [eden_logger 0.2.0](https://docs.rs/crate/eden_logger/0.2.0/source/src/schema.rs) quotes ad hoc values and has no numeric float field writer, so it cannot match this JSON.
- Clang 21.1.8, C++20: [spdlog 1.17.0](https://github.com/gabime/spdlog/blob/v1.17.0/bench/bench.cpp) uses the multithreaded stderr sink, unbuffered stdio and UTC pattern time, not a file or null sink. Both C++ loggers use format strings with a known JSON-safe path and fixed shared fields in the pattern. They do **not** pay for general JSON escaping or field merging. The other libraries get typed fields.
- [Quill 14.1.0](https://github.com/odygrd/quill/tree/v14.1.0) has no in-thread synchronous mode. `quill` is a **simulation**: `set_immediate_flush()` makes the caller wait for the backend thread, with unbuffered stderr. `async` uses the normal asynchronous backend and explicitly buffered stderr for batching. Both switch from TSC to the system clock and use UTC. Unlike a [producer latency benchmark](https://github.com/odygrd/quill/tree/v14.1.0/benchmarks/hot_path_latency), the measurement includes draining the queue and stopping the backend. Neither is a synchronous contender.

## Measurements

Kova `12a8519176`, Ryzen 5 8600G, Linux 7.2.13 x86-64. The writer and reader share CPU 5. One-minute load 1.95 → 1.61. Three passes through the lanes per row and destination. Wall runs from resuming the child before exec through exit. `wait4` counts total CPU across threads. Each process makes 200,000 calls except 10 million skipped calls and 1,024 kept calls for Quill immediate flush.

All 153 checks passed. Each synchronous logger and immediate flush made 256 successful writes for 256 kept lines, none on skip. Kova used `pwritev2` on null and pipes. On tmpfs each kept Kova check also made one unsuccessful `pwritev2` probe (`EOPNOTSUPP`), then used `write`. The first retry uses a duplicate of stderr. No other write failures. One startup poll per Rust process, no other polls. Buffered Quill used 5–9 writes. The bare write is a 110-byte preformatted buffer without a clock read; its CPU is not a component to subtract from another row.

### Kova against the fastest synchronous peer

**Wall ns/call**, Kova / fastest peer by wall time. spdlog formats a known-safe template; Kova and phuslu escape typed fields. `many` measures interleaving, not parallel scaling.

| Row | `/dev/null` | tmpfs | Pipe |
| --- | ---: | ---: | ---: |
| json | 787 / 704 spdlog | 1064 / 1043 spdlog | 977 / 861 spdlog |
| shared | 806 / 701 spdlog | 1117 / 1046 spdlog | 1015 / 874 spdlog |
| text | 815 / 674 spdlog | 1067 / 991 spdlog | 996 / 828 spdlog |
| skip | 82.98 / 0.89 tracing | 82.78 / 0.89 microjson | 82.85 / 0.89 tracing |
| many | 783 / 725 phuslu | 1050 / 1088 phuslu | 993 / 899 phuslu |

By CPU, **0 wins, 2 ties and 13 losses**. Kova has the lowest median peak RSS throughout, 520–676 KiB. Each cell below names the fastest synchronous peer by CPU and gives **Kova / peer CPU**. Lower is better. Ties use the unrounded ratio from 0.95 through 1.05.

| Row | `/dev/null` | tmpfs | Pipe |
| --- | ---: | ---: | ---: |
| json | spdlog 1.12 (loss) | spdlog 1.02 (tie) | spdlog 1.13 (loss) |
| shared | spdlog 1.15 (loss) | spdlog 1.07 (loss) | spdlog 1.16 (loss) |
| text | spdlog 1.21 (loss) | spdlog 1.08 (loss) | spdlog 1.21 (loss) |
| skip | microjson 92.81 (loss) | microjson 93.09 (loss) | microjson 93.05 (loss) |
| many | phuslu 1.08 (loss) | phuslu 0.97 (tie) | phuslu 1.09 (loss) |

For the two leading kept-line loggers: CPU ratios **Kova / phuslu** (typed fields and escaping), then **Kova / spdlog** (no general escaping or merging). On text, phuslu parses JSON back into console output.

| Row | `/dev/null` | tmpfs | Pipe |
| --- | ---: | ---: | ---: |
| json | 1.061 / 1.117 | 0.969 / 1.020 | 1.069 / 1.135 |
| shared | 1.079 / 1.150 | 0.988 / 1.068 | 1.097 / 1.163 |
| text | 0.639 / 1.210 | 0.640 / 1.077 | 0.677 / 1.205 |
| skip | 11.622 / 19.070 | 11.579 / 18.441 | 11.604 / 18.642 |
| many | 1.083 / 1.029 | 0.969 / 0.964 | 1.094 / 1.053 |

### Where the CPU goes

* **Kept lines:** on null Kova uses 3,597 user instructions per JSON line vs phuslu's 2,737 and spdlog's 3,633. Shared fields add 531 instructions. Text takes 4,141 vs spdlog's 3,179. On a separate release build with `--internal-symbols`, `perf record -e cycles:u` on null puts 11–16% of kept samples in `Logger.emit`, 7% of JSON samples in float conversion (`kova_shortest`) and 8% of shared samples in map iteration.
* **Skipped calls:** on null Kova takes 93× the fastest Rust macro and 12× phuslu. The three fields are built before `debug` checks the level and dropped afterwards. `field` and `Encoder.write_text` account for 34% of samples. Kova executes 1,246 instructions vs Rust's 20. With `if logger.enabled(log::Level.Debug)` around field construction and the call, Kova takes **0.28 vs 82.76 CPU ns/call** (6 instructions). The threshold is fixed; the compiler can simplify the loop. This separate `guard` control is not ranked.
* **Pipe:** Kova uses `pwritev2(RWF_NOWAIT)` for bounded waiting. The counters do not isolate the syscall cost. With an idle reader Kova takes 3,599 user instructions per JSON line vs 3,597 on null.

### Pipe scheduling control

The main results use `chrt -i 0 cat` for every lane. Here is the first pass paired with a normal-priority `cat`, **normal → idle**, each as CPU ns/call / involuntary context switches over the run. These single pairs illustrate scheduling, not a separate ranking.

| Row | Kova | phuslu | spdlog |
| --- | ---: | ---: | ---: |
| json | 1990 / 51,547 → 956 / 3 | 1833 / 45,303 → 881 / 513 | 1800 / 46,835 → 839 / 4 |
| shared | 2035 / 52,342 → 987 / 6 | 1858 / 45,969 → 895 / 268 | 1779 / 48,235 → 848 / 5 |
| text | 2063 / 52,708 → 982 / 4 | 2699 / 61,054 → 1465 / 646 | 1745 / 45,728 → 821 / 5 |
| many | 1978 / 51,629 → 955 / 5 | 1798 / 44,789 → 871 / 248 | 1206 / 12,925 → 907 / 401 |

### All lanes

Cells show **wall ns/call / CPU ns/call (min–max) / peak RSS KiB**; each metric uses its own median. The last column gives `cycles:u` / `instructions:u` per call on `/dev/null`; the driver reports both on all destinations. These count user space, not kernel work.

### Synchronous and bare write

spdlog uses a known-safe format string. Kova and the other synchronous loggers take typed fields.

| Row | Lane | `/dev/null` | tmpfs | Pipe | Null cycles / instructions |
| --- | ---: | ---: | ---: | ---: | ---: |
| raw | write | 398 / 397 (388–403) / 1520 | 714 / 712 (684–718) / 1328 | 544 / 525 (521–542) / 1464 | 167 / 46.57 |
| json | kova | 787 / 785 (780–786) / 676 | 1064 / 1061 (1056–1071) / 672 | 977 / 954 (935–956) / 664 | 1280 / 3597 |
| json | phuslu | 744 / 740 (737–767) / 9892 | 1103 / 1095 (1093–1107) / 10040 | 918 / 892 (881–896) / 9960 | 1235 / 2737 |
| json | zerolog | 937 / 932 (923–944) / 6456 | 1339 / 1330 (1315–1331) / 6576 | 1123 / 1097 (1087–1100) / 6496 | 2000 / 5374 |
| json | zap | 1263 / 1256 (1256–1303) / 11744 | 1685 / 1674 (1664–1680) / 11768 | 1469 / 1441 (1441–1447) / 11572 | 3161 / 8296 |
| json | slog | 2189 / 2179 (2165–2190) / 11828 | 2645 / 2634 (2602–2635) / 11940 | 2402 / 2373 (2371–2386) / 11872 | 6624 / 18106 |
| json | tracing | 1544 / 1540 (1524–1552) / 2700 | 1920 / 1914 (1912–1967) / 2732 | 1745 / 1719 (1715–1758) / 2684 | 4510 / 15142 |
| json | microjson | 923 / 921 (920–923) / 2540 | 1292 / 1288 (1280–1300) / 2576 | 1146 / 1123 (1121–1133) / 2584 | 2127 / 6639 |
| json | spdlog | 704 / 703 (701–706) / 4376 | 1043 / 1040 (1018–1051) / 4528 | 861 / 841 (839–845) / 4528 | 1281 / 3633 |
| shared | kova | 806 / 804 (803–811) / 540 | 1117 / 1114 (1112–1124) / 648 | 1015 / 987 (981–991) / 648 | 1359 / 4128 |
| shared | phuslu | 750 / 745 (740–765) / 9960 | 1138 / 1128 (1122–1130) / 9972 | 928 / 900 (895–909) / 10036 | 1257 / 2782 |
| shared | zerolog | 933 / 928 (923–930) / 6456 | 1368 / 1359 (1349–1363) / 6564 | 1135 / 1106 (1100–1114) / 6576 | 2013 / 5430 |
| shared | zap | 1291 / 1286 (1261–1293) / 11768 | 1705 / 1694 (1694–1713) / 11896 | 1470 / 1438 (1438–1466) / 11560 | 3237 / 8414 |
| shared | slog | 2197 / 2189 (2173–2234) / 11888 | 2647 / 2632 (2629–2657) / 11960 | 2411 / 2378 (2336–2384) / 11960 | 6665 / 18228 |
| shared | tracing | 2204 / 2198 (2182–2239) / 2604 | 2680 / 2672 (2663–2673) / 2552 | 2459 / 2424 (2419–2440) / 2632 | 7032 / 22568 |
| shared | microjson | 1116 / 1113 (1101–1136) / 2612 | 1542 / 1537 (1533–1553) / 2588 | 1364 / 1325 (1321–1340) / 2552 | 2841 / 8320 |
| shared | spdlog | 701 / 699 (696–707) / 4528 | 1046 / 1043 (1040–1053) / 4552 | 874 / 849 (848–851) / 4392 | 1273 / 3657 |
| text | kova | 815 / 813 (809–820) / 520 | 1067 / 1064 (1062–1069) / 540 | 996 / 982 (975–983) / 660 | 1384 / 4141 |
| text | phuslu | 1281 / 1273 (1268–1285) / 11952 | 1676 / 1664 (1659–1673) / 11828 | 1489 / 1450 (1449–1465) / 11732 | 3176 / 9082 |
| text | zerolog | 5707 / 5685 (5684–5714) / 12504 | 6119 / 6090 (6024–6123) / 12376 | 5905 / 5863 (5860–5874) / 12472 | 20159 / 64051 |
| text | zap | 1495 / 1487 (1473–1502) / 11824 | 1894 / 1884 (1880–1896) / 11960 | 1656 / 1633 (1631–1646) / 11896 | 3945 / 9688 |
| text | slog | 1293 / 1287 (1280–1296) / 6568 | 1675 / 1666 (1654–1673) / 6648 | 1485 / 1462 (1448–1469) / 6576 | 3271 / 9141 |
| text | tracing | 1086 / 1083 (1065–1090) / 2528 | 1448 / 1444 (1429–1445) / 2536 | 1278 / 1262 (1250–1270) / 2604 | 2758 / 9052 |
| text | spdlog | 674 / 672 (669–687) / 4452 | 991 / 988 (979–997) / 4544 | 828 / 815 (808–821) / 4372 | 1182 / 3179 |
| skip | kova | 82.98 / 82.76 (82.56–83.01) / 660 | 82.78 / 82.57 (82.40–82.74) / 676 | 82.85 / 82.61 (82.03–82.64) / 540 | 323 / 1246 |
| skip | phuslu | 7.15 / 7.12 (7.11–7.18) / 6136 | 7.16 / 7.13 (7.10–7.14) / 6196 | 7.15 / 7.12 (7.06–7.14) / 6136 | 27.17 / 101 |
| skip | zerolog | 7.15 / 7.12 (7.10–7.17) / 6320 | 7.15 / 7.12 (7.11–7.68) / 6324 | 7.14 / 7.11 (7.09–7.33) / 6264 | 27.17 / 114 |
| skip | zap | 56.18 / 55.94 (55.23–56.18) / 11608 | 55.50 / 55.26 (55.03–56.07) / 11324 | 56.90 / 56.65 (56.55–56.73) / 11688 | 215 / 896 |
| skip | slog | 17.36 / 17.30 (17.29–17.36) / 6388 | 17.44 / 17.39 (17.29–17.67) / 6456 | 17.36 / 17.28 (17.26–17.50) / 6456 | 67.19 / 147 |
| skip | tracing | 0.89 / 0.89 (0.89–0.90) / 2608 | 0.90 / 0.89 (0.89–0.91) / 2560 | 0.89 / 0.89 (0.89–0.90) / 2528 | 3.29 / 20.03 |
| skip | microjson | 0.90 / 0.89 (0.88–0.97) / 2512 | 0.89 / 0.89 (0.88–0.97) / 2616 | 0.89 / 0.89 (0.89–0.98) / 2560 | 3.29 / 20.03 |
| skip | spdlog | 4.35 / 4.34 (4.32–4.52) / 4260 | 4.49 / 4.48 (4.41–4.55) / 4268 | 4.45 / 4.43 (4.43–4.46) / 4132 | 16.87 / 58.27 |
| many | kova | 783 / 781 (780–781) / 648 | 1050 / 1047 (1045–1051) / 544 | 993 / 955 (954–963) / 600 | 1266 / 3597 |
| many | phuslu | 725 / 720 (715–724) / 9840 | 1088 / 1080 (1078–1097) / 9908 | 899 / 873 (871–885) / 9844 | 1188 / 2737 |
| many | zerolog | 927 / 922 (920–933) / 6392 | 1352 / 1344 (1326–1345) / 6456 | 1121 / 1094 (1082–1096) / 6440 | 1988 / 5375 |
| many | zap | 1294 / 1287 (1274–1299) / 11948 | 1696 / 1686 (1681–1711) / 11752 | 1471 / 1443 (1443–1476) / 11956 | 3201 / 8349 |
| many | slog | 2201 / 2193 (2191–2268) / 11960 | 2650 / 2636 (2625–2659) / 12088 | 2410 / 2380 (2365–2392) / 12068 | 6706 / 18191 |
| many | tracing | 1599 / 1593 (1592–1618) / 3876 | 2005 / 1998 (1978–2013) / 3860 | 1852 / 1826 (1819–1856) / 3868 | 4595 / 15281 |
| many | microjson | 995 / 991 (984–991) / 2956 | 1368 / 1363 (1346–1379) / 2892 | 1210 / 1185 (1184–1210) / 2880 | 2252 / 6674 |
| many | spdlog | 761 / 758 (758–760) / 4628 | 1090 / 1086 (1084–1090) / 4648 | 927 / 907 (906–908) / 4644 | 1347 / 3681 |
| guard | kova | 0.28 / 0.28 (0.27–0.28) / 676 | 0.27 / 0.27 (0.27–0.28) / 672 | 0.28 / 0.27 (0.27–0.27) / 676 | 1.01 / 6.00 |

### Quill with immediate flush

| Row | Lane | `/dev/null` | tmpfs | Pipe | Null cycles / instructions |
| --- | ---: | ---: | ---: | ---: | ---: |
| json | quill | 532910 / 75642 (74804–76514) / 4944 | 532512 / 76063 (75456–76247) / 5036 | 533989 / 76227 (76096–78256) / 4948 | 15830 / 11553 |
| shared | quill | 532325 / 75641 (75076–77371) / 5064 | 532961 / 75979 (74898–77597) / 5060 | 533818 / 76521 (76163–76686) / 5016 | 15788 / 11571 |
| text | quill | 531411 / 73133 (71941–74508) / 4900 | 532763 / 75639 (74361–76326) / 5040 | 533935 / 76770 (76531–77280) / 5032 | 15049 / 10679 |
| skip | quill | 1.38 / 1.36 (1.35–1.52) / 4692 | 1.44 / 1.42 (1.40–1.44) / 4644 | 1.40 / 1.38 (1.37–1.44) / 4776 | 5.06 / 23.27 |
| many | quill | 72695 / 72102 (71828–72322) / 5908 | 72983 / 72404 (72353–72683) / 5924 | 72876 / 71797 (71667–71979) / 5924 | 8748 / 10328 |

### Quill asynchronous and buffered

| Row | Lane | `/dev/null` | tmpfs | Pipe | Null cycles / instructions |
| --- | ---: | ---: | ---: | ---: | ---: |
| json | async | 255 / 253 (252–253) / 15636 | 308 / 306 (303–309) / 15596 | 295 / 275 (275–277) / 17036 | 813 / 3349 |
| shared | async | 264 / 262 (257–263) / 15640 | 323 / 321 (321–322) / 16640 | 309 / 286 (281–286) / 16972 | 827 / 3356 |
| text | async | 218 / 216 (212–217) / 15228 | 250 / 248 (243–248) / 15304 | 242 / 229 (228–235) / 16236 | 668 / 2596 |
| skip | async | 1.45 / 1.43 (1.36–1.48) / 4784 | 1.39 / 1.37 (1.37–1.45) / 4692 | 1.41 / 1.38 (1.38–1.39) / 4812 | 5.10 / 23.27 |
| many | async | 310 / 307 (304–316) / 24884 | 363 / 360 (355–374) / 24956 | 346 / 326 (324–327) / 24868 | 857 / 3407 |
