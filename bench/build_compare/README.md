# Build comparison: Kova, Go and Rust

Two experiments on the same generated programs, written idiomatically in each language with the standard library only. See [the results and fairness notes](REPORT.md).

- **Independent projects** (`gen.py`, `run.py`): a ~10k-line program, 1 or 16 new projects built at once, cold and after a one-line edit, dev and release.
- **Worktree-swarm lifecycle** (`graph.py`, `swarm.py`): K agent tasks started together on one repository whose main checkout is already built. Each task adds a git worktree, builds, then makes 20 edits, rebuilding after each (and, in the test loop, running the test command), and ends with one release build. Programs of about 1k, 10k and 50k lines are layered: a core module every other module imports, then layers that each import two modules of the layer below.

Requirements: the project's Zig toolchain, Go 1.26, Rust/Cargo 1.98 (Cargo's `build-dir` setting), Git, Python 3.11+, Linux cgroup v2 with `memory.peak`, and a working systemd user manager. Use a 12-logical-CPU host able to run all three toolchains without swap activity. From the repository root:

```sh
H="$PWD/tools/heavy.sh"
"$H" build -- zig build -Doptimize=ReleaseSafe
s=$(mktemp -d)
kova=zig-out/bin/kova

# Untimed validation: every lane, checksums only.
"$H" test -- python3 -B bench/build_compare/run.py "$s/smoke" --kova "$kova" --smoke
"$H" test -- python3 -B bench/build_compare/swarm.py "$s/swarm-smoke" --kova "$kova" --smoke --sizes hello 1k --widths 1 2

# Only with an idle host. Do not use a pinned gate class.
python3 -B bench/build_compare/run.py "$s/timed" --kova "$kova" --gate "$H"
python3 -B bench/build_compare/summarize.py "$s/timed/receipt.json"
python3 -B bench/build_compare/swarm.py "$s/swarm" --kova "$kova" --gate "$H"
python3 -B bench/build_compare/swarm.py "$s/swarm-test" --kova "$kova" --gate "$H" --loop test --sizes 10k --widths 1 8
python3 -B bench/build_compare/swarm_report.py "$s/swarm/receipt.json"
# Copy out any receipts to retain, then remove the scratch directory.
rm -r -- "$s"
```

The timed commands observe the shared gate but do not acquire a ticket. `run.py` waits for a 1-minute load below 1.5 and no ticket holders before each round, and repeats a round if a holder appears; `swarm.py` waits for the same before each round and repeats one lane × size × K cell, with a new program, if a holder appears during it. The `test` class doesn't issue tickets; ensure other work, gated or otherwise, stays off the machine. The timers check for 12 available logical CPUs and refuse a CPU quota below 12. The smokes collect no performance verdict. Outputs are under the specified new scratch directory; the JSON receipt is updated after each round or cell. Failed builds retain their logs there.

Each lane gets the same constants, steps and oracle for each seed. Every generated function body contains seed-specific input. The runners require a refreshed executable, unchanged source text outside the edits, and the expected checksum for every binary. They retain normal machine-level caches (shared across all projects in a run) and project-level state (between builds of one project or worktree); see the report for what is prewarmed.

`run.py`'s edit increments one offset inside the final unit's last step (`unit09`, step 39), leaving the signature and other source lines intact.

`swarm.py`'s 20 edits per task are 12 leaf-module bodies, 4 core-module bodies (alternating between a step the core module alone calls and the small `link` function every module calls) and 4 core signature changes (`tune` gains or loses a parameter, with its callers in the first layer updated), shuffled per task seed; each task of a cell gets its own seed and every lane of a cell the same ones. `--lanes`, `--sizes`, `--widths`, `--loop` and `--rounds` select a part of the matrix; `hello` is a Kova-only one-file program whose task cost is the fixed floor. The tuned lanes are `go-trimpath` (`GOFLAGS=-trimpath` for every command) and `rust-shared` (one `CARGO_BUILD_BUILD_DIR` for the main checkout and every worktree); `rust-shared` runs only at K=1 unless `--shared-k`, because worktrees sharing Cargo's build directory get each other's binaries.
