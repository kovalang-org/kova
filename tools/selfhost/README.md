# Compiler comparison

For the default native compiler, local install and reference recovery, see [Development compiler](../gate/README.md#development-compiler). Comparison commands below still take explicit reference and candidate paths.

## Compare against a saved main capture

Build the candidate install in the same Zig mode as the baseline. By default the baseline uses ReleaseFast, and the comparison covers case actions and scoreboard outputs with and without installed std sidecars. The oracle queues the builds and sweeps itself on a shared host; do not wrap the command in `heavy.sh`.

```sh
python3 -B tools/selfhost/oracle.py zig-out/bin/kova --main MAIN_SHA
```

`--baseline-mode Debug` selects a Debug main install, `--recorder-option internal-NAME` enables the named build option, and `--boundary emission` selects the separate fragment pass. Use `--sidecars installed` or `--sidecars absent` to request just one std configuration. `absent` uses embedded std; it does not disable std. The saved captures are native only. The two compilers use the named commit's fixtures, scoreboard sources and case runner at the same absolute input paths. Check changed fixtures and case runners separately; use the two-install form below to compare on other inputs.

Omit the candidate path to fill the store without comparing. Add `--measure` with ReleaseFast on the shared Linux host to save cold `check` and `build` user instruction counts (dev and release) for serde_json, anonymous, frontend, lox and a generated 100k-line package. Set `KOVA_BENCH_MODE` explicitly: `0` for CPU affinity alone, `1` for isolation, or `tight` for tighter isolation. The oracle keys and labels the counts by this setup. A measurement miss takes the `heavy.sh measure` slot and fails if the requested setup is unavailable, rather than falling back. Parity does not require `perf` or a timing mode.

The per-user store is local to the machine. Its key covers the commit and tree, build mode and recorder option, pinned environment, native host and toolchain, and the capture code and package selection. Std and boundary captures share the install but have separate receipts. Toolchain identity checks tool, SDK, Zig library, and system header and library file identities; custom tools must not read mutable inputs outside the keyed toolchain. Use a fresh `--store DIR` after changing such inputs, or use the two-install form for custom compiler commands with arguments. Do not change the toolchain during a comparison.

One store lock protects the fixed input paths and prevents eviction while a comparison reads receipts. The first request builds and publishes via a directory rename; an interrupted request's staging area is discarded on the next access. The store keeps three recently used commits and up to four build variants per commit. Checkout files and build-local caches are discarded, not retained alongside the receipts. Printed store paths are diagnostics, not permanent installs: a later request can evict them.

## Compare two installs directly

Build and install `kova` and the case runner with `zig build install cases-runner`. The paths may name the same install: the harness runs copies from different paths. The `fast` smoke builds the formatter in `compiler/` in a disposable development copy, checks it against [fixed examples](formatter_smoke.py), and runs the package tests when `compiler/` changes.

```sh
# Standalone examples, without a compiler install or case runner
python3 -B tools/selfhost/formatter_smoke.py --formatter PATH_TO_KOVA_FORMAT

# Build the formatter and check the same examples
python3 tools/test.py fast --only selfhost

# Full case corpus and scoreboard packages on x86-64 Linux
# Use a delegated cgroup scope on Linux (on a shared host, use tools/heavy.sh cases).
systemd-run --user --scope -p Delegate=yes -- python3 -B tools/selfhost/oracle.py \
    zig-out/bin/kova /path/to/other/kova --scoreboard --jobs 1
```

`--filter TEXT` selects case paths containing `TEXT`, `--sidecars absent|installed|both` selects the std install configurations, and `--package DIR` adds a package. `--packages-only` omits fixtures when comparing packages. `--boundary front-end|command|emission|placement` selects a single boundary. With `--boundary front-end` or `--smoke`, `--formatter EXE` compares the right side using a file formatter that takes a source path and writes formatted bytes to stdout or parse diagnostics to stderr. `--scratch DIR` places the disposable comparison directory under `DIR`.

- **Front end:** each case source alone, in its original and untidy form, plus an idempotence pass. The batch check adapter injects a standalone-C rejection to stop before type inference; it excludes that package-selection diagnostic from the parse comparison. This is not a check of cross-file parsing or type resolution.
- **Command:** the [case runner](../../tests/cases/README.md) keeps its fixture actions, build modes, prerequisites, time limits and independent snapshot checks. The harness compares action order, exits, separate stdout and stderr (one terminal stream for a pseudo-terminal), explicit build products, and `.kova` files after `check` writes and development tests. Packages compare `check`, `build` and `test` in development and release. The scoreboard selection does not run the timed workloads.
- **Emission:** a separate pass collects the result hash dump's fragment rows, including duplicate symbols in different images. Dumping can change diagnostics, so the command comparison and its snapshot checks run without it. An action that could emit must have a dump, even on a refusal. For a run the fixture signals, a separate compile captures the fragments before launch: a stopped launcher might not get to write the dump. Equal empty dumps count as skips, not fragment parity. The image, symbol, and combined, code, data, fixup and PC hashes count; cache keys and hit counters do not. The `frag-order` rows compare separately by image and ordinal, keeping the form and payload at each position. They describe emission, not final placement; older dumps give no order evidence. Other boundaries can supply their own rows to the same comparator.
- **Placement:** another pass compares successfully published hosted images, without enabling the emission recorder. A cold probe requires both a shared test server and per-test helpers (`--internal-test-timeout`). Set `KOVA_INTERNAL_IMAGE_PLACEMENT` to an existing absolute directory, private to one command, to capture the same receipts manually. A program and a test server each have one image; per-test files are keyed by their qualified entry symbol, not launch order. The loader reports fragment identities and actual section, region, trampoline, entry and root offsets from the image base. Empty directories are valid for refusals, cached passes and written routes; executable and library bytes in the command pass cover written placement. Use a baseline install and case runner that support placement when selecting `--boundary placement`.

The command comparison substitutes the launcher in test replay records because the compiler installs have different paths. On Linux, the heap-overflow, granule-edge and exported-handle fixtures deliberately elicit AddressSanitizer reports. In these reports only the PID, mapped addresses and the random executable directory component are replaced. Stack offsets, build IDs, access details and shadow bytes still compare. Some `ar` implementations stamp members (including the symbol table) with build time; only timestamps in the observed wall-clock interval qualify for that exception. Fixed timestamps outside that interval and all other archive bytes compare exactly.

Each side starts with fresh files and isolated temporary, home, XDG and case caches at the same spelled paths. The harness fixes source mtimes, epoch, locale and Git commit dates, and passes both sides the same `CC`, `PATH` and SDK inputs without inheriting internal compiler switches. Fixture overrides still apply. Command and emission comparisons probe both std pack forms and the declarations image to verify the requested sidecar configuration. Only eligible target skips and matching empty emission observations are allowed; missing receipts and other fixture skips fail. Matching outputs are not proof of correctness.

For independent native stage inputs, see [Compiler seam fixtures](fixtures.md).

## Score partial compiler installs

`cases_runner.py` counts `check`, `build`, `run` and `test` actions from `tests/cases`. For cases and actions, `exit and streams equal` counts matching invocations and command results (including terminal and redirected output), independently of files and compiler dumps. The TSV calls this `streams_equal`. The adjacent `equal` count also requires matching files, checked rows and applicable image evidence. A case counts only when every action meets the column's condition. The scoreboard groups action verdicts by command and subject and ranks named refusals. Its TSV gives each action's verdict, fixture label and occurrence, and, for a difference, the first different stream, file, image or checked row with a short diff.

```sh
zig build cases-runner
python3 -B tools/selfhost/cases_runner.py zig-out/bin/kova path/to/candidate/kova \
    --candidate-commands=check --output cases-scoreboard.md
python3 -B tools/selfhost/cases_runner.py zig-out/bin/kova zig-out/bin/kova \
    --sidecars=both --output cases-self-control.md
```

Give both executables as installed, with `kova-runtime/` beside them where needed. Use `--runner` for a separately built fixture runner. The default is the native ordinary lane, without installed std sidecars. `--sidecars=installed` or `both` requires the sidecars and verifies the reference uses them. `--filter TEXT` narrows the cases by path; `--cases FILE` selects exact paths, one `subject/case` per line. `--scratch DIR` places temporary copies and traces under `DIR`. The runner queues itself on a shared host and runs up to three workers; use `--jobs` to reduce that width.

The scoreboard observes the ordinary fixture actions and a real release check where the ordinary pass only probes the formatter. Both sides run from the same absolute paths with fresh files and the oracle's pinned environment. They compare exit, stdout and stderr without rewriting test replay lines. PTY fixtures compare the combined terminal stream, number of steps typed and whether the mode was restored. The inventories cover each action's workspace, explicit build directory and private `$TMPDIR`, separate from runner files and compiler caches. Regular redirected output also compares byte for byte. The reference's default test decides whether the fixture proceeds to runs and C library builds. A candidate refusal cannot prevent a later independent action. A missing input from a previous candidate action is a difference, not a reference skip, unless an earlier candidate action was refused: then the refusal blocked it too, and it counts as unported. So does a later action whose only difference is files that the reference's refused action wrote (workspace, `$TMPDIR` or build directory), while those files still differ. Missing host prerequisites get a case-level skip with the runner's reason. The scoreboard does not judge `expected.txt` snapshots or run `doc` and external C host actions; the ordinary case suite still runs those checks independently.

`record_case.sh` requests evidence in each numbered action directory. The TSV's `stream` column names two kinds of `differs` in addition to the command fields:

- `rows`: all four commands compare the [checked-body receipt](../checked_bodies.md) at the absolute path in `KOVA_INTERNAL_CHECKED_BODIES` (`receipts/<case>/<action>/bodies.tsv`, numbered from zero, including skipped slots). Write `checked-bodies`, a tab, `3` and a newline even if no check starts. Follow [the Zig writer](../../src/checker/body_receipt.zig) for the version 3 TSV. Lane, body and event rows compare in order, including the tree and fact digests. Summary-store `world` and `cache` rows, including sampled containment, are not checked output. A compiler that only encodes neutral `core-N.ksc` fixtures does not yet implement this command receipt.
- `bytes`: native development `build` compares the files in the product directory byte for byte. With no written product, including hosted `run` and `test`, the comparison uses the Emission pass's `frag` and `frag-order` rows from `KOVA_INTERNAL_RESULT_HASHES`. Both sides must write the dump even when neither emits fragments. Matching empty sets mean no fragments to compare, not proof of an image. Release, sanitizer and explicit target actions keep their ordinary file checks. For a run the fixture signals, the launcher may not survive to write its receipts. As in the Emission pass, the compiler must honor `KOVA_INTERNAL_RESULT_HASHES_ONLY=1` to capture that compilation before running the program.

A missing reference dump fails the comparison. When command results agree but the candidate lacks a required dump, the action is `unported`, with the missing evidence named. It cannot make a case fully equal. The scoreboard collects the dumps on the action itself except for signalled runs; use the separate Command pass above to check diagnostics without result hashing.

The reference cache keeps complete action traces per case, including checked receipts, fragment dumps, file bytes and the scheduling result. The key covers the installed reference, case contents, fixture runner, recorder, sidecar lane and reference environment. Command lines and streams compare without the disposable scratch roots and worker slot numbers. Files still compare byte for byte, so the reference reruns cases that write their scratch paths into files. Candidate actions always run. `--reference-cache DIR` selects a new cache, for example after changing a custom toolchain. The default per-user cache and scratch space use the system's persistent temporary directory. Concurrent misses for one reference configuration share a capture lock; hits do not wait for capture. After the last reader finishes, the cache retains four recently used configurations, up to 4096 case versions each. These limits count entries, not bytes. Older unversioned cache directories are not pruned. The cache can be removed when no comparison is running.

An unimplemented command must be left out of `--candidate-commands` (default: all four). An implemented command can refuse with exit 1 or 125 and `error[unported]: REASON`, or with the thin check command's exit 3, empty stdout, and a single `unported: REASON at SITE` line on stderr. Grouping keeps the reason, not the site. None of these refusals passes a ratchet row. The command ratchet pins command behavior: it rejects changed rows but permits a missing candidate checked-body recorder when all command fields agree. A sweep returns nonzero for differences or an empty observation, not for named refusals.

For a thin checker that takes its bootstrap std as external inputs, set `KOVA_SELFHOST_STD_SOURCE` to the matching std source directory and `KOVA_SELFHOST_STD_PREFIX` to the reference install's std prefix image. The runner resolves both paths before staging and passes them only to the candidate. Use `--candidate-commands=check` and leave the installed sidecars lane off for an executable that does not yet ship std sidecars.

On x86-64 Linux, `main` checks `cases-ratchet.tsv` in the [compiler-package lane](../gate/README.md#compiler-package-on-x86-64-linux). Python captures the rebuilt package compiler’s checks and compares them against the [reviewed baseline](check_baseline/README.md), without running the Zig compiler or case runner. Keep rows in fixture order and update the reviewed baseline with any new check. The comparison selects just those cases but preserves their preceding actions and edits. The same step checks for crashes and malformed refusals in every candidate check action. A separate inventory runs across all cases to find crashes beyond the first refusal. Diagnostics and named refusals can pass the no-crash check, but not an equality row.

One warm check has two reviewed receipts: `memory/dev_array_init_stack`, `check`, `format check`, occurrence **2**. Zig [replays a summary](dev_array_init_stack.zig.tsv). Kova [checks the body again](dev_array_init_stack.kova.tsv): the filled array creates a type in the body, and `unchanged_job()` deliberately excludes such bodies from summary reuse because replay would not restore the new type. The reference observation and candidate output must match their full recorded checked rows, including the lane, body and resolution events. A missing dump, refusal, change on either side or even Kova starting to replay the summary fails. The first check still compares directly. The candidate needs its verified runtime identity (`KOVA_SELFHOST_RUNTIME_ID`) for ordinary cache probes.

Use `fast --only command-ratchet` to run it directly. For a manual parity comparison with a different install, set `KOVA_COMMAND_CANDIDATE` and, if it implements fewer than four commands, `KOVA_COMMAND_CANDIDATE_COMMANDS`.

On Linux x86-64, `python3 tools/test.py fast --only command-ratchet` and `python3 tools/test.py main --only compiler-package` default to `baseline-python`. To compare the same candidate with the live reference instead, set `KOVA_COMMAND_QUALIFY=live-python`. For baseline review, compare the results of both runs as described below. Each explicit qualification gets a fresh receipt. The candidate is automatic, the sidecars absent, and no qualification reads or fills the reference cache.

| Value | Expected checks and default-test decisions | Candidate checks and separate all-case inventory |
| --- | --- | --- |
| `live-python` | Cold reference with the original runner | Python |
| `baseline-runner` | [Reviewed checks](check_baseline/README.md) | Original runner |
| `baseline-python` (default) | Reviewed checks | Python |

For hosted comparisons, dispatch `tests.yml` at one fixed revision with `tier=main`, `only=compiler-package`, `at=<commit>` and `qualify` set to `default` or one of the three values above. All modes validate baseline integrity. Only the baseline modes use its expectations or default-test decisions.

Require matching seed, bootstrap generations, rebuilt package compiler and runtime hashes across runs. For the Zig reference and case runner, compare the source revision, pinned Zig version, platform and build command. Keep their executable hashes for provenance within each run, not as a cross-run equality test: both ReleaseFast binaries include the temporary checkout path in debug information, and the default Zig target uses the host CPU.

Other package checks still use the reference. Compare `commands.tsv` from each compiler-package artifact in `cases-ratchet.tsv` order. Check the inventory counts and individual skip reasons in `commands.log`. Qualification checks the ordered check arguments and occurrences for every eligible fixture; only target exclusions from `needs.txt` count as skips.

## Inventory thin-check refusals

With the same bootstrap std inputs, run `python3 -B tools/selfhost/check_inventory.py path/to/candidate/kova --output check-inventory.md`. On a shared host, prefix the command with `tools/heavy.sh cases --`. The inventory uses the runner's check actions only, without installed std sidecars. `--runner`, `--filter`, `--jobs` and `--scratch` work as in the scoreboard.

Pass `--cases-dir DIR` with a new or empty directory to write one `<slug>.txt` per reason. Find the slug in the TSV's `Slug` column and pass the file directly to `cases_runner.py --cases FILE`.

This pass counts distinct reasons per case, not the number of actions stopped at the first refusal. It continues at declaration and body boundaries where possible. Unreached records count discarded body tails and other work the partial check could not do. The sole-blocker column excludes cases with unreached work; even without a refusal, the inventory does not establish parity. The scoreboard remains the parity check.

To inspect individual records, set `KOVA_SELFHOST_INVENTORY` to a file when running a single thin `check`. It appends tab-separated `kova-inventory` rows: `gap` and `unreached` give the location and reason. The final `bodies` and `end` rows have empty locations and give the number of bodies attempted and exit status, respectively. Both fields after the row kind are base64-encoded. Leave the variable unset for ordinary checks.

## Compare program launches

`launch_receipt.py` compares how the Kova port and a Zig-built install start programs: the launch state a `run` takes before its runtime starts, the relay that restores it and executes a written program, the signal scope, qemu-user's relay, the macOS parent guard and the hosted helper's checks. Its probe (`launch_probe/`) writes what it found as it started: arguments, open descriptors with their kinds and close-on-exec flags, ignored, handled and blocked signals, core and open-file limits, the parent-death signal and its process group. Each row compares status, output, error output and the temporary directory or the helper's report byte for byte, and the last line counts expected, matched, unmatched and skipped rows.

```sh
python3 -B tools/selfhost/launch_receipt.py zig-out/bin/kova "$(mktemp -d)/launch"   # this host
python3 -B tools/selfhost/launch_receipt.py --host linux-arm64                        # arm64 Linux
python3 -B tools/selfhost/launch_receipt.py --host macos                              # macOS
```
