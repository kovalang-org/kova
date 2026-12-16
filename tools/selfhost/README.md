# Compiler comparison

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

Build and install `kova` and the case runner with `zig build install cases-runner`. The paths may name the same install: the harness runs copies from different paths. The `fast` smoke builds the formatter in `compiler/` in a disposable development copy, compares it with the Zig front end, and runs the package tests when `compiler/` changes.

```sh
# Small front-end check through the working-tree tests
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

## Compare program launches

`launch_receipt.py` compares how the Kova port and a Zig-built install start programs: the launch state a `run` takes before its runtime starts, the relay that restores it and executes a written program, the signal scope, qemu-user's relay, the macOS parent guard and the hosted helper's checks. Its probe (`launch_probe/`) writes what it found as it started: arguments, open descriptors with their kinds and close-on-exec flags, ignored, handled and blocked signals, core and open-file limits, the parent-death signal and its process group. Each row compares status, output, error output and the temporary directory or the helper's report byte for byte, and the last line counts expected, matched, unmatched and skipped rows.

```sh
python3 -B tools/selfhost/launch_receipt.py zig-out/bin/kova "$(mktemp -d)/launch"   # this host
python3 -B tools/selfhost/launch_receipt.py --host linux-arm64                        # arm64 Linux
python3 -B tools/selfhost/launch_receipt.py --host macos                              # macOS
```
