# Soundness matrix

`gen.py` writes a package and an expected verdict per row. The generator tables state the expected verdict and the language rule that determines it; neither is inferred from a run. `run.py` performs two passes:

1. **Verdict.** Development checks on a copy of each original package, including byte-identical rows. The runner gives up to 32 separate targets to `kova check --internal-check-batch`. Each check runs from its own directory and targets either a standalone file or the package. The compiler validates the installed `std` declarations image once per batch. Each row owns its copy, source trees, reach, C headers, checker state, diagnostics and facts reports. The runner grants one row at a time its own `--timeout`, the same cap as standalone, and keeps each finished record. A timeout settles only that row; a crash or bad frame replays only the affected row alone, from its original sources. If the slice stops an in-flight check before its cap, it has no verdict: resume with untouched rows first and retry interrupted checks alone in queue order. To settle a timeout, the slice must leave room for a full check cap after preparation. Accepting an expected rejection is a `HOLE`; unexpected rejection is `STRICT`; a wrong or unrelated diagnostic is a `SLIP`: a named code missing, or any code that is neither named in the row's `expect` nor an ownership verdict (`driver.OWNERSHIP`, an allowlist: a removed form's habit code or a new code fails rather than passing as a verdict; `fuzz.py` applies the same list, plus the two codes its deliberate violations give that the list leaves to an expect line). None of these gets execution credit. An expected rejection stops here.
2. **Execution.** Put accepted representatives into test packs, one module per representative. Source and test names stay unchanged, including the test name that determines the default simulated-I/O seed. Each test has a distinct file path in the driver report. The default runs the native checking heap and address/undefined-behavior-sanitized runtime, plus the thread-sanitized runtime for rows with `spawn`. Those modes need separate binaries. A missing or invalid receipt, sanitizer report, decline, or missing toolchain isn't a pass. Tests with expected panics or inputs not suitable for packing keep their own package. Each native test child has its own deadline (`--timeout`). A timed-out child is reported by name; a driver/build failure with no complete report fails the pack. A slice stop does not issue a receipt.

**Grouping limit:** this runner groups only byte-identical single-file test programs, not merely similar sources. There is no lowered-IR export in the compiler. An IR key would need to include the reachable callees, types, effects, control flow, drop operations, and test setup; comparing only the test body or ignoring constants can merge different executions. Until a compiler-provided key exists, distinct sources each get a representative.

`coverage.json` lists every selected row and its outcome, the execution group (if any), and each group's required modes, receipts, actual representative IDs and failure logs. A group-mode failure fails **all** rows that map to the group. If a valid driver report names a single failing test in a pack, its neighbors retain their own verdicts. A pack that cannot produce a valid report earns no credit. `results.tsv` includes verdict codes, run status per mode, and failure class. `logs/` beside the receipts keeps the raw output of failures with the pack's label-to-row mapping.

## Execution checks

| Mode | Pays for | Does not cover |
|---|---|---|
| Native checking heap | Invalid/double free, leaks on normal test exit, resize that moves blocks, read/write faults in guarded freed blocks, and changed poison for quarantined small blocks | Small-block stale reads, general heap redzones at every access, accesses outside the quarantine's limits, stack/global redzones |
| Native `--sanitize` | Allocator/LeakSanitizer reports, ASan/UBSan in linked C, and ASan shadow checks on native pointer accesses | Native stack slots have no redzones or lifetime poisoning; native accesses do not get UBSan instrumentation |
| Native `--sanitize=thread` | Races visible to instrumentation in linked C and its synchronization/runtime | A conflicting pair of native Kova memory accesses may not be visible to TSan |

Keep development-mode language checks, including native array/slice index bounds traps. `probes/native_stack_index.kova` shows both the in-range result and the out-of-range trap. Bounds traps do not detect accesses past stack slots or globals, or use of a local after return or scope exit. A clean run is not evidence that these accesses are safe.

## Running on the shared host

For a local check with a ReleaseSafe compiler, use `gen.py OUT --matrix FAMILY --only SUBSTRING` and `$H test -- python3 run.py OUT --kova "$KOVA"`. `run.py probes/ --work W --kova "$KOVA"` materializes and runs hand probes in isolation (use a distinct, disposable `W`, and give `--receipts` outside `W` to resume). For diagnosis, `--backend checked-heap` or `--backend sanitized-runtime [--sanitizer address|thread]` selects a **single** lane, not a full execution verdict.

`tools/test.py full` runs the hand probes and every row `gen.py` writes ([check descriptions](../gate/README.md#checks)). `main` runs neither. Use `python3 tools/test.py full --only hand-probes` or `python3 tools/test.py full --only matrix` to select a single lane. To run individual probes or matrix slices, set `KOVA` to the installed ReleaseSafe compiler and `OUT` to a fresh scratch directory:

```sh
"$H" cases -- timeout --kill-after=8s 565s \
    python3 -B tools/soundness/run.py tools/soundness/probes \
    --work "$OUT/hand-probes" --kova "$KOVA" --seconds 560 -j 2
```

Use the exit status as the verdict and keep the `programs:` summary and failure logs. Without `--receipts`, this command merges and scores all rows before returning; only exit 0 passes. The work directory holds `results.tsv`, `coverage.json` and `.receipts/logs/`.

For a full matrix run, use `$H cases` with the time cap, at most three workers, and a fresh receipt directory:

```sh
R=$(mktemp -d -p /var/tmp kova-receipts.XXXXXX)
# Each call uses one token window. Exit 75 means resume with the same command.
"$H" cases -- timeout --preserve-status --kill-after=5s 565s \
    python3 run.py "$PROGRAMS" --kova "$KOVA" --receipts "$R" --slice next --seconds 560
python3 run.py merge "$R"
```

Add `--verdict-only` to the run command to time just the verdict pass. It exits 1 for a verdict mismatch, 75 if incomplete; remove the flag to reuse the receipts and run execution.

`--slice next` checks all rows before scheduling any new execution. `--slice N` checks and runs only the Nth slice of sorted IDs, reusing previous group-mode receipts in the same plan. A receipt run returns 0 on completion, not success: `merge` returns 1 for a failed or uncovered row. Without `--receipts`, the runner checkpoints in `OUT/.receipts` and merges into `OUT` when `--slice next` finishes. The plan pins inputs, compiler, installed runtime, harness and recipe. Change any of these and start a new receipt directory. Verdict receipts commit in batches and at the phase boundary; interrupted test packs are retried, not credited. Timing lines report wall and child CPU for each phase, with the number of completed rows or group-mode receipts as the denominator (a shape may run in several modes).

Pure-Python tests: `python3 -B -m unittest discover -s tools/soundness -p 'test_*.py'`. Scoped isolation check: `$H test -- python3 -B check_equivalence.py --kova "$KOVA"` compares exit status, diagnostic codes, full output and rewritten source bytes from standalone checks against both batch orders, for every matrix family, a planted checker error between clean copies, an uncalled writable iterator with a borrow error, and packages with relative C include paths.

## Self-checking programs

`value_fuzz.py` writes programs that assert their own values, for the native backend: the generator computes each expected value with a model of the program, so a wrong value fails, not only a crash, and a native decline is a finding unless a program of the decline set records its reason. Its docstring lists the axes (loop sources and nesting, what a loop changes, `lock`, task groups, view-returning std calls, value types) and the exit statuses. Per seed it runs `kova check .`, then `kova test --release --internal-checked-heap .`, again with `--sanitize=thread` if the program spawns, and `kova run --release .` if it has a `main`. A finding's program, output and a program minimised to the same signature go to `OUT/findings/<signature>/seed-N/`, the minimised one for the lowest seed of each signature.

```sh
python3 value_fuzz.py show 7                     # the program of seed 7
"$H" cases -- python3 value_fuzz.py run --seeds 0..999 -j 2 --kova "$KOVA" --out "$OUT"
"$H" cases -- python3 value_fuzz.py replay 7 --kova "$KOVA" --out "$OUT"
"$H" cases -- python3 value_fuzz.py declines --kova "$KOVA"
```

About 0.08 CPU-s a program on a ReleaseSafe compiler: seeds `0..999` take about a minute at `-j 2`; about 0.5 CPU-s on the Debug compiler. `tools/test.py` runs it three ways ([check descriptions](../gate/README.md#checks)): `fast` runs the fixed seeds `0..199` at `-j 6` when lowering, the optimiser, native code, the checker, this generator or its decline set changed (a regression set: the same programs each run; a known decline passes); `main` runs the decline set, then seeds `0..999`; `full` runs the decline set, then two five-minute chunks from a seed that moves each day, printed in the plan and in the summary's seed range, so `replay SEED` reproduces a finding.

**The decline set.** `declines/` holds valid programs the native backend declines today, each a package or a standalone test target whose tests assert their values, with `decline.txt`: the reason `kova` gives (the text after `native test blocked in f:`). `value_fuzz.py declines` runs each with `kova test --release`. When one builds and passes, move it to `tests/cases/` and drop `decline.txt`; when one declines with another reason (a fix that reached the next gap), rewrite `decline.txt`. A new reason `run` finds becomes known by adding its minimised program here.

**Routes.** `--route NAME` (repeatable) picks how each program is built, from `ROUTES` in `value_fuzz.py`: the flags given to every `kova test` and `kova run`. Each route checks the same assertions, so a second path needs only a new entry; `run` counts and saves outcomes per route.

**Recall.** A generator change should still ask the shapes that declined before; `test_value_fuzz.py` checks that seeds `0..999` include each.
