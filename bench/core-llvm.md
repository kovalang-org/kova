# Core SSA through LLVM

The LLVM oracle is not a Kova build mode. The release control sends `--release` core graphs through Clang `-O2`, removing development call tracing and selecting the release runtime. Use it to assess the gap that remains after tracing is removed. The two dev lanes (L9 and LLVM) use the same development core graphs and include development call tracing and the dev runtime. Matched C compiles the captured C with Zig's Clang `-O2` and links the installed heap and musl. Kova via C is the same Kova programs compiled to C by Kova's earlier back end and then by Clang `-O2`: the archived executable of the [frozen C reference](README.md#frozen-c-reference), including its captured runtime and libc. Neither C lane is a same-graph comparison: the remaining gap can include lowering, runtime, standard library, and source differences.

Without sanitizers, the oracle prints fixed-size Core copies and fills as nonvolatile `llvm.memmove` and `llvm.memset` intrinsics with byte alignment. Core does not promise disjointness or stronger alignment for these operations. The intrinsic form lets LLVM lower short copies inline even with the IR passes disabled (`-Xclang -disable-llvm-passes`), so a codegen-only comparison does not charge the IR optimizer for recognizing those libc calls. Runtime-sized calls are unchanged. Sanitized builds keep their range checks and opaque libc calls so the sanitizer interceptors still see them.

For [`frontend`](frontend/README.md), select `--reps 1 --only frontend`. It compares native release with LLVM release and the original Zig front end, without the frozen C reference. `REPORT.md` shows whole-process CPU and the native-to-LLVM ratios for lex, parse and format elapsed time.

## Results

Compiler sources of 2026-12-04, compiler built with Zig 0.17.1 `ReleaseSafe`. AMD Ryzen 5 8600G, x86-64 Linux, system Clang 21.1.8 for core IR, Zig Clang 22.1.8 for matched C. Seven rotating rounds on CPU 5 under `measure-quiet`, after building all lanes and running one untimed check per lane. All 245 timed runs pass the checksum oracle. Map, LRU and set also verify that every lane reads the same pinned hash seed. CPU is user plus system; ratios are medians of within-round ratios.

| Workload | LLVM `-O2` release control (ms) | Release / matched C | Release / Kova via C | Matched C (ms) | Kova via C (ms) | L9 dev (ms) | LLVM `-O2` dev (ms) | 1-min load, start → end |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `sieve-main` † | 889.18 | 0.99× | 0.91× | 901.17 | 974.66 | 1,829.09 | 914.20 | 3.64 → 3.52 |
| `sort-main` | 725.80 | 1.20× | 1.61× | 601.78 | 453.96 | 2,512.05 | 1,401.59 | 5.61 → 4.60 |
| `json-main` † | 363.05 | 0.85× | 0.81× | 403.66 | 444.10 | 1,099.69 | 941.39 | 3.75 → 3.64 |
| `map-main` † | 407.16 | 1.34× | 1.14× | 311.01 | 369.95 | 1,747.17 | 1,663.67 | 4.60 → 3.92 |
| `lru-main` | 358.28 | 1.14× | 0.92× | 304.09 | 363.66 | 2,398.99 | 2,206.36 | 3.92 → 3.34 |
| `trees-main` † | 797.10 | 1.58× | 0.85× | 503.27 | 932.68 | 2,032.67 | 1,615.69 | 3.34 → 3.75 |
| `set-main` † | 304.30 | 1.29× | 1.11× | 240.74 | 291.51 | 1,688.30 | 1,653.71 | 3.52 → 3.45 |

† Source changes since capture: map uses `chunks(2)` for pairs; trees changes loop and match syntax; JSON changes match syntax, range bounds and result spelling; sieve rewrites three-part loops as condition loops; set parenthesizes range bounds.

The quiet slot excludes concurrent build and census jobs; an ordinary test job can still run on other CPUs. Full CPU sample range divided by lane median is 7–33% for the release control and 4–37% for matched C. Differences near the noise are not resolved. Sort's matched-C system CPU ranges from 92 to 303 ms while matched-C user CPU stays at 408–433 ms. The paired release/matched **user-cycle** ratio is 1.65×, the same as in a separate seven-round counter run at load 2.55–2.77. In that run the CPU ratio is 1.59× (715.20 vs 447.95 ms); the difference between the CPU ratios is largely in matched C's system time, not in the comparison loop.

## What accounts for the gaps

Shares below are period-weighted user cycles from three `perf record` runs per lane at one-minute load 3.35–3.45. The symbolized release images have byte-identical executable segments to their timed counterparts. Sieve is near parity and JSON shows no release-control loss against either reference in this run. These profiles locate where the core build spends time, but do not measure the separate cost of each difference.

- **Map:** `Map.get` accounts for 46–48% and table rebuild for 19–21% of release-control cycles; matched C spends ~99% in `main`, with both paths inlined. Core `get` writes a tagged result through a pointer; the caller reloads it. Rebuild calls an indirect hasher with a key in an addressable home. Both lanes use the same pinned seed and SplitMix64 finalizer, but core calls an out-of-line seed getter even for inlined hash arithmetic; the getter and rebuild callbacks themselves take under 3% combined. The probe/rebuild bodies and their boundaries, not a different hash algorithm, are where the residual shows up. The pair-iterator source change is not separately priced.
- **LRU:** At 1.14× matched C the CPU gap is near the threshold. Index `Map.get` takes 40–43% of release-control cycles and stays out of line, returning a handle through memory; matched C folds the lookup into `main`. Both keep `detach` out of line and check handle generation and bounds. The measurements do not isolate a handle-check penalty.
- **Trees:** Core spends 18–21% of cycles in the generic cleanup walk, which pushes and pops 24-byte tagged work entries. Matched C inlines a tree-specific free walk into `main` (13–14%, including other work). Both builds allocate the same 24-byte node payloads and copy recursive results from temporaries, but core calls `kova_resize` with a null pointer to allocate, reaching the heap's realloc path; captured C calls `malloc` directly. Cleanup and allocator entry paths differ even with the same installed heap. The faster result against Kova via C is not an isolated lowering comparison.
- **Set:** `Set.contains` takes 43–47% and rebuild 22% of release-control cycles, versus ~99% in matched C `main` with inlined lookups and rebuild. Core still calls the seed getter and the rebuild uses an indirect hash callback, but it passes the key as a scalar (unlike Map) and the two helpers account for under 3% combined. The profiles point to lookup/rebuild rather than a different mixer or allocation time; they do not price the call boundary or weaker address facts separately.

## Sort: comparator boundary control

On the unmodified release graph, `quicksort` including partition takes 41–42% of user cycles and the indirect comparator 30–32%; matched C spends 77–78% in `quicksort` with its comparator inlined. Core sends two 8-byte records through stack homes per partition comparison, reloads the item to write to `room`, and retains callback calls in insertion sort and pivot selection. There is no extra per-item bounds trap. Copy-back has weaker address facts in core, and the first run uses `memmove` instead of the capture's element loop; the earlier dev profile attributes 63–65% of dev cycles to trace helpers alone. The profile by itself cannot prove how much of the release gap the comparator boundary causes.

The scratch experiment changes only the comparator sites in the *same* unoptimized release IR: replace all 13 indirect `i1` callback calls with calls to the one comparator used by this program. One variant calls the original pointer-taking function directly. The other loads each eight-byte record into an `i64` and calls a direct scalar comparator (high 32 bits unsigned score, low 32 bits unsigned ID; compare score first, ID on ties). The two IR edits keep the sorting algorithm, input, and checksum unchanged. Compiling with the original oracle flags and linking with the same runtime yields byte-identical executables for the two edits: LLVM inlines the known comparator and eliminates its argument homes in both.

Three rotating rounds on CPU 5 under `measure` (not a quiet slot), one-minute load 7.97 → 7.66; all 15 timed runs pass the original checksum. Ratios are paired within this experiment.

| Sort lane | CPU (ms) | CPU / matched C | User cycles / matched C | Instructions (G) |
| --- | ---: | ---: | ---: | ---: |
| Unmodified release control | 730.73 | 1.37× | 1.659× | 11.044 |
| Direct, address arguments | 452.03 | 0.85× | 1.021× | 6.971 |
| Direct, scalar arguments | 465.39 | 0.87× | 1.034× | 6.971 |
| Matched C | 533.80 | 1.00× | 1.000× | 7.147 |
| Kova via C | 452.34 | 0.84× | 0.971× | 6.931 |

Making the target known removes ~95–97% of the excess user cycles over matched C and saves 273–279 ms of paired total CPU. Both edits close the measured CPU gap; matched C pays more system CPU in this run, so the sub-1.0× ratios do not establish a faster sort loop. The original 1.59× CPU run has the same 1.65× user-cycle gap that this intervention nearly eliminates. This identifies the callback boundary and the work it prevents LLVM from eliminating, not the price of the indirect branch alone. The two edits produce the same code, so their timing difference is noise. The remaining 2–3% in user cycles is not isolated by this test; copy-back and address facts still differ from C.

## Reproduce

Every row compares with the [frozen C reference](README.md#frozen-c-reference), a private capture that is not published, so this comparison runs, and these figures reproduce, only where it is present; elsewhere `core_llvm.py` stops before building. Build a compiler with the core SSA oracle and its installed runtime, then run:

```sh
python3 bench/core_llvm.py /path/to/new/output --kova kova-out/compiler/bin/kova
```

Use `--only sort-main` to repeat sort alone. Add `--reps 1` with one selected row for a single round without a quiet slot. For normal runs the driver builds all five lanes before acquiring the quiet slot; add `--hold-tests` only if test jobs should also be excluded. `receipt.json` records input provenance, build commands, per-round CPU times and paired release-control CPU ratios. Raw core IR is in `llvm-o2-release/core.ll` and `llvm-o2/core.ll` under each workload; per-round counters and oracle outcomes are in `runs/<row>/result.json`.

On macOS arm64, `--macos` runs the comparison on the Mac `KOVA_REMOTE_HOST` names, through [`tools/remote_run.py`](../tools/remote_run.py), at `--at` (default `HEAD`):

```sh
KOVA_REMOTE_HOST=mac python3 bench/core_llvm.py /path/to/new/output --macos --reps 10
```

The Mac builds a development kova at that commit, then with it each selected row's Kova release and LLVM release lanes (the host's `clang`), and Zig `ReleaseFast` for `frontend`, the default row. `--only` takes any scoreboard row with a Kova package; rows other than `frontend` have no reference lane there. Timing waits for the Mac's one-minute load to fall to `--max-load` (default 2) and runs the Mac's bench-quiet hook, as `targets.py` does. Each lane runs once untimed, then in `--reps` rotating rounds, each output checked by the row's oracle. `REPORT.md` gives CPU time and the process's own cycle and instruction counts (macOS's per-process counters, which `/usr/bin/time -l` prints) per lane, with the front end's phases; `receipt.json` keeps every reading.

For diagnosis, replace `-c` with `-S -emit-llvm` in the oracle's Clang command (`llvm_object` in [llvm_image.kova](../compiler/src/llvm_image.kova)) and the matched C compile command in the receipt. Record user cycles with `perf record -e cycles:u -F 4999` under the same quiet wrapper, using the prepared launcher and inputs (including the pinned seed). To preserve runtime symbols in the release-control image, use `KOVA_INTERNAL_LLVM_IR=core.ll kova --internal-llvm --release --internal-symbols /path/to/package`. Match private LLVM bodies by their function-section bytes from a separately compiled object, ignoring relocation fields. The headline CPU times do not include profiling.

To repeat the sort edit, build the unmodified `bench/sort/kova` in three fresh output directories using `KOVA_INTERNAL_LLVM_IR=core.ll kova --internal-llvm --release --out-dir=.` with the package's absolute path. For each edit, also set `KOVA_INTERNAL_LLVM_CLANG` to a wrapper that copies the input `.ll` (the argument after `-c`), edits the copy, then runs Clang with only the input path changed. This leaves the raw release IR intact and lets the oracle link all three variants with the same runtime.

- In the release IR, find the comparator definition after `; core closure | c0.FP4:sort4:sortN4:main`, the anonymous function in `main` (`@kova.3` in this capture). Find the 13 `call i1 %v…` instructions that take four pointer operands: closure context, left record, right record, inherited site. For the address control, replace only the indirect callee at those sites with the comparator symbol.
- For the scalar control, insert two `load i64` instructions with `align 1` from the original record operands just before each of those calls. Call a new `internal i1` function with parameters `(ptr, i64, i64, ptr)`, using the same context and site. In that function, shift both records right by 32 bits and truncate to `i32` for the scores; truncate the original records to `i32` for the IDs. Branch on score equality and return the unsigned less-than comparison of IDs on ties or scores otherwise. Leave the other instructions and the original closure definition in place in the input IR.

Run each executable with no arguments and require status zero and empty stdout/stderr (the main checks `725857544`). Compare the two edited executables before timing.
