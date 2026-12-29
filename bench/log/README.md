# Cost of a log line

**Kova, spdlog and phuslu tie on JSON file output** (within 5% by CPU). Kova loses to the fastest synchronous peer on every `/dev/null` and pipe test and on skipped calls everywhere. It loses on text except on tmpfs, where it ties.

One CPU, one synchronous write per JSON line to a regular file on tmpfs. The table is sorted by median wall time, fastest first. The write includes memory allocation but not storage writeback or durability. Quill runs a background thread and is shown separately below.

| Library | Wall ns/line | CPU ns/line | Peak RSS KiB |
| --- | ---: | ---: | ---: |
| spdlog (no general escaping) — tie | 1028 | 1025 | 4544 |
| Kova — tie | 1038 | 1035 | 544 |
| phuslu — tie | 1081 | 1073 | 10164 |
| tracing-microjson | 1291 | 1286 | 2680 |
| zerolog | 1343 | 1334 | 6644 |
| zap | 1710 | 1699 | 11944 |
| NLog | 1834 | 1828 | 54412 |
| Log4j 2 | 1877 | 1871 | 175604 |
| tracing | 1945 | 1939 | 2700 |
| log/slog | 2608 | 2595 | 11952 |
| pino | 3423 | 3411 | 85280 |
| logrus | 4198 | 4178 | 12452 |
| Python logging | 7016 | 6996 | 14524 |

## Run

From the repository root on x86-64 Linux:

```sh
python3 bench/log/run.py
```

This standalone comparison needs a release `kova` on PATH (or set `KOVA` to its absolute path), permission to count user cycles and instructions with Linux perf, Python 3.11+, `strace` with `-y` and `-xx`, at least 512 MiB free on `/dev/shm` (tmpfs), `chrt`, `taskset`, `curl`, `tar`, `sha256sum`, Clang with libstdc++, Go, Rust with Cargo, Node 20+ with npm, a JDK and rootless Podman. The versions below are those measured, not required patch versions.

The first build downloads the libraries and extracts the .NET runtime from the SDK image; no local .NET installation is needed. npm and NuGet use lockfiles; the .NET SDK image is pinned by digest and the Log4j jars by SHA-256. [build.sh](build.sh) checks the C++ release archives by SHA-256; Go and Cargo use [go.sum](go/go.sum) and [Cargo.lock](rust/Cargo.lock). Build products, `syscalls.txt` and all readings (`results.txt`) go in the generated directory bench/out/log.

The downloaded sources and binaries are not distributed here. Log4j is Apache-2.0, NLog BSD-3-Clause, pino and logrus MIT, and Python logging part of CPython (PSF-2.0). The Rust executable links tracing-microjson (GPL-3.0-or-later), including when running the tracing-subscriber comparison. As in the [other benchmarks](../README.md), use ordinary release builds and one CPU for timing.

## Work and checks

`json` logs info `served` with `path="/items"`, integer `id` from 0 to N−1 and double `ms=id+0.25`. `shared` adds `service="api"` and `shard=7` once on the logger or span. `text` logs the original event in the library's console format. `skip` calls debug at an info threshold, same arguments, no explicit guard. Rust and Quill use their ordinary macros; the other loggers use methods. A separate Kova `guard` control checks `enabled` before building the fields, as in the [logging guide](../../docs/logging.md). `many` splits the JSON IDs into eight contiguous ranges on eight tasks, threads or goroutines sharing the logger. They take turns on one CPU: this tests interleaving, not multicore throughput.

The executable interface is `PROGRAM LANE ROW N`, plus a warm-up count for the slow-starting runtimes when timed. Each kept call reads the clock. `TZ=UTC`, three decimal places, literal `Z`; caching the formatted calendar prefix is fine, reusing a clock reading is not. Before timing, the driver checks 256 calls per combination. `strace -f -ttt -y -xx` records all threads in one trace in syscall entry order and identifies the destination even through duplicate descriptors. The check decodes the bytes each successful `write`, `writev` or `pwritev2` transferred and requires one complete line per call, not just matching totals. Skipped calls must not write. Buffered Quill must batch. Failed attempts and `poll`/`ppoll` are counted separately. The clock can use the vDSO, so its reads are checked by implementation, not counted by `strace`.

The destinations are `/dev/null`, a fresh or truncated tmpfs file and a blocking pipe drained by `cat`. The check parses **all** records (from the trace for `/dev/null`, from the captured output otherwise), compares values including the complete ID sequence (unordered for `many`) and requires each UTC timestamp to fall within the run at millisecond precision. JSON uses the native field layout, including Kova’s `fields` object and Rust’s `fields` object and shared span. The text check accepts the different level spellings, quoting, key order and zap's JSON suffix. The pipe reader copies to tmpfs for checks and to `/dev/null` for timing; its CPU time and memory aren't charged to the logger. For timing, the driver pins the reader to a different CPU when available. To reproduce the single-CPU setup below, run `taskset -c 5 python3 bench/log/run.py` with an available CPU number. With one CPU it runs `cat` at idle priority, so the reader does not routinely preempt a runnable writer. For each kept row `pipe-normal` repeats the first pass for Kova, phuslu and spdlog with a normal-priority reader on the writer's CPU. The `involuntary-switches` column counts involuntary context switches per process. Pipe wall time includes stalls, not a guarantee of a continuously runnable reader.

`overrides.kova` is separate from the round: it replaces every shared field on each line, to check that such lines keep their cost. Its header gives the commands.

## Libraries and differences

- Kova `--release`: `std::log` with typed fields, a nested `fields` object, `with` for shared fields and an I/O task group for `many`. It escapes strings and resolves duplicate keys. It caches the calendar prefix, not the time. On a slow pipe the logger can time out and lose a line; this is not a durability test.
- Go 1.27.5: [log/slog](https://pkg.go.dev/log/slog@go1.27.5#hdr-Performance_considerations) with `LogAttrs`, phuslu/log 1.0.140, [zerolog 1.35.1](https://github.com/rs/zerolog/tree/v1.35.1) and zap 1.28.0 (typed, not sugared). [phuslu's comparison](https://github.com/phuslu/log/blob/v1.0.140/README.md) reports simple calls at 214 ns vs zerolog's 338 on `io.Discard`; [zap's ten-field comparison](https://github.com/uber-go/zap/blob/v1.28.0/README.md) also puts zerolog ahead of zap. Neither establishes a winner with a syscall. phuslu uses its native millisecond format with `TimeLocation: time.UTC`, **without** `EnableTimeCache`: `logger.go` reads `walltime()` for each event. zerolog and zap use a fixed layout, slog JSON needs `ReplaceAttr` instead of its variable precision. slog text already writes milliseconds. phuslu and zerolog console writers parse JSON back into text, unlike their normal fast JSON path.
- Rust 1.98.0: tracing 0.1.45, [tracing-subscriber 0.3.24](https://docs.rs/tracing-subscriber/0.3.24/tracing_subscriber/fmt/) (`tracing`), tracing-microjson 0.3.0 (`microjson`, JSON only). Both use `UtcTime` with time 0.3.55. The [microjson comparison](https://github.com/JacobMillward/tracing-microjson/tree/v0.3.0) reports 425 vs 1,045 ns for an event with fields; [its benchmark](https://github.com/JacobMillward/tracing-microjson/blob/v0.3.0/benches/json_formatting.rs) uses a locked in-memory vector, not stderr. Its handwritten encoder includes both `span` and `spans` when a span is active; tracing-subscriber can omit the redundant list. [eden_logger 0.2.0](https://docs.rs/crate/eden_logger/0.2.0/source/src/schema.rs) quotes ad hoc values and has no numeric float field writer, so it cannot match this JSON.
- Clang 21.1.8, C++20: [spdlog 1.17.0](https://github.com/gabime/spdlog/blob/v1.17.0/bench/bench.cpp) uses the multithreaded stderr sink, unbuffered stdio and UTC pattern time, not a file or null sink. Both C++ loggers use format strings with a known JSON-safe path and fixed shared fields in the pattern. They do **not** pay for general JSON escaping or field merging. The other libraries get typed fields.
- [Quill 14.1.0](https://github.com/odygrd/quill/tree/v14.1.0) has no in-thread synchronous mode. `quill` is a **simulation**: `set_immediate_flush()` makes the caller wait for the backend thread, with unbuffered stderr. `async` uses the normal asynchronous backend and explicitly buffered stderr for batching. Both switch from TSC to the system clock and use UTC. Unlike a [producer latency benchmark](https://github.com/odygrd/quill/tree/v14.1.0/benchmarks/hot_path_latency), the measurement includes draining the queue and stopping the backend. Neither is a synchronous contender.

The following libraries run the single-writer `json` and `skip` cases only:

- [logrus 1.10.2](https://github.com/sirupsen/logrus/tree/v1.10.2#thread-safety): `WithFields` and `JSONFormatter`, no HTML escaping or logger mutex for this single writer.
- [pino 10.4.0](https://github.com/pinojs/pino/blob/v10.4.0/docs/api.md) on Node 24.14.0: synchronous `pino.destination`, `isoTime`, level labels, no process or host fields. Restore blocking mode on pipes because Node makes stderr nonblocking; otherwise the synchronous sink sleeps on a full pipe.
- [Python 3.15.3 logging](https://docs.python.org/3.15/howto/logging.html#optimization): `StreamHandler`, `extra` and a `Formatter` using a reused compact `json.JSONEncoder` and UTC `formatTime`. Unused caller, thread, process and task lookups are off.
- [Log4j 2.26.1](https://logging.apache.org/log4j/2.x/manual/json-template-layout.html) on OpenJDK 25.0.4.1: `MapMessage`, `JsonTemplateLayout`, [direct console](https://logging.apache.org/log4j/2.x/manual/appenders.html) with immediate flush and [SystemMillisClock](https://logging.apache.org/log4j/2.x/manual/systemproperties.html#log4j2.clock.SystemMillisClock).
- [NLog 6.2.2](https://github.com/NLog/NLog/wiki/Fluent-API) on .NET 10.0.16: fluent event properties, [JsonLayout](https://github.com/NLog/NLog/wiki/JsonLayout), synchronous stderr console and [AccurateUtc](https://github.com/NLog/NLog/wiki/Time-Source) instead of cached time.

## Measurements

Kova `09f517b066`, release compiler and standard library, Ryzen 5 8600G, Linux 7.2.13 x86-64. The writer and reader share CPU 5. Three passes per row and destination. Each process makes 200,000 measured calls except 1,024 kept calls for Quill immediate flush and 10 million skipped calls (one million for logrus, Python and Log4j).

Native wall time runs from resuming the child before exec through exit. `wait4` counts CPU across threads. For Node, Java, .NET and Python, the child signals the timer before and after the measured loop. The difference between those readings counts wall time, process CPU across threads and hardware events, including any further compilation or garbage collection. It excludes startup, warm-up and shutdown. The last two raw columns give startup plus warm-up CPU µs and wall ns. Peak RSS always includes startup and warm-up.

Warm-up uses the same destination. Node and Python make 100,000 calls. Java makes one million JSON or five million skipped calls; .NET makes three million JSON or 100 million skipped calls. Shorter runs can time the tiered compiler rather than the optimized code. JIT and garbage collector settings are the runtime defaults.

All 183 checks passed. Each synchronous logger and immediate flush made 256 successful writes for 256 kept lines, none on skip. Kova retried one failed `pwritev2` probe per kept tmpfs check. No other writes failed. Buffered Quill used 5–9 writes. The bare write is a 110-byte preformatted buffer without a clock read; its CPU is not a component to subtract from another row.

### Kova against the fastest synchronous peer

**Wall ns/call**, Kova / fastest peer by wall time. spdlog formats a known-safe template; Kova and phuslu escape typed fields. `many` measures interleaving, not parallel scaling.

| Row | `/dev/null` | tmpfs | Pipe |
| --- | ---: | ---: | ---: |
| json | 768 / 703 spdlog | 1038 / 1028 spdlog | 973 / 864 spdlog |
| shared | 802 / 706 spdlog | 1085 / 1062 spdlog | 1011 / 876 spdlog |
| text | 789 / 672 spdlog | 1026 / 978 spdlog | 967 / 826 spdlog |
| skip | 75.01 / 0.89 microjson | 74.49 / 0.89 microjson | 74.69 / 0.90 tracing |
| many | 770 / 724 phuslu | 1040 / 1087 spdlog | 992 / 895 phuslu |

By CPU, **11 losses, 4 ties and 0 wins**. Kova has the lowest median peak RSS throughout, 520–716 KiB. Each cell below names the fastest synchronous peer by CPU and gives **Kova / peer CPU**. Lower is better. Ties use the unrounded ratio from 0.95 through 1.05.

| Row | `/dev/null` | tmpfs | Pipe |
| --- | ---: | ---: | ---: |
| json | spdlog 1.09 (loss) | spdlog 1.01 (tie) | spdlog 1.13 (loss) |
| shared | spdlog 1.14 (loss) | spdlog 1.02 (tie) | spdlog 1.16 (loss) |
| text | spdlog 1.17 (loss) | spdlog 1.05 (tie) | spdlog 1.17 (loss) |
| skip | microjson 83.92 (loss) | microjson 83.74 (loss) | microjson 83.54 (loss) |
| many | phuslu 1.07 (loss) | spdlog 0.96 (tie) | phuslu 1.10 (loss) |

For the two leading kept-line loggers: CPU ratios **Kova / phuslu** (typed fields and escaping), then **Kova / spdlog** (no general escaping or merging). On text, phuslu parses JSON back into console output.

| Row | `/dev/null` | tmpfs | Pipe |
| --- | ---: | ---: | ---: |
| json | 1.051 / 1.093 | 0.964 / 1.010 | 1.090 / 1.129 |
| shared | 1.093 / 1.136 | 0.978 / 1.022 | 1.122 / 1.156 |
| text | 0.616 / 1.174 | 0.609 / 1.050 | 0.650 / 1.173 |
| skip | 10.129 / 17.261 | 10.393 / 15.941 | 10.376 / 16.886 |
| many | 1.067 / 1.022 | 0.953 / 0.957 | 1.097 / 1.053 |

### Where the CPU goes

* **Kept lines:** on null Kova uses 3,224 user instructions per JSON line vs phuslu's 2,736 and spdlog's 3,633. Shared fields add 315 instructions. Text takes 3,526 vs spdlog's 3,179. On a separate release build with `--internal-symbols`, `perf record -e cycles:u` on null puts 14% of JSON samples in `Logger.emit`, 5% of JSON samples in float conversion (`kova_shortest`) and 9% of shared samples in map iteration.
* **Skipped calls:** on null Kova takes 84× the fastest Rust macro and 10× phuslu. The three fields are built before `debug` checks the level and dropped afterwards. `field` and `Encoder.write_text` account for 40% of samples. Kova executes 1,038 instructions vs Rust's 20. With `if logger.enabled(log::Level.Debug)` around field construction and the call, Kova takes **0.29 vs 74.82 CPU ns/call** (6 instructions). The threshold is fixed; the compiler can simplify the loop. This separate `guard` control is not ranked.
* **Pipe:** Kova uses `pwritev2(RWF_NOWAIT)` for bounded waiting. The counters do not isolate the syscall cost. With an idle reader Kova takes 3,226 user instructions per JSON line vs 3,224 on null.

### Pipe scheduling control

The main results use `chrt -i 0 cat` for every lane. Here is the first pass paired with a normal-priority `cat`, **normal → idle**, each as CPU ns/call / involuntary context switches over the run. These single pairs illustrate scheduling, not a separate ranking.

| Row | Kova | phuslu | spdlog |
| --- | ---: | ---: | ---: |
| json | 1975 / 51,584 → 950 / 4 | 1795 / 44,137 → 865 / 255 | 1818 / 46,735 → 842 / 4 |
| shared | 2018 / 52,426 → 981 / 5 | 1836 / 44,477 → 887 / 539 | 1817 / 46,962 → 854 / 5 |
| text | 1978 / 51,411 → 959 / 3 | 2750 / 61,147 → 1472 / 437 | 1758 / 45,913 → 812 / 4 |
| many | 1985 / 51,589 → 959 / 6 | 1798 / 44,151 → 868 / 480 | 1201 / 12,355 → 905 / 379 |

### All lanes

Cells show **wall ns/call / CPU ns/call (min–max) / peak RSS KiB**; each metric uses its own median. The last column gives `cycles:u` / `instructions:u` per call on `/dev/null`; the driver reports both on all destinations. These count user space, not kernel work.

### Synchronous and bare write

spdlog uses a known-safe format string. Kova and the other synchronous loggers take typed fields.

| Row | Lane | `/dev/null` | tmpfs | Pipe | Null cycles / instructions |
| --- | ---: | ---: | ---: | ---: | ---: |
| raw | write | 389 / 388 (386–390) / 1448 | 692 / 690 (682–693) / 1520 | 546 / 526 (522–537) / 1456 | 166 / 46.58 |
| json | kova | 768 / 766 (764–773) / 660 | 1038 / 1035 (1033–1037) / 544 | 973 / 950 (949–951) / 664 | 1203 / 3224 |
| json | phuslu | 733 / 729 (725–743) / 9816 | 1081 / 1073 (1069–1079) / 10164 | 895 / 871 (865–875) / 9980 | 1197 / 2736 |
| json | zerolog | 934 / 929 (928–933) / 6652 | 1343 / 1334 (1320–1344) / 6644 | 1128 / 1104 (1100–1109) / 6588 | 1987 / 5375 |
| json | zap | 1251 / 1246 (1244–1263) / 11836 | 1710 / 1699 (1692–1709) / 11944 | 1472 / 1445 (1441–1448) / 11948 | 3152 / 8293 |
| json | slog | 2184 / 2174 (2165–2187) / 11756 | 2608 / 2595 (2585–2621) / 11952 | 2386 / 2356 (2351–2363) / 11876 | 6601 / 18118 |
| json | tracing | 1559 / 1554 (1533–1601) / 2736 | 1945 / 1939 (1928–1954) / 2700 | 1772 / 1746 (1724–1764) / 2700 | 4514 / 15138 |
| json | microjson | 936 / 933 (932–934) / 2616 | 1291 / 1286 (1278–1304) / 2680 | 1141 / 1117 (1109–1126) / 2612 | 2184 / 6633 |
| json | logrus | 3797 / 3780 (3732–3900) / 12476 | 4198 / 4178 (4131–4204) / 12452 | 3967 / 3925 (3921–3950) / 12452 | 12768 / 41007 |
| json | pino | 3005 / 2994 (2988–3065) / 85360 | 3423 / 3411 (3401–3433) / 85280 | 3236 / 3205 (3169–3230) / 85472 | 9692 / 25038 |
| json | python | 6621 / 6602 (6557–6669) / 14588 | 7016 / 6996 (6989–7086) / 14524 | 6885 / 6842 (6827–6860) / 14584 | 23906 / 73323 |
| json | log4j | 1474 / 1470 (1442–1499) / 175072 | 1877 / 1871 (1788–1884) / 175604 | 1624 / 1599 (1596–1671) / 176908 | 4043 / 11604 |
| json | nlog | 1393 / 1388 (1377–1456) / 54392 | 1834 / 1828 (1819–1855) / 54412 | 1591 / 1566 (1562–1608) / 54452 | 3677 / 10072 |
| json | spdlog | 703 / 701 (699–707) / 4576 | 1028 / 1025 (1022–1032) / 4544 | 864 / 842 (841–845) / 4304 | 1286 / 3633 |
| shared | kova | 802 / 800 (786–812) / 716 | 1085 / 1081 (1075–1104) / 600 | 1011 / 985 (981–992) / 676 | 1303 / 3539 |
| shared | phuslu | 737 / 732 (728–736) / 10164 | 1115 / 1106 (1105–1120) / 10092 | 905 / 878 (872–887) / 10168 | 1208 / 2782 |
| shared | zerolog | 941 / 935 (929–963) / 6636 | 1373 / 1365 (1353–1367) / 6716 | 1149 / 1122 (1109–1127) / 6628 | 2011 / 5431 |
| shared | zap | 1281 / 1274 (1268–1280) / 11948 | 1754 / 1745 (1731–1748) / 12084 | 1504 / 1473 (1466–1482) / 11704 | 3173 / 8396 |
| shared | slog | 2200 / 2189 (2181–2190) / 11964 | 2654 / 2641 (2632–2694) / 11944 | 2411 / 2377 (2364–2397) / 12072 | 6686 / 18330 |
| shared | tracing | 2216 / 2210 (2201–2211) / 2544 | 2712 / 2704 (2675–2711) / 2536 | 2479 / 2442 (2437–2454) / 2572 | 7042 / 22575 |
| shared | microjson | 1108 / 1105 (1104–1124) / 2616 | 1551 / 1546 (1540–1563) / 2656 | 1372 / 1332 (1318–1362) / 2752 | 2841 / 8327 |
| shared | spdlog | 706 / 704 (692–706) / 4564 | 1062 / 1058 (1047–1059) / 4320 | 876 / 852 (848–854) / 4544 | 1276 / 3657 |
| text | kova | 789 / 787 (778–793) / 648 | 1026 / 1023 (1023–1024) / 672 | 967 / 953 (941–959) / 676 | 1259 / 3526 |
| text | phuslu | 1285 / 1277 (1268–1279) / 12136 | 1692 / 1680 (1663–1687) / 11912 | 1495 / 1467 (1459–1472) / 11820 | 3189 / 9099 |
| text | zerolog | 5669 / 5648 (5626–5656) / 12416 | 6066 / 6043 (6008–6085) / 12504 | 5866 / 5824 (5787–5929) / 12440 | 19993 / 64044 |
| text | zap | 1485 / 1479 (1452–1501) / 12072 | 1914 / 1903 (1894–1922) / 11964 | 1708 / 1682 (1678–1699) / 12348 | 4011 / 9597 |
| text | slog | 1277 / 1271 (1267–1277) / 6700 | 1671 / 1662 (1661–1703) / 6708 | 1451 / 1430 (1427–1438) / 6584 | 3238 / 9165 |
| text | tracing | 1090 / 1086 (1085–1091) / 2576 | 1461 / 1456 (1440–1462) / 2560 | 1287 / 1271 (1246–1286) / 2672 | 2783 / 9052 |
| text | spdlog | 672 / 671 (670–676) / 4544 | 978 / 975 (971–1006) / 4308 | 826 / 812 (809–818) / 4304 | 1187 / 3179 |
| skip | kova | 75.01 / 74.82 (74.37–75.32) / 648 | 74.49 / 74.28 (74.14–74.74) / 648 | 74.69 / 74.45 (74.41–74.68) / 648 | 290 / 1038 |
| skip | phuslu | 7.42 / 7.39 (7.20–7.40) / 6296 | 7.18 / 7.15 (7.14–7.24) / 6404 | 7.21 / 7.18 (7.17–7.21) / 6344 | 27.20 / 101 |
| skip | zerolog | 6.89 / 6.86 (6.80–7.13) / 6360 | 6.94 / 6.91 (6.85–7.04) / 6360 | 7.07 / 7.01 (6.97–7.14) / 6232 | 26.17 / 114 |
| skip | zap | 57.71 / 57.47 (56.99–59.46) / 11772 | 56.74 / 56.49 (55.99–56.66) / 11464 | 56.35 / 56.12 (55.97–56.36) / 11276 | 219 / 897 |
| skip | slog | 17.08 / 17.02 (17.00–17.19) / 6552 | 17.17 / 17.09 (17.06–17.36) / 6548 | 17.14 / 17.03 (17.00–17.12) / 6488 | 65.56 / 147 |
| skip | tracing | 0.90 / 0.90 (0.90–0.93) / 2564 | 0.91 / 0.90 (0.89–0.92) / 2572 | 0.90 / 0.89 (0.89–0.90) / 2596 | 3.31 / 20.03 |
| skip | microjson | 0.89 / 0.89 (0.88–0.90) / 2660 | 0.89 / 0.89 (0.88–0.89) / 2660 | 0.90 / 0.89 (0.89–0.91) / 2540 | 3.29 / 20.03 |
| skip | logrus | 323 / 321 (317–322) / 11540 | 327 / 325 (324–326) / 11804 | 323 / 321 (320–324) / 11716 | 1227 / 4906 |
| skip | pino | 8.73 / 8.71 (8.24–8.81) / 59268 | 9.92 / 9.89 (8.26–11.38) / 59976 | 8.46 / 8.44 (8.28–8.78) / 61016 | 34.11 / 200 |
| skip | python | 162 / 161 (161–190) / 14280 | 164 / 164 (164–166) / 14280 | 162 / 162 (160–163) / 14344 | 626 / 2950 |
| skip | log4j | 60.61 / 60.32 (59.57–63.69) / 170596 | 60.80 / 60.51 (59.80–61.07) / 171576 | 62.90 / 62.60 (61.18–64.39) / 171424 | 232 / 1096 |
| skip | nlog | 10.09 / 10.07 (10.03–10.07) / 43728 | 10.11 / 10.08 (9.96–10.28) / 43732 | 10.02 / 9.97 (9.95–10.08) / 43684 | 39.13 / 161 |
| skip | spdlog | 4.35 / 4.33 (4.31–4.45) / 4268 | 4.68 / 4.66 (4.42–4.68) / 4192 | 4.43 / 4.41 (4.30–4.47) / 4284 | 16.92 / 58.27 |
| many | kova | 770 / 768 (765–771) / 520 | 1040 / 1037 (1033–1043) / 540 | 992 / 954 (954–959) / 672 | 1202 / 3224 |
| many | phuslu | 724 / 720 (718–729) / 9860 | 1094 / 1087 (1079–1102) / 9880 | 895 / 870 (868–875) / 9980 | 1172 / 2737 |
| many | zerolog | 942 / 937 (933–952) / 6580 | 1332 / 1324 (1320–1329) / 6580 | 1132 / 1107 (1093–1113) / 6584 | 1969 / 5363 |
| many | zap | 1294 / 1288 (1282–1292) / 12212 | 1728 / 1718 (1716–1730) / 12092 | 1497 / 1468 (1458–1475) / 11960 | 3204 / 8418 |
| many | slog | 2205 / 2195 (2189–2200) / 12028 | 2637 / 2624 (2622–2679) / 12220 | 2418 / 2386 (2372–2410) / 12148 | 6664 / 18173 |
| many | tracing | 1610 / 1605 (1594–1623) / 3860 | 2005 / 1997 (1972–2003) / 3920 | 1826 / 1801 (1792–1813) / 3956 | 4554 / 15279 |
| many | microjson | 1005 / 1000 (997–1001) / 2912 | 1352 / 1347 (1343–1361) / 2952 | 1212 / 1188 (1178–1206) / 2776 | 2286 / 6667 |
| many | spdlog | 754 / 752 (750–755) / 4644 | 1087 / 1083 (1078–1085) / 4628 | 927 / 906 (905–906) / 4628 | 1341 / 3681 |
| guard | kova | 0.28 / 0.29 (0.28–0.30) / 596 | 0.29 / 0.28 (0.28–0.29) / 676 | 0.28 / 0.29 (0.28–0.29) / 716 | 1.00 / 6.00 |

### Quill with immediate flush

| Row | Lane | `/dev/null` | tmpfs | Pipe | Null cycles / instructions |
| --- | ---: | ---: | ---: | ---: | ---: |
| json | quill | 532638 / 76353 (71964–76427) / 5048 | 534673 / 77480 (76108–78922) / 5032 | 536132 / 78471 (78361–78689) / 5036 | 15619 / 11489 |
| shared | quill | 531911 / 75861 (74617–76109) / 4884 | 533452 / 76964 (76285–77775) / 5040 | 533591 / 77624 (75238–77854) / 5040 | 15627 / 11534 |
| text | quill | 532185 / 75240 (75198–75438) / 5012 | 533467 / 76434 (76148–77521) / 5036 | 534061 / 76646 (73365–78369) / 5060 | 15753 / 10788 |
| skip | quill | 1.48 / 1.46 (1.43–1.47) / 4812 | 1.40 / 1.38 (1.38–1.47) / 4784 | 1.48 / 1.46 (1.36–1.47) / 4692 | 5.11 / 23.27 |
| many | quill | 72508 / 71982 (71918–72362) / 5924 | 72962 / 72372 (72352–73245) / 5924 | 72823 / 71731 (71715–71977) / 5924 | 8421 / 10333 |

### Quill asynchronous and buffered

| Row | Lane | `/dev/null` | tmpfs | Pipe | Null cycles / instructions |
| --- | ---: | ---: | ---: | ---: | ---: |
| json | async | 262 / 260 (254–265) / 15588 | 303 / 300 (299–302) / 16528 | 293 / 274 (270–274) / 17136 | 813 / 3349 |
| shared | async | 261 / 260 (259–262) / 15612 | 326 / 324 (314–329) / 16484 | 307 / 284 (283–285) / 17028 | 820 / 3356 |
| text | async | 220 / 218 (218–221) / 15132 | 251 / 249 (246–250) / 15168 | 243 / 230 (229–232) / 16976 | 674 / 2596 |
| skip | async | 1.45 / 1.43 (1.36–1.47) / 4692 | 1.40 / 1.38 (1.37–1.44) / 4692 | 1.46 / 1.44 (1.41–1.50) / 4708 | 5.14 / 23.27 |
| many | async | 309 / 306 (304–308) / 24876 | 370 / 367 (354–367) / 24940 | 346 / 325 (324–329) / 24960 | 854 / 3406 |
