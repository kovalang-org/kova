# Compiler comparison

Build and install `kova` and the case runner with `zig build install cases-runner`. Compare two compiler paths on one machine and toolchain. They may name the same install: the harness runs copies from different paths. The `fast` smoke builds the formatter in `compiler/` in a disposable development copy, compares it with the Zig front end, and runs the package tests when `compiler/` changes.

```sh
# Small front-end check through the working-tree tests
python3 tools/test.py fast --only selfhost

# Full case corpus and scoreboard packages on x86-64 Linux
# Use a delegated cgroup scope on Linux (on a shared host, use tools/heavy.sh cases).
systemd-run --user --scope -p Delegate=yes -- python3 -B tools/selfhost/oracle.py \
    zig-out/bin/kova /path/to/other/kova --scoreboard --jobs 1
```

`--filter TEXT` selects case paths containing `TEXT`, `--sidecars absent|installed|both` selects the std install configurations, and `--package DIR` adds a package. `--packages-only` omits fixtures when comparing packages. `--boundary front-end|command|emission` selects a single boundary. With `--boundary front-end` or `--smoke`, `--formatter EXE` compares the right side using a file formatter that takes a source path and writes formatted bytes to stdout or parse diagnostics to stderr. `--scratch DIR` places the disposable comparison directory under `DIR`.

- **Front end:** each case source alone, in its original and untidy form, plus an idempotence pass. The batch check adapter injects a standalone-C rejection to stop before type inference; it excludes that package-selection diagnostic from the parse comparison. This is not a check of cross-file parsing or type resolution.
- **Command:** the [case runner](../../tests/cases/README.md) keeps its fixture actions, build modes, prerequisites, time limits and independent snapshot checks. The harness compares action order, exits, separate stdout and stderr (one terminal stream for a pseudo-terminal), explicit build products, and `.kova` files after `check` writes and development tests. Packages compare `check`, `build` and `test` in development and release. The scoreboard selection does not run the timed workloads.
- **Emission:** a separate pass collects the result hash dump's fragment rows, including duplicate symbols in different images. Dumping can change diagnostics, so the command comparison and its snapshot checks run without it. An action that could emit must have a dump, even on a refusal. For a run the fixture signals, a separate compile captures the fragments before launch: a stopped launcher might not get to write the dump. Equal empty dumps count as skips, not fragment parity. The image, symbol, and combined, code, data, fixup and PC hashes count; cache keys and hit counters do not. The `frag-order` rows compare separately by image and ordinal, keeping the form and payload at each position. They describe emission, not final placement; older dumps give no order evidence. Other boundaries can supply their own rows to the same comparator.

The command comparison substitutes the launcher in test replay records because the compiler installs have different paths. On Linux, the heap-overflow, granule-edge and exported-handle fixtures deliberately elicit AddressSanitizer reports. In these reports only the PID, mapped addresses and the random executable directory component are replaced. Stack offsets, build IDs, access details and shadow bytes still compare. Some `ar` implementations stamp members (including the symbol table) with build time; only timestamps in the observed wall-clock interval qualify for that exception. Fixed timestamps outside that interval and all other archive bytes compare exactly.

Each side starts with fresh files and isolated temporary, home, XDG and case caches at the same spelled paths. The harness fixes source mtimes, epoch, locale and Git commit dates, and passes both sides the same `CC`, `PATH` and SDK inputs without inheriting internal compiler switches. Fixture overrides still apply. Command and emission comparisons probe both std pack forms and the declarations image to verify the requested sidecar configuration. Only eligible target skips and matching empty emission observations are allowed; missing receipts and other fixture skips fail. Matching outputs are not proof of correctness.
