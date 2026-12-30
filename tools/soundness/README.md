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

## Running the checks

On a machine configured for [the shared Linux queue](../heavy.sh), set `H="$PWD/tools/heavy.sh"` at the repository root. Elsewhere omit `"$H" test --` and `"$H" cases --`. Use absolute paths for `KOVA` and scratch directories. Run commands that name `tools/` from the root, and the short script names from `tools/soundness/`.

For a local check with the installed compiler, use `python3 gen.py OUT --matrix FAMILY --only SUBSTRING` and `"$H" test -- python3 run.py OUT --kova "$KOVA"`. `"$H" test -- python3 run.py probes/ --work W --kova "$KOVA"` materializes and runs hand probes in isolation (use a distinct, disposable `W`, and give `--receipts` outside `W` to resume). For diagnosis, `--backend checked-heap` or `--backend sanitized-runtime [--sanitizer address|thread]` selects a **single** lane, not a full execution verdict.

`python3 tools/test.py full` runs the hand probes and every row `gen.py` writes ([check descriptions](../gate/README.md#checks)). `main` runs neither. Use `python3 tools/test.py full --only hand-probes` or `python3 tools/test.py full --only matrix` to select a single lane. To run individual probes or matrix slices, set `KOVA` to the installed compiler and `OUT` to a fresh scratch directory:

```sh
"$H" cases -- timeout --kill-after=8s 565s \
    python3 -B tools/soundness/run.py tools/soundness/probes \
    --work "$OUT/hand-probes" --kova "$KOVA" --seconds 560 -j 2
```

Use the exit status as the verdict and keep the `programs:` summary and failure logs. Without `--receipts`, this command merges and scores all rows before returning; only exit 0 passes. The work directory holds `results.tsv`, `coverage.json` and `.receipts/logs/`.

For a full matrix run, set `PROGRAMS` to the directory `gen.py` wrote. Use the time cap, at most three workers and a fresh receipt directory:

```sh
R=$(mktemp -d)
# Each call uses one token window. Exit 75 means resume with the same command.
"$H" cases -- timeout --preserve-status --kill-after=5s 565s \
    python3 run.py "$PROGRAMS" --kova "$KOVA" --receipts "$R" --slice next --seconds 560
python3 run.py merge "$R"
```

Add `--verdict-only` to the run command to time just the verdict pass. It exits 1 for a verdict mismatch, 75 if incomplete; remove the flag to reuse the receipts and run execution.

`--slice next` checks all rows before scheduling any new execution. `--slice N` checks and runs only the Nth slice of sorted IDs, reusing previous group-mode receipts in the same plan. A receipt run returns 0 on completion, not success: `merge` returns 1 for a failed or uncovered row. Without `--receipts`, the runner checkpoints in `OUT/.receipts` and merges into `OUT` when `--slice next` finishes. The plan pins inputs, compiler, installed runtime, harness and recipe. Change any of these and start a new receipt directory. Verdict receipts commit in batches and at the phase boundary; interrupted test packs are retried, not credited. Timing lines report wall and child CPU for each phase, with the number of completed rows or group-mode receipts as the denominator (a shape may run in several modes).

Pure-Python tests: `python3 -B -m unittest discover -s tools/soundness -p 'test_*.py'`. Scoped isolation check: `"$H" test -- python3 -B check_equivalence.py --kova "$KOVA"` compares exit status, diagnostic codes, full output and rewritten source bytes from standalone checks against both batch orders, for every matrix family, a planted checker error between clean copies, an uncalled writable iterator with a borrow error, and packages with relative C include paths.

## Self-checking programs

`value_fuzz.py` writes programs that assert their own values, for the native backend: the generator computes each expected value with a model of the program, so a wrong value fails, not only a crash, and a native decline is a finding unless a program of the decline set records its reason. Its docstring lists the axes (loop sources and nesting, what a loop changes, `lock`, task groups, view-returning std calls, value types) and the exit statuses. Per seed it runs `kova check .`, then `kova test --release --internal-checked-heap .`, again with `--sanitize=thread` if the program spawns, and `kova run --release .` if it has a `main`. A finding's program, output and a program minimised to the same signature go to `OUT/findings/<signature>/seed-N/`, the minimised one for the lowest seed of each signature.

```sh
python3 value_fuzz.py show 7                     # the program of seed 7
"$H" cases -- python3 value_fuzz.py run --seeds 0..999 -j 2 --kova "$KOVA" --out "$OUT"
"$H" cases -- python3 value_fuzz.py replay 7 --kova "$KOVA" --out "$OUT"
"$H" cases -- python3 value_fuzz.py declines --kova "$KOVA"
```

`tools/test.py` runs it three ways ([check descriptions](../gate/README.md#checks)): `fast` runs the fixed seeds `0..199` at `-j 6` when this generator or its decline set changes (a regression set: the same programs each run; a known decline passes); `main` and `full` run the decline set and known answers, including for compiler changes. `main` then runs seeds `0..999`; `full` runs two five-minute chunks from a seed that moves each day, printed in the plan and in the summary's seed range, so `replay SEED` reproduces a finding.

**The decline set.** `declines/` holds valid programs the native backend declines today, each a package or a standalone test target whose tests assert their values, with `decline.txt`: the reason `kova` gives (the text after `native test blocked in f:`). `value_fuzz.py declines` runs each with `kova test --release`. When one builds and passes, move it to `tests/cases/` and drop `decline.txt`; when one declines with another reason (a fix that reached the next gap), rewrite `decline.txt`. A new reason `run` finds becomes known by adding its minimised program here.

**Routes.** `--route NAME` (repeatable) picks how each program is built, from `ROUTES` in `value_fuzz.py`: the flags given to every `kova test` and `kova run`. Each route checks the same assertions, so a second path needs only a new entry; `run` counts and saves outcomes per route.

**Recall.** A generator change should still ask the shapes that declined before; `test_value_fuzz.py` checks that seeds `0..999` include each.

## Random functions, two checkers

`receivers.py` checks one class completely: a call's receiver, written as a name, a field, an item, a call, a call of a call or through a writable `let`, beside a later argument that reads or changes the same, an outer, an inner or a sibling place. The table states which rows can free the receiver. It fails if `$KOVA` accepts one of those, or refuses a harmless row that the reference accepts, another compiler:

```sh
"$H" cases -- python3 receivers.py "$OUT" --kova "$KOVA" --against "$OTHER_KOVA"
```

`state_fuzz.py` compares the verdicts of two checkers on random functions in which states meet: null and match proofs, moves, views and loans across branches, loops, nested loops, code that can't run, and temporaries within one statement. `state_gen.py` writes the functions over the types in `state_kit/kit.kova`; more than half of them are valid. What the reference refuses loses the refused statement and is tried again, and each valid function is then changed by one or two steps, so the programs stay close to the line between valid and refused.

```sh
"$H" cases -- python3 state_fuzz.py run --kova "$KOVA" --against "$OTHER_KOVA" --out "$OUT" --count 20000
python3 state_fuzz.py sanitize --kova "$KOVA" --out "$OUT"    # after run --keep N: build and run N accepted functions of each batch, and all that only $KOVA accepts
```

- **What a run says nothing about**: each run counts the constructs of `constructs.py`, and every pair of them, in the bodies that were decided to the end, valid ones and those to be refused apart, prints the pairs it never or hardly saw and writes all to `coverage.tsv`. Read that before calling a run clean. A new construct in `state_gen.py` gets a line in `constructs.py`.
- **The reference** is any other compiler: a release, or the parent of a checker change. A difference is a question, not a verdict: `unsafe` (the reference refuses or warns, this one accepts), `newly accepted` (the reference has `cannot-check`, this one accepts), `verdict` (the reference accepts, this one refuses), `crash` and `hang` are reduced to a small function and printed. The same compiler twice is refused, as it would agree with itself on everything. An error in the kit stops the run, since any error hides `cannot-check`. A run that decided under half of its programs fails, and so does one where both accept under a quarter: then the generator writes nonsense, on which they agree.
- **`sanitize`** needs no reference: it runs accepted functions with `--sanitize`. A report is a hole in the checker or in lowering. With `--against` it says of each whether the reference has it too. Before the others it runs a use after free and a leak made on purpose (`state_kit/faults.kova`), and fails if it doesn't see them. macOS has no leak check. With `--threads` it runs only functions in which two tasks have parts of one value, on real threads with `--sanitize=thread`, and counts those where a task writes it. The tasks of a group start together, behind a barrier: without one, most races never show. Here the control is six deliberate races.
- **`values`** runs accepted functions and compares what they return and leave in their arguments, with `--release` unless `--flags` says otherwise. Each program also runs as a copy that has a copied value wherever a `let` takes a view or the function gives one, `x` for `slot(mut x)`, which gives `x` back, and the right side of an assignment through a call on a line before it. The test calls a function that uses the stack before it reads a result, so a view of an ended frame shows another value. Nothing may change what a view shows while it is in use, so the copy gives the same: `WRONG VALUE` where it doesn't. `NO RESULT` is an accepted program that doesn't build or that crashes. A run that compared too few fails.
- **`names`** needs no reference: it checks each accepted function against a copy that replaces `let` names with the places they name. It keeps read-only names that let a struct field or the left side of `??` borrow a value the place itself would give away. A copy that is refused is a find. The reverse isn't, because a name also holds a borrow.
- **`--only for-let,match`** writes more of some constructs; `--known FILE` leaves out known causes. A batch replays from its number with the same generator and compilers, and `finds.jsonl` keeps every function found whole.

`known_answers.py` needs no reference at all where it can say what is right by construction. For the few programs where it can't, `--against` names one; without it they are counted as `not known`. Where the reference has `cannot-check` too and `$KOVA` accepts, the program is listed as `NEWLY ACCEPTED, NOT KNOWN`, and where only the reference refuses it, as `ACCEPTED, THE REFERENCE REFUSES`: judge both by the design. `UNSAFE, ACCEPTED` is known by construction. `tasks` starts a task in every block a `taskgroup` allows and in nestings of two, and uses the borrowed value inside the group (to be refused) and after it (to be accepted). `loops` does the same for tasks that borrow the items of a list in a loop in a loop, with a change of the list anywhere in the outer one. `senders` gives the sender of a channel away on some paths before a receive loop, which would then wait for ever. `proofs` writes random conditions, branches and loops around one optional and computes what it can hold: a use where it can be null has to be refused. `worlds` gives a `var` what is narrowed from a simulated world, alone, in an array, as an optional or beside an error, by its own name and by writable names of it: a world that ends before the `var` has to be refused, and so has every capability that isn't alone in a name. `lent` gives a view made of two values, places of a parameter or new ones that own nothing, from a function or an iterator, for types whose view is a copy and types whose view is an address (a struct or an enum with an array, a large struct); what is accepted also runs, in development and release, against the same function giving a copy, and with `--sanitize`. `reads` does that for a value read through a call that gives a place to write, for a writable name given as an optional, for an assignment through a call that changes what its right side reads, and for one whose right side is a view of its own target. A part fails too if it decided under a tenth of its programs, or if one is refused only as nonsense, such as for an unknown name: it says nothing of the rule it is about. `--every N` draws one in N programs, others for each `--seed`. Exit status 1 means wrong code accepted, a new accept to judge, valid code refused or a crash. `test_planted_accepts.py` shows that both scripts report a wrong accept, with compilers made to give one.

```sh
"$H" cases -- python3 known_answers.py all --kova "$KOVA" --out "$OUT" --count 20000
```

`ordinary.py` finds valid random programs that `kova check` accepts and a build refuses. `check` doesn't make the facts that lowering reads, so it can accept a body that `test`, `build` and `run` then give up on. The tool checks each program twice, the second time with `KOVA_INTERNAL_FACTS_CENSUS`, which has `check` make and verify those facts, and then runs what both accept with `--sanitize`. It prints how many programs it compared, and fails if they are fewer than `--count`, if no test ran, or if a check made no facts of the programs. It needs no reference.

```sh
"$H" cases -- python3 ordinary.py --kova "$KOVA" --out "$OUT" --count 3000
```

3,231 programs, about 17,000 tests of them run, take 70 s of wall time and 340 CPU-s at `-j 2` on an Apple M4 Pro. `full`'s `facts-probes` lane runs that. A fault that 1 program in 600 has is expected about five times in it; for a rarer one ask for more.

Every name a generated function declares is read, and every `var` and `mut` changed, after the shape under test (`state_gen.used`): a checker may stop at an unused name, and behind the place where it stops a wrong accept can't show. Both scripts print how many bodies were fully decided. Only those prove anything.

A cause worth keeping becomes a hand probe (`probes/fz_*.kova`).

## Damaged source files

The tools above write well-formed programs. `source_fuzz.py` takes the files of `tests/cases`, damages each in one to eight places (words and marks deleted, repeated, swapped, replaced or taken from another case, or the rest of the file cut off) and gives it to `kova check`, which may accept or reject it. A signal, an exit status other than 0 and 1, a panic, a message that says kova has a bug, or a check that takes 20 seconds fails.

```sh
"$H" cases -- python3 source_fuzz.py --start 0 --count 20000 -j 3 --kova "$KOVA" --out "$OUT"
```

A failure prints its seed and the command that replays it, and saves the damaged file in `OUT`. Run the replay command from the repository root. `--replay` checks a scratch copy of the saved file, since the seed alone can select different input after `tests/cases` changes. If you downloaded the failure, point `--replay` at your copy. If the temporary compiler has been removed, set `--kova` to a build of that commit. `tools/test.py` runs it in `main` and `full` from a seed that moves each day, and in `fast` after a change to the script ([check descriptions](../gate/README.md#checks)).

## Programs of many features

The tools above mostly look at one feature at a time, and bugs hide where two meet: a view of an item that the function's own iterator yields, given to a task, or an operand that a later operand's call changes. `mixed.py` writes valid functions in which they meet, runs each in development, with `--release` and with `--sanitize`, and compares it with what a model of it gives. Its areas: `sync` (locks, `hold`, tasks; also with `--sanitize=thread`), `calls` (anonymous functions, iterators, functions of its own), `lets` (every `let` from every kind of source), `operands` (an operand kept while a later one changes its place) and `drops` (parts of a loop's item moved on some paths). `mixed.py --help` says what each compares and what counts as a find.

```sh
"$H" cases -- python3 mixed.py run --kova "$KOVA" --out "$OUT" --seed 20261225 -j 4    # a night's volume; --area calls --count 300 for less
"$H" cases -- python3 mixed.py reduce calls 288 --kova "$KOVA" --seed 20261225 --mode 'test --release'
python3 mixed.py show calls 288 --seed 20261225
```

- **A find** is a `FAIL` line with the command that replays it alone and leaves out the statements it doesn't need; `finds.txt` has each whole. The same files, seed and number always give the same function. Ask first whether the model is right: the order of evaluation and what a view shows after a write are easy to get wrong.
- **Nightly**, `full`'s `mixed-fuzz` lane takes the date as its seed (`20261225`). 9,500 functions take 25 CPU-min and 5 minutes of wall time with 4 workers on an x86-64 laptop, up to twice that on a busy one.
- **`fast`** runs 24 functions of each area with a fixed seed, in development only, after a change to the front end, the checker or the generator (2 CPU-s). If the language outgrows a kit, the run stops with the kit's error, or `check` accepts under half of an area's functions and the run fails. It also fails when a mode ran under nine tenths of the functions that `check` accepts, as when a warning stops them in `--release`.
- **A known bug** gets a name in `KNOWN` and, in the generator, a line that writes its shape seldom and tags it: its finds are counted and don't fail the run. Both go when it is fixed.
- **Not in it**: C, `HandleMap`, raw pointers, an iterator over another iterator, several files or packages.
